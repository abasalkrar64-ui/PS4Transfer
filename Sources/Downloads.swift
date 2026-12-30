import Foundation

/// Thread-safe byte counter used for speed readouts.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var total: Int64 = 0
    func add(_ n: Int) { lock.lock(); total += Int64(n); lock.unlock() }
    var value: Int64 { lock.lock(); defer { lock.unlock() }; return total }
}

struct RemoteFile {
    let url: URL
    let size: Int64
    let name: String
}

/// Downloads exact byte ranges and never buffers more than the requested length.
final class RangeFetcher: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private final class Job {
        var data = Data()
        var response: HTTPURLResponse?
        var failure: Error?
        let limit: Int
        let counter: Counter?
        let done: (Result<(Data, HTTPURLResponse), Error>) -> Void
        init(limit: Int, counter: Counter?, done: @escaping (Result<(Data, HTTPURLResponse), Error>) -> Void) {
            self.limit = limit; self.counter = counter; self.done = done
        }
    }

    private let lock = NSLock()
    private var jobs: [Int: Job] = [:]
    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 30
        c.urlCache = nil
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()

    func invalidate() { session.invalidateAndCancel() }

    private func job(_ task: URLSessionTask) -> Job? {
        lock.lock(); defer { lock.unlock() }
        return jobs[task.taskIdentifier]
    }

    private func request(_ url: URL, offset: Int64, length: Int, counter: Counter?) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: url)
        req.setValue("bytes=\(offset)-\(offset + Int64(length) - 1)", forHTTPHeaderField: "Range")
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let task = session.dataTask(with: req)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Data, HTTPURLResponse), Error>) in
                lock.lock()
                jobs[task.taskIdentifier] = Job(limit: length, counter: counter) { cont.resume(with: $0) }
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let j = job(dataTask), let http = response as? HTTPURLResponse else {
            completionHandler(.cancel); return
        }
        j.response = http
        if http.statusCode == 206 {
            completionHandler(.allow)
        } else {
            j.failure = http.statusCode == 200 ? XferError.noRange : XferError.http(http.statusCode)
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let j = job(dataTask) else { return }
        j.data.append(data)
        j.counter?.add(data.count)
        if j.data.count > j.limit {
            j.failure = XferError.noRange
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let j = jobs.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let j else { return }
        if let f = j.failure { j.done(.failure(f)) }
        else if let error { j.done(.failure(XferError.network(error.localizedDescription))) }
        else if let r = j.response { j.done(.success((j.data, r))) }
        else { j.done(.failure(XferError.network("no response"))) }
    }

    func probe(_ url: URL) async throws -> RemoteFile {
        let (_, r) = try await request(url, offset: 0, length: 1, counter: nil)
        guard let range = r.value(forHTTPHeaderField: "Content-Range"),
              let total = range.split(separator: "/").last.flatMap({ Int64($0) }), total > 0 else {
            throw XferError.noRange
        }
        return RemoteFile(url: url, size: total, name: Self.fileName(r.suggestedFilename, url))
    }

    func chunk(_ url: URL, offset: Int64, length: Int, counter: Counter) async throws -> Data {
        let (data, r) = try await request(url, offset: offset, length: length, counter: counter)
        let start = r.value(forHTTPHeaderField: "Content-Range")?.hasPrefix("bytes \(offset)-") ?? false
        guard start, data.count == length else { throw XferError.network("short or misaligned chunk") }
        return data
    }

    static func fileName(_ suggested: String?, _ url: URL) -> String {
        let raw = suggested ?? url.lastPathComponent
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-()[]"))
        var name = String(String.UnicodeScalarView(raw.unicodeScalars.map { allowed.contains($0) ? $0 : "_" }))
        while name.hasPrefix(".") { name.removeFirst() }
        if name.isEmpty { name = "package" }
        if !name.lowercased().hasSuffix(".pkg") { name += ".pkg" }
        return String(name.suffix(120))
    }
}

/// Optional "download to iPhone first" path. Keeps downloading while the app is in the background.
final class Stager: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = Stager()
    var systemCompletion: (() -> Void)?
    private let lock = NSLock()
    private var waiters: [String: CheckedContinuation<URL, Error>] = [:]
    private var progress: [String: (Counter, Int64)] = [:]

    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.background(withIdentifier: "ps4transfer.stage")
        c.sessionSendsLaunchEvents = true
        c.isDiscretionary = false
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()

    func reconnect() { _ = session }

    private static func location(_ url: URL) throws -> URL {
        let dir = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                              appropriateFor: nil, create: true)
        // FNV-1a gives a name that is stable across launches.
        var h: UInt64 = 0xcbf29ce484222325
        for b in url.absoluteString.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return dir.appendingPathComponent("stage-\(h).pkg")
    }

    static func remove(_ file: URL) { try? FileManager.default.removeItem(at: file) }

    func download(_ url: URL, counter: Counter) async throws -> URL {
        let target = try Self.location(url)
        if FileManager.default.fileExists(atPath: target.path) { return target }
        let key = url.absoluteString
        let existing = await session.allTasks.first {
            $0.taskDescription == key && ($0.state == .running || $0.state == .suspended)
        }
        let task = existing ?? session.downloadTask(with: url)
        task.taskDescription = key
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
                lock.lock()
                waiters[key] = cont
                progress[key] = (counter, 0)
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private func finish(_ key: String, _ result: Result<URL, Error>) {
        lock.lock()
        let w = waiters.removeValue(forKey: key)
        progress[key] = nil
        lock.unlock()
        w?.resume(with: result)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let key = downloadTask.taskDescription else { return }
        lock.lock()
        if let (counter, seen) = progress[key] {
            counter.add(Int(totalBytesWritten - seen))
            progress[key] = (counter, totalBytesWritten)
        }
        lock.unlock()
        let free = (try? URL(fileURLWithPath: NSHomeDirectory())
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? .max
        if totalBytesExpectedToWrite - totalBytesWritten > free {
            finish(key, .failure(XferError.phoneSpace))
            downloadTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let key = downloadTask.taskDescription, let url = URL(string: key) else { return }
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            finish(key, .failure(XferError.http(status))); return
        }
        do {
            let target = try Self.location(url)
            Self.remove(target)
            try FileManager.default.moveItem(at: location, to: target)
            finish(key, .success(target))
        } catch {
            finish(key, .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error, let key = task.taskDescription {
            finish(key, .failure(XferError.network(error.localizedDescription)))
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async { self.systemCompletion?(); self.systemCompletion = nil }
    }
}

import Combine
import Foundation
import UIKit

struct Stats {
    var state = "Idle"
    var file = ""
    var done: Int64 = 0
    var total: Int64 = 0
    var downSpeed = 0.0
    var upSpeed = 0.0
    var chunk = 0
    var chunks = 0
    var eta: Double? {
        let speed = upSpeed > 0 ? upSpeed : downSpeed
        return speed > 1 && total > done ? Double(total - done) / speed : nil
    }
}

@MainActor
final class Engine: ObservableObject {
    @Published var presets: [Preset] = Store.load("presets", [Preset()]) { didSet { Store.save(presets, "presets") } }
    @Published var selected = Store.load("selected", 0) { didSet { Store.save(selected, "selected"); loadPassword() } }
    @Published var options = Store.load("options", Options()) { didSet { Store.save(options, "options"); applyAwake() } }
    @Published var mode = Store.load("mode", Mode.ftpCopy) { didSet { Store.save(mode, "mode") } }
    @Published var queue: [QueueItem] = Store.load("queue", []) { didSet { Store.save(queue, "queue") } }
    @Published var password = ""
    @Published var stats = Stats()
    @Published var log: [String] = []
    @Published var running = false
    @Published var reachability = "Not checked"

    private var job: Task<Void, Never>?
    private var down = Counter()
    private var up = Counter()

    init() {
        if !presets.indices.contains(selected) { selected = 0 }
        loadPassword()
        // Anything left "running" from a killed app goes back to the queue.
        for i in queue.indices where queue[i].state == .running { queue[i].state = .queued }
    }

    var preset: Preset {
        get { presets[min(selected, presets.count - 1)] }
        set { presets[min(selected, presets.count - 1)] = newValue }
    }

    private func loadPassword() {
        guard presets.indices.contains(selected) else { return }
        password = Keychain.load(presets[selected].id.uuidString)
    }

    func savePassword() { Keychain.save(password, account: preset.id.uuidString) }

    func addPreset() {
        presets.append(Preset(name: "PS4 \(presets.count + 1)"))
        selected = presets.count - 1
    }

    func deletePreset() {
        guard presets.count > 1 else { return }
        Keychain.save("", account: preset.id.uuidString)
        let i = selected
        selected = 0
        presets.remove(at: i)
        loadPassword()
    }

    func add(_ text: String, kind: PkgKind) -> Bool {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let u = URL(string: clean), ["http", "https"].contains(u.scheme?.lowercased() ?? ""), u.host != nil else {
            write("E_INVALID: not a direct http(s) URL")
            return false
        }
        queue.append(QueueItem(url: clean, kind: kind))
        return true
    }

    func sortQueue() { queue.sort { $0.kind.order < $1.kind.order } }

    func write(_ message: String) {
        let time = Date().formatted(date: .omitted, time: .standard)
        log.append("\(time)  \(message)")
        if log.count > 500 { log.removeFirst(log.count - 500) }
    }

    func check() async {
        let port = mode == .ftpCopy ? preset.port : preset.rpiPort
        reachability = "Checking port \(port)…"
        do {
            let t = try TCP(host: preset.host, port: port)
            defer { t.close() }
            try await t.open(timeout: 4)
            reachability = "Reachable on port \(port)"
        } catch {
            reachability = "Unreachable on port \(port)"
            write(error.localizedDescription)
        }
    }

    func start() {
        guard !running else { return }
        running = true
        applyAwake()
        job = Task { await runQueue() }
    }

    func stop() { job?.cancel() }

    private func applyAwake() {
        UIApplication.shared.isIdleTimerDisabled = running && options.keepAwake
    }

    private func setState(_ id: UUID, _ state: ItemState) {
        if let i = queue.firstIndex(where: { $0.id == id }) { queue[i].state = state }
    }

    private func runQueue() async {
        let grace = UIApplication.shared.beginBackgroundTask(withName: "transfer")
        let meter = Task { await measure() }
        defer {
            meter.cancel()
            running = false
            stats.downSpeed = 0
            stats.upSpeed = 0
            applyAwake()
            UIApplication.shared.endBackgroundTask(grace)
        }
        await check()
        guard reachability.hasPrefix("Reachable") else { stats.state = "PS4 unreachable"; return }

        while let item = queue.first(where: { $0.state == .queued || $0.state == .failed }) {
            setState(item.id, .running)
            do {
                if mode == .ftpCopy { try await copyWithRetry(item) } else { try await install(item) }
                setState(item.id, .done)
                stats.state = "Done"
                write("Completed \(stats.file)")
            } catch {
                if Task.isCancelled {
                    setState(item.id, .queued)
                    stats.state = "Stopped"
                    write("Stopped by user. Partial files are kept for resume.")
                } else {
                    setState(item.id, .failed)
                    stats.state = "Failed"
                    write(error.localizedDescription)
                }
                return   // updates and DLC depend on earlier items
            }
        }
    }

    private func measure() async {
        var samples: [(Date, Int64, Int64)] = []
        while !Task.isCancelled {
            samples.append((Date(), down.value, up.value))
            if samples.count > 8 { samples.removeFirst() }
            let a = samples.first!, b = samples.last!
            let dt = b.0.timeIntervalSince(a.0)
            if dt > 0 {
                stats.downSpeed = max(0, Double(b.1 - a.1) / dt)
                stats.upSpeed = max(0, Double(b.2 - a.2) / dt)
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    private func copyWithRetry(_ item: QueueItem) async throws {
        var attempt = 0
        while true {
            let before = up.value
            do {
                try await copy(item)
                return
            } catch {
                try Task.checkCancellation()
                if let e = error as? XferError, !e.retryable { throw e }
                if up.value - before > 16_000_000 { attempt = 0 }   // real progress resets backoff
                attempt += 1
                if attempt > options.maxRetries { throw error }
                let wait = min(pow(2, Double(attempt - 1)), 30)
                stats.state = "Retry \(attempt)/\(options.maxRetries) in \(Int(wait))s"
                write("\(error.localizedDescription). \(stats.state)")
                try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
        }
    }

    private func copy(_ item: QueueItem) async throws {
        guard let url = URL(string: item.url) else { throw XferError.invalid("bad URL") }
        let fetcher = RangeFetcher()
        defer { fetcher.invalidate() }

        stats = Stats()
        let size: Int64
        let name: String
        var staged: URL?
        if options.stageOnPhone {
            stats.state = "Downloading to iPhone"
            stats.file = RangeFetcher.fileName(nil, url)
            let file = try await Stager.shared.download(url, counter: down)
            staged = file
            size = (try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
            name = stats.file
        } else {
            stats.state = "Probing URL"
            let remote = try await fetcher.probe(url)
            size = remote.size
            name = remote.name
        }
        guard size > 0 else { throw XferError.invalid("empty file") }

        let handle = try staged.map { try FileHandle(forReadingFrom: $0) }
        defer { try? handle?.close() }

        let p = preset
        let folder = "/" + p.folder.split(separator: "/").joined(separator: "/")
        let final = "\(folder)/\(name)"
        let partial = "\(final).\(size).part"
        stats.file = name
        stats.total = size
        stats.state = "Connecting to PS4"

        let ftp = try FTPClient(host: p.host, port: p.port)
        defer { ftp.close() }
        try await ftp.connect(user: p.user, password: password)
        try await ftp.makeDirectories(folder)

        if try await ftp.size(final) == size {
            write("\(name) is already on the PS4")
            stats.done = size
            if let staged { Stager.remove(staged) }
            return
        }

        var offset = try await ftp.size(partial) ?? 0
        if offset > size { try await ftp.delete(partial); offset = 0 }

        if offset < size {
            var channel = try await ftp.beginStore(partial, offset: offset)
            if channel == nil {
                write("Server cannot resume. Restarting this file.")
                try await ftp.delete(partial)
                offset = 0
                channel = try await ftp.beginStore(partial, offset: 0)
            }
            guard let data = channel else { throw XferError.invalid("no data channel") }
            defer { data.close() }
            if offset > 0 { write("Resuming at \(offset) bytes") }

            let chunkSize = min(max(options.chunkMB, 2), 8) * 1_048_576
            let counter = down
            func load(_ at: Int64) -> Task<Data, Error> {
                let length = Int(min(Int64(chunkSize), size - at))
                return Task {
                    if let handle {
                        try handle.seek(toOffset: UInt64(at))
                        guard let d = try handle.read(upToCount: length), d.count == length else {
                            throw XferError.invalid("staged file is truncated")
                        }
                        return d
                    }
                    return try await fetcher.chunk(url, offset: at, length: length, counter: counter)
                }
            }

            stats.chunks = Int((size - offset + Int64(chunkSize) - 1) / Int64(chunkSize))
            stats.chunk = 0
            stats.done = offset
            stats.state = "Streaming"

            // At most two chunks in memory: one uploading, one prefetching.
            var next: Task<Data, Error>? = load(offset)
            defer { next?.cancel() }
            while let current = next {
                let chunk = try await withTaskCancellationHandler {
                    try await current.value
                } onCancel: {
                    current.cancel()
                }
                let following = offset + Int64(chunk.count)
                next = following < size ? load(following) : nil
                stats.chunk += 1

                var i = 0
                while i < chunk.count {
                    let n = min(262_144, chunk.count - i)
                    let began = Date()
                    do {
                        try await data.send(chunk.subdata(in: i..<(i + n)))
                    } catch {
                        if let reason = await ftp.failureReason() { throw reason }
                        throw error
                    }
                    i += n
                    up.add(n)
                    stats.done += Int64(n)
                    if options.limitMBps > 0 {
                        let wait = Double(n) / (options.limitMBps * 1_048_576) - Date().timeIntervalSince(began)
                        if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                    }
                }
                offset = following
            }
            stats.state = "Finalizing"
            try await ftp.endStore(data)
        }

        if let stored = try await ftp.size(partial) {
            if stored != size {
                try await ftp.delete(partial)
                throw XferError.network("size mismatch \(stored) of \(size); will upload again")
            }
        } else {
            write("Server has no SIZE command; the size was not verified.")
        }
        try await ftp.delete(final)
        try await ftp.rename(partial, to: final)
        stats.done = size
        if let staged { Stager.remove(staged) }
    }

    private func install(_ item: QueueItem) async throws {
        let api = Installer(host: preset.host, port: preset.rpiPort)
        stats = Stats(state: "Sending to installer", file: URL(string: item.url)?.lastPathComponent ?? item.url)
        let task = try await api.install(item.url)
        write("Installer task \(task) started. Keep Remote Package Installer open until download begins.")
        var misses = 0
        var last: Int64?
        while true {
            try await Task.sleep(nanoseconds: 2_000_000_000)
            do {
                let p = try await api.progress(task)
                misses = 0
                if p.error != 0 { throw XferError.invalid(String(format: "PS4 task error 0x%08llX", p.error)) }
                stats.state = "PS4 downloading"
                stats.done = p.done
                stats.total = p.total
                if let last {
                    // The phone transfers nothing here, so feed the meter with the PS4's numbers.
                    down.add(Int(max(0, p.done - last)))
                }
                last = p.done
                if p.total > 0 && p.done >= p.total { return }
            } catch let e as XferError where e.retryable {
                misses += 1
                stats.state = "Waiting for installer"
                if misses >= 15 {
                    throw XferError.timeout("installer stopped answering. Check PS4 Notifications > Downloads.")
                }
            }
        }
    }
}

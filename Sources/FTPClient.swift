import Foundation
import Network

/// Resumes a continuation exactly once. Used only on the connection's queue.
final class Once<T> {
    private var action: ((Result<T, Error>) -> Void)?
    var timer: DispatchWorkItem?
    init(_ action: @escaping (Result<T, Error>) -> Void) { self.action = action }
    func finish(_ result: Result<T, Error>) {
        timer?.cancel()
        action?(result)
        action = nil
    }
}

/// One TCP connection with a timeout on every operation.
final class TCP: @unchecked Sendable {
    private let conn: NWConnection
    private let queue = DispatchQueue(label: "ps4.tcp")

    init(host: String, port: Int) throws {
        guard !host.isEmpty, (1...65535).contains(port),
              let p = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw XferError.invalid("bad host or port")
        }
        conn = NWConnection(host: NWEndpoint.Host(host), port: p, using: .tcp)
    }

    private func timed<T>(_ seconds: Double, _ label: String,
                          _ body: @escaping (Once<T>) -> Void) async throws -> T {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
                queue.async {
                    let once = Once<T> { cont.resume(with: $0) }
                    let timer = DispatchWorkItem { [conn = self.conn] in
                        once.finish(.failure(XferError.timeout(label)))
                        conn.cancel()
                    }
                    once.timer = timer
                    self.queue.asyncAfter(deadline: .now() + seconds, execute: timer)
                    body(once)
                }
            }
        } onCancel: {
            conn.cancel()
        }
    }

    func open(timeout: Double = 8) async throws {
        try await timed(timeout, "connect") { (done: Once<Void>) in
            self.conn.stateUpdateHandler = { state in
                switch state {
                case .ready: done.finish(.success(()))
                case .failed(let e), .waiting(let e): done.finish(.failure(XferError.network("\(e)")))
                case .cancelled: done.finish(.failure(XferError.network("cancelled")))
                default: break
                }
            }
            self.conn.start(queue: self.queue)
        }
    }

    func send(_ data: Data, timeout: Double = 30) async throws {
        try await timed(timeout, "send") { (done: Once<Void>) in
            self.conn.send(content: data, completion: .contentProcessed { e in
                if let e { done.finish(.failure(XferError.network("\(e)"))) } else { done.finish(.success(())) }
            })
        }
    }

    /// Half-closes the stream so the server sees end of file.
    func finishSending() async throws {
        try await timed(30, "close data") { (done: Once<Void>) in
            self.conn.send(content: nil, contentContext: .finalMessage, isComplete: true,
                           completion: .contentProcessed { e in
                if let e { done.finish(.failure(XferError.network("\(e)"))) } else { done.finish(.success(())) }
            })
        }
    }

    func receive(timeout: Double) async throws -> Data {
        try await timed(timeout, "waiting for server reply") { (done: Once<Data>) in
            self.conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, complete, error in
                if let data, !data.isEmpty { done.finish(.success(data)) }
                else if let error { done.finish(.failure(XferError.network("\(error)"))) }
                else if complete { done.finish(.failure(XferError.network("server closed the connection"))) }
                else { done.finish(.failure(XferError.network("empty read"))) }
            }
        }
    }

    func close() { conn.cancel() }
}

struct FTPReply {
    let code: Int
    let text: String
}

/// Minimal passive-mode FTP client, tolerant of the simple PS4 FTP servers.
final class FTPClient {
    private let host: String
    private let control: TCP
    private var buffer = Data()

    init(host: String, port: Int) throws {
        self.host = host
        control = try TCP(host: host, port: port)
    }

    func connect(user: String, password: String) async throws {
        try await control.open()
        _ = try await reply()
        var r = try await command("USER \(user.isEmpty ? "anonymous" : user)")
        if r.code == 331 { r = try await command("PASS \(password)") }
        guard r.code == 230 || r.code == 200 else { throw XferError.auth(r.text) }
        try expect(try await command("TYPE I"), [200])
    }

    func close() { control.close() }

    private func readLine(timeout: Double) async throws -> String {
        while true {
            if let i = buffer.firstIndex(of: 10) {
                let line = String(decoding: buffer[buffer.startIndex..<i], as: UTF8.self)
                buffer = Data(buffer[buffer.index(after: i)...])
                return line.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            buffer.append(try await control.receive(timeout: timeout))
            if buffer.count > 65_536 { throw XferError.invalid("oversized FTP reply") }
        }
    }

    func reply(timeout: Double = 20) async throws -> FTPReply {
        while true {
            let line = try await readLine(timeout: timeout)
            // Skip multi-line continuation lines; the last line is "NNN text".
            guard line.count >= 3, let code = Int(line.prefix(3)),
                  line.dropFirst(3).first != "-" else { continue }
            return FTPReply(code: code, text: line)
        }
    }

    func command(_ text: String) async throws -> FTPReply {
        guard !text.contains("\r"), !text.contains("\n") else {
            throw XferError.invalid("line break in FTP command")
        }
        try await control.send(Data((text + "\r\n").utf8))
        return try await reply()
    }

    func error(for r: FTPReply) -> XferError {
        switch r.code {
        case 430, 530: return .auth(r.text)
        case 452, 552: return .diskFull(r.text)
        case 550, 553: return .readOnly(r.text)
        default: return .ftp(r.code, r.text)
        }
    }

    func expect(_ r: FTPReply, _ codes: [Int]) throws {
        if !codes.contains(r.code) { throw error(for: r) }
    }

    /// nil when the file is missing or SIZE is unsupported.
    func size(_ path: String) async throws -> Int64? {
        let r = try await command("SIZE \(path)")
        guard r.code == 213 else { return nil }
        return Int64(r.text.dropFirst(3).filter(\.isNumber))
    }

    func makeDirectories(_ folder: String) async throws {
        var path = ""
        for part in folder.split(separator: "/") {
            path += "/\(part)"
            _ = try await command("MKD \(path)")   // "already exists" is fine
        }
    }

    func delete(_ path: String) async throws { _ = try await command("DELE \(path)") }

    func rename(_ from: String, to: String) async throws {
        try expect(try await command("RNFR \(from)"), [350])
        try expect(try await command("RNTO \(to)"), [226, 250])
    }

    private func passive() async throws -> TCP {
        let r = try await command("PASV")
        try expect(r, [227])
        let body = r.text.drop(while: { $0 != "(" }).dropFirst().prefix(while: { $0 != ")" })
        let n = body.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard n.count == 6 else { throw XferError.invalid("bad PASV reply: \(r.text)") }
        // Use the control host: some servers advertise a wrong address.
        let data = try TCP(host: host, port: n[4] * 256 + n[5])
        try await data.open()
        return data
    }

    /// Opens an upload data channel, appending at `offset` when resuming.
    /// Returns nil if the server supports neither APPE nor REST.
    func beginStore(_ path: String, offset: Int64) async throws -> TCP? {
        var data = try await passive()
        var r: FTPReply
        if offset > 0 {
            r = try await command("APPE \(path)")
            if [500, 502, 504].contains(r.code) {
                data.close()
                data = try await passive()
                let rest = try await command("REST \(offset)")
                guard rest.code == 350 else { data.close(); return nil }
                r = try await command("STOR \(path)")
            }
        } else {
            r = try await command("STOR \(path)")
        }
        guard r.code == 150 || r.code == 125 else { data.close(); throw error(for: r) }
        return data
    }

    func endStore(_ data: TCP) async throws {
        try await data.finishSending()
        defer { data.close() }
        try expect(try await reply(timeout: 120), [226, 250])
    }

    /// After a broken data channel, the server may say why (for example disk full).
    func failureReason() async -> XferError? {
        guard let r = try? await reply(timeout: 3), r.code >= 400 else { return nil }
        return error(for: r)
    }
}

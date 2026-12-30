import Foundation

/// Client for flatz's Remote Package Installer. The PS4 downloads the file itself.
struct Installer {
    let host: String
    let port: Int

    private func post(_ endpoint: String, _ body: [String: Any]) async throws -> [String: Any] {
        guard let url = URL(string: "http://\(host):\(port)/api/\(endpoint)") else {
            throw XferError.invalid("bad PS4 address")
        }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data: Data
        do { data = try await URLSession.shared.data(for: req).0 }
        catch { throw XferError.network(error.localizedDescription) }

        let text = Self.decimalized(String(decoding: data, as: UTF8.self))
        guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            throw XferError.invalid("unreadable installer reply: \(text.prefix(200))")
        }
        if json["status"] as? String != "success" {
            let code = (json["error_code"] as? NSNumber)?.uint32Value
            let detail = code.map { String(format: "0x%08X", $0) } ?? (json["error"] as? String ?? "unknown")
            throw XferError.invalid("installer error \(detail)")
        }
        return json
    }

    /// The installer writes numbers as hex literals, which are not valid JSON.
    static func decimalized(_ s: String) -> String {
        guard let re = try? NSRegularExpression(pattern: "(?<=[:\\[,]\\s{0,4})0x[0-9A-Fa-f]+") else { return s }
        var out = s
        for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed() {
            guard let r = Range(m.range, in: out), let v = UInt64(out[r].dropFirst(2), radix: 16) else { continue }
            out.replaceSubrange(r, with: String(v))
        }
        return out
    }

    func install(_ packageURL: String) async throws -> Int {
        let json = try await post("install", ["type": "direct", "packages": [packageURL]])
        guard let id = (json["task_id"] as? NSNumber)?.intValue else {
            throw XferError.invalid("installer returned no task id")
        }
        return id
    }

    func progress(_ task: Int) async throws -> (done: Int64, total: Int64, error: Int64) {
        let j = try await post("get_task_progress", ["task_id": task])
        func num(_ k: String) -> Int64 { (j[k] as? NSNumber)?.int64Value ?? 0 }
        return (num("transferred_total"), num("length_total"), num("error"))
    }
}

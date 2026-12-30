import Foundation
import Security

enum Mode: String, Codable, CaseIterable, Identifiable {
    case ftpCopy = "FTP Copy"
    case directInstall = "Direct Install"
    var id: String { rawValue }
}

enum PkgKind: String, Codable, CaseIterable, Identifiable {
    case base = "Base", update = "Update", dlc = "DLC"
    var id: String { rawValue }
    var order: Int { Self.allCases.firstIndex(of: self)! }
}

enum ItemState: String, Codable { case queued, running, done, failed }

struct QueueItem: Identifiable, Codable {
    var id = UUID()
    var url: String
    var kind: PkgKind
    var state: ItemState = .queued
}

struct Preset: Identifiable, Codable, Equatable {
    var id = UUID()
    var name = "PS4"
    var host = ""
    var port = 2121
    var user = "anonymous"
    var folder = "/data/pkg"
    var rpiPort = 12800
}

struct Options: Codable {
    var chunkMB = 4
    var limitMBps = 0.0          // 0 = unlimited
    var maxRetries = 8
    var keepAwake = true
    var stageOnPhone = false
}

enum XferError: LocalizedError {
    case timeout(String)
    case network(String)
    case auth(String)
    case diskFull(String)
    case readOnly(String)
    case ftp(Int, String)
    case http(Int)
    case noRange
    case phoneSpace
    case invalid(String)

    var retryable: Bool {
        switch self {
        case .timeout, .network: return true
        case .ftp(let code, _): return code >= 400 && code < 500
        case .http(let code): return code >= 500 || code == 408 || code == 429
        default: return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .timeout(let s): return "E_TIMEOUT: \(s)"
        case .network(let s): return "E_NETWORK: \(s)"
        case .auth(let s): return "E_AUTH: \(s)"
        case .diskFull(let s): return "E_DISK_FULL: \(s)"
        case .readOnly(let s): return "E_PATH_READONLY_OR_MISSING: \(s)"
        case .ftp(let c, let s): return "E_FTP_\(c): \(s)"
        case .http(let c): return "E_HTTP_\(c): the download server refused the request"
        case .noRange: return "E_NO_RANGE: the server ignores HTTP Range. Turn on 'Download to iPhone first'."
        case .phoneSpace: return "E_PHONE_SPACE: not enough free space on this iPhone"
        case .invalid(let s): return "E_INVALID: \(s)"
        }
    }
}

enum Keychain {
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "PS4Transfer",
         kSecAttrAccount as String: account]
    }

    static func save(_ value: String, account: String) {
        SecItemDelete(query(account) as CFDictionary)
        guard !value.isEmpty else { return }
        var q = query(account)
        q[kSecValueData as String] = Data(value.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(q as CFDictionary, nil)
    }

    static func load(_ account: String) -> String {
        var q = query(account)
        q[kSecReturnData as String] = true
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

enum Store {
    static func load<T: Decodable>(_ key: String, _ fallback: T) -> T {
        guard let d = UserDefaults.standard.data(forKey: key),
              let v = try? JSONDecoder().decode(T.self, from: d) else { return fallback }
        return v
    }
    static func save<T: Encodable>(_ value: T, _ key: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: key)
    }
}

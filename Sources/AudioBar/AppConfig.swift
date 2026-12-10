import Foundation

struct AppConfig: Equatable, Sendable {
    var peerHost: String
    var secret: String

    static let port: UInt16 = 47653
    static let secretHeader = "X-AudioBar-Secret"

    private struct DiskConfig: Decodable {
        var peerHost: String?
        var secret: String?
    }

    static func load(in customDirectory: URL? = nil) -> AppConfig {
        let fm = FileManager.default
        let dir = customDirectory ?? (fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support"))
            .appendingPathComponent("AudioBar", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let secretURL = dir.appendingPathComponent("secret")
        let disk = (try? Data(contentsOf: dir.appendingPathComponent("config.json")))
            .flatMap { try? JSONDecoder().decode(DiskConfig.self, from: $0) }
        let peerHost = sanitizedHost(disk?.peerHost ?? "")
        var secret = sanitizedSecret(disk?.secret ?? "")
        if secret.isEmpty, let stored = try? String(contentsOf: secretURL, encoding: .utf8) {
            secret = sanitizedSecret(stored)
        }
        if secret.isEmpty {
            secret = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            NSLog("%@", "AudioBar generated a secret. Pass the same secret to install.sh on the other Mac.")
        }
        let existing = (try? String(contentsOf: secretURL, encoding: .utf8)).map(sanitizedSecret)
        if existing != secret, let data = secret.data(using: .utf8) {
            try? data.write(to: secretURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: secretURL.path)
        }
        return AppConfig(peerHost: peerHost, secret: secret)
    }

    static func sanitizedHost(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s.unicodeScalars.allSatisfy({
            ($0.value >= 0x30 && $0.value <= 0x39) || ($0.value >= 0x41 && $0.value <= 0x5A)
                || ($0.value >= 0x61 && $0.value <= 0x7A) || $0 == "." || $0 == "-" || $0 == ":"
        }) else { return "" }
        return s
    }

    static func sanitizedSecret(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).filter { !$0.isNewline && $0 != "\r" }
    }
}

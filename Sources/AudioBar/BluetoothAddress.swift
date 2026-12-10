import Foundation

enum BluetoothAddress {
    static func normalize(_ raw: String) -> String {
        let pieces = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .split { $0 == ":" || $0 == "-" || $0 == " " }
            .map { $0.lowercased() }
        guard pieces.count == 6, pieces.allSatisfy({ $0.count == 2 && UInt8($0, radix: 16) != nil }) else { return "" }
        return pieces.joined(separator: "-")
    }

    static func dashedUpper(_ raw: String) -> String {
        normalize(raw).uppercased()
    }

    static func first(in text: String) -> String? {
        let pattern = "(?<![0-9A-Fa-f])[0-9A-Fa-f]{2}(?:(:)[0-9A-Fa-f]{2}(?:\\1[0-9A-Fa-f]{2}){4}|(-)[0-9A-Fa-f]{2}(?:\\2[0-9A-Fa-f]{2}){4})(?![0-9A-Fa-f])"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return nil }
        let found = normalize(String(text[range]))
        return found.isEmpty ? nil : found
    }
}

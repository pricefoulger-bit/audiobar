import Foundation

enum BluetoothAddress {
    private static func hexVal(_ b: UInt8) -> UInt8? {
        switch b {
        case 0x30...0x39: return b - 0x30
        case 0x41...0x46: return b - 0x37
        case 0x61...0x66: return b - 0x57
        default: return nil
        }
    }

    private static let lowerHex: [UInt8] = Array("0123456789abcdef".utf8)

    static func normalize(_ raw: String) -> String {
        let bytes = Array(raw.utf8)
        var start = 0, end = bytes.count
        while start < end && (bytes[start] <= 0x20) { start += 1 }
        while end > start && (bytes[end - 1] <= 0x20) { end -= 1 }
        var out = [UInt8]()
        out.reserveCapacity(17)
        var i = start, pairs = 0
        while i < end {
            while i < end && (bytes[i] == 0x3A || bytes[i] == 0x2D || bytes[i] == 0x20) { i += 1 }
            if i == end { break }
            guard pairs < 6, i + 1 < end,
                  let hi = hexVal(bytes[i]), let lo = hexVal(bytes[i + 1]) else { return "" }
            let next = i + 2
            if next < end && bytes[next] != 0x3A && bytes[next] != 0x2D && bytes[next] != 0x20 { return "" }
            if pairs > 0 { out.append(0x2D) }
            out.append(lowerHex[Int(hi)])
            out.append(lowerHex[Int(lo)])
            pairs += 1
            i = next
        }
        return pairs == 6 ? String(decoding: out, as: UTF8.self) : ""
    }

    static func dashedUpper(_ raw: String) -> String {
        normalize(raw).uppercased()
    }

    static func first(in text: String) -> String? {
        let b = Array(text.utf8)
        let n = b.count
        guard n >= 17 else { return nil }
        for i in 0...(n - 17) {
            if i > 0 && hexVal(b[i - 1]) != nil { continue }
            if i + 17 < n && hexVal(b[i + 17]) != nil { continue }
            let sep = b[i + 2]
            guard sep == 0x3A || sep == 0x2D else { continue }
            var valid = true
            var out = [UInt8](repeating: 0x2D, count: 17)
            for p in 0..<6 {
                let off = i + p * 3
                if p > 0 && b[off - 1] != sep { valid = false; break }
                guard let hi = hexVal(b[off]), let lo = hexVal(b[off + 1]) else { valid = false; break }
                out[p * 3] = lowerHex[Int(hi)]
                out[p * 3 + 1] = lowerHex[Int(lo)]
            }
            if valid { return String(decoding: out, as: UTF8.self) }
        }
        return nil
    }
}

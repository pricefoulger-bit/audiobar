import AppKit

enum Symbols {
    static func image(_ name: String, pointSize: CGFloat, weight: NSFont.Weight = .medium, description: String? = nil) -> NSImage {
        let base = NSImage(systemSymbolName: name, accessibilityDescription: description)
            ?? NSImage(systemSymbolName: "speaker.wave.2", accessibilityDescription: description)
            ?? NSImage()
        let img = base.withSymbolConfiguration(.init(pointSize: pointSize, weight: weight)) ?? base
        img.isTemplate = true
        return img
    }
}

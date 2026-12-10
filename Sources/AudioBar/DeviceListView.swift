import AppKit
import CoreAudio

final class DeviceListView: NSView {
    static let rowHeight: CGFloat = 30
    static let visibleRows = 4
    private static let inset: CGFloat = 4
    static let fixedHeight: CGFloat = CGFloat(visibleRows) * rowHeight + inset * 2

    var onSelect: ((AudioDeviceID) -> Void)?
    var onDisconnect: ((AudioDeviceID) -> Void)?

    private let scrollView = NSScrollView(frame: .zero)
    private let document = FlippedView(frame: .zero)
    private let emptyLabel = NSTextField(labelWithString: "")
    private var rows: [DeviceRowView] = []

    init(emptyMessage: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true

        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.horizontalScrollElasticity = .none
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentView.drawsBackground = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = document

        emptyLabel.stringValue = emptyMessage
        emptyLabel.font = .systemFont(ofSize: 12)
        emptyLabel.textColor = .tertiaryLabelColor
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true
        document.addSubview(emptyLabel)

        addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    // Resolve CGColors in updateLayer() so light/dark appearance switches pick up the new tint.
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.055).cgColor
        layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.5).cgColor
        layer?.borderWidth = 0.5
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    func setDevices(_ devices: [AudioDevice], selected: AudioDeviceID, direction: AudioDirection, disconnectIDs: Set<AudioDeviceID>, disconnectEnabled: Bool) {
        if devices.map(\.id) != rows.map(\.deviceID) {
            rows.forEach { $0.removeFromSuperview() }
            rows = devices.map { _ in
                let row = DeviceRowView(frame: .zero)
                row.onClick = { [weak self] in self?.onSelect?($0) }
                row.onDisconnect = { [weak self] in self?.onDisconnect?($0) }
                document.addSubview(row)
                return row
            }
        }
        for (device, row) in zip(devices, rows) {
            row.apply(device: device, direction: direction, selected: device.id == selected, showsDisconnect: disconnectIDs.contains(device.id), disconnectEnabled: disconnectEnabled)
        }
        emptyLabel.isHidden = !devices.isEmpty
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let width = scrollView.contentView.bounds.width
        guard width > 1 else { return }
        if rows.isEmpty {
            let h = bounds.height
            document.frame = NSRect(x: 0, y: 0, width: width, height: h)
            emptyLabel.frame = NSRect(x: 8, y: max(0, (h - 16) / 2), width: max(0, width - 16), height: 16)
            return
        }
        var y = Self.inset
        for row in rows {
            row.frame = NSRect(x: 0, y: y, width: width, height: Self.rowHeight)
            y += Self.rowHeight
        }
        document.frame = NSRect(x: 0, y: 0, width: width, height: max(y + Self.inset, scrollView.contentView.bounds.height))
    }
}

private final class FlippedView: NSView { override var isFlipped: Bool { true } }

private final class DeviceRowView: NSView {
    var deviceID = AudioDeviceID(kAudioObjectUnknown)
    var onClick: ((AudioDeviceID) -> Void)?
    var onDisconnect: ((AudioDeviceID) -> Void)?
    private var selected = false, hovered = false
    private var appliedSymbol: String?
    private var tracking: NSTrackingArea?
    private let iconView = NSImageView(frame: .zero)
    private let nameField = NSTextField(labelWithString: "")
    private let checkView = NSImageView(frame: .zero)
    private let disconnectButton = NSButton(frame: .zero)
    private let disconnectWidth: NSLayoutConstraint

    override init(frame: NSRect) {
        disconnectWidth = disconnectButton.widthAnchor.constraint(equalToConstant: 0)
        super.init(frame: frame)
        iconView.imageScaling = .scaleProportionallyDown
        iconView.contentTintColor = .secondaryLabelColor
        nameField.font = .systemFont(ofSize: 13)
        nameField.textColor = .labelColor
        nameField.lineBreakMode = .byTruncatingTail
        nameField.maximumNumberOfLines = 1
        nameField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        checkView.image = Symbols.image("checkmark", pointSize: 11, weight: .bold, description: "Current device")
        checkView.contentTintColor = .controlAccentColor
        checkView.imageScaling = .scaleProportionallyDown
        disconnectButton.image = Symbols.image("xmark.circle.fill", pointSize: 12, weight: .regular, description: "Disconnect")
        disconnectButton.imagePosition = .imageOnly
        disconnectButton.isBordered = false
        disconnectButton.toolTip = "Disconnect"
        disconnectButton.setAccessibilityLabel("Disconnect")
        disconnectButton.contentTintColor = .tertiaryLabelColor
        disconnectButton.target = self
        disconnectButton.action = #selector(disconnectPressed)
        disconnectButton.isHidden = true

        for v: NSView in [iconView, nameField, disconnectButton, checkView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),
            nameField.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            nameField.centerYAnchor.constraint(equalTo: centerYAnchor),
            nameField.trailingAnchor.constraint(lessThanOrEqualTo: disconnectButton.leadingAnchor, constant: -4),
            disconnectButton.trailingAnchor.constraint(equalTo: checkView.leadingAnchor, constant: -4),
            disconnectButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            disconnectWidth,
            disconnectButton.heightAnchor.constraint(equalToConstant: 16),
            checkView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            checkView.centerYAnchor.constraint(equalTo: centerYAnchor),
            checkView.widthAnchor.constraint(equalToConstant: 14),
            checkView.heightAnchor.constraint(equalToConstant: 14),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func apply(device: AudioDevice, direction: AudioDirection, selected: Bool, showsDisconnect: Bool, disconnectEnabled: Bool) {
        deviceID = device.id
        nameField.stringValue = device.name
        disconnectButton.isHidden = !showsDisconnect
        disconnectButton.isEnabled = disconnectEnabled
        disconnectWidth.constant = showsDisconnect ? 16 : 0
        toolTip = "\(device.name) — \(TransportInfo.label(device.transport))"
        let sym = TransportInfo.symbol(transport: device.transport, direction: direction)
        if appliedSymbol != sym {
            appliedSymbol = sym
            iconView.image = Symbols.image(sym, pointSize: 13, weight: .regular)
        }
        self.selected = selected
        checkView.isHidden = !selected
        nameField.font = .systemFont(ofSize: 13, weight: selected ? .medium : .regular)
        iconView.contentTintColor = selected ? .controlAccentColor : .secondaryLabelColor
        needsDisplay = true
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(device.name)
        setAccessibilityValue(selected ? "Current device" : nil)
    }

    override func draw(_ dirtyRect: NSRect) {
        let color: NSColor? = selected ? .controlAccentColor.withAlphaComponent(0.16) : (hovered ? .labelColor.withAlphaComponent(0.07) : nil)
        guard let color else { return }
        color.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 1), xRadius: 6, yRadius: 6).fill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        needsDisplay = true
    }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        guard bounds.contains(pt), !(disconnectWidth.constant > 0 && disconnectButton.frame.contains(pt)) else { return }
        onClick?(deviceID)
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard super.hitTest(point) != nil else { return nil }
        return disconnectWidth.constant > 0 && disconnectButton.frame.contains(convert(point, from: superview)) ? disconnectButton : self
    }
    @objc private func disconnectPressed() { onDisconnect?(deviceID) }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

import AppKit
import CoreAudio

final class PopoverViewController: NSViewController {
    private let model: AudioModel
    private let outputList = DeviceListView(emptyMessage: "No output devices")
    private let inputList = DeviceListView(emptyMessage: "No input devices")
    private let outputVolume = SliderRow(style: .volume(symbol: "speaker.wave.2.fill"), accessibilityLabel: "Output volume")
    private let outputBalance = SliderRow(style: .balance, accessibilityLabel: "Balance")
    private let inputVolume = SliderRow(style: .volume(symbol: "mic.fill"), accessibilityLabel: "Input volume")
    private let outputHint = makeLabel(size: 11, color: .tertiaryLabelColor, lines: 2, hidden: true)
    private let inputHint = makeLabel(size: 11, color: .tertiaryLabelColor, lines: 2, hidden: true)
    private let muteSwitch = NSSwitch(frame: .zero)
    private let loginSwitch = NSSwitch(frame: .zero)
    private let noteLabel = makeLabel(size: 11, color: .secondaryLabelColor, lines: 2, hidden: true)
    private let settingsButton = NSButton(frame: .zero)
    private let disconnectButton = NSButton(title: "Disconnect", target: nil, action: nil)
    private let pullButton = NSButton(title: "Pull", target: nil, action: nil)
    private let pullPicker = NSPopUpButton(frame: .zero, pullsDown: false)
    private let statusLabel = makeLabel(size: 11, color: .secondaryLabelColor, lines: 1, hidden: true)

    private var outputVolumeHold = Date.distantPast
    private var balanceHold = Date.distantPast
    private var inputVolumeHold = Date.distantPast
    private var renderedOutputID = AudioDeviceID(kAudioObjectUnknown)
    private var renderedInputID = AudioDeviceID(kAudioObjectUnknown)
    private var pullMenuSignature: [String] = []
    private var userPickedPullAddress = false
    private var selectedPullAddress: String?

    private let mainStack = makeStack(axis: .vertical, spacing: 8, alignment: .leading, detach: true)
    private let noteRow = makeStack(axis: .horizontal, spacing: 8, alignment: .centerY, detach: true)

    init(model: AudioModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError()
    }

    override func loadView() {
        let root = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: Layout.width, height: 360))
        root.material = .popover
        root.blendingMode = .behindWindow
        root.state = .active
        view = root

        outputList.onSelect = { [weak self] in self?.model.selectOutput($0) }
        inputList.onSelect = { [weak self] in self?.model.selectInput($0) }
        outputList.onDisconnect = { [weak self] in self?.model.disconnectBluetooth(deviceID: $0) }
        inputList.onDisconnect = { [weak self] in self?.model.disconnectBluetooth(deviceID: $0) }
        outputVolume.onChanged = { [weak self] v in
            guard let self else { return }
            self.outputVolumeHold = Date().addingTimeInterval(0.25)
            self.model.setOutputVolume(clampUnit(Float(v)))
        }
        outputBalance.onChanged = { [weak self] v in
            guard let self else { return }
            let pan = abs(Float(v) - 0.5) < 0.02 ? Float(0.5) : clampUnit(Float(v))
            if abs(pan - 0.5) < 0.001 {
                self.outputBalance.value = 0.5
            }
            self.balanceHold = Date().addingTimeInterval(0.25)
            self.model.setBalance(pan)
        }
        inputVolume.onChanged = { [weak self] v in
            guard let self else { return }
            self.inputVolumeHold = Date().addingTimeInterval(0.25)
            self.model.setInputVolume(clampUnit(Float(v)))
        }
        outputBalance.toolTip = "Balance"

        muteSwitch.controlSize = .mini
        muteSwitch.target = self
        muteSwitch.action = #selector(muteChanged)
        muteSwitch.setAccessibilityLabel("Mute output")
        muteSwitch.toolTip = "Mute output"

        configureAction(disconnectButton, "xmark.circle", #selector(disconnectPressed), "Disconnect the current Bluetooth device from this Mac")
        configureAction(pullButton, "arrow.down.circle", #selector(pullPressed), "Ask the other Mac to disconnect this Bluetooth device, then connect it here")

        pullPicker.controlSize = .small
        pullPicker.font = .systemFont(ofSize: 12)
        pullPicker.target = self
        pullPicker.action = #selector(pullPickerChanged)
        pullPicker.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pullPicker.setContentCompressionResistancePriority(.required, for: .vertical)
        pullPicker.setContentHuggingPriority(.required, for: .vertical)
        pullPicker.setAccessibilityLabel("Bluetooth device to pull")
        pullPicker.toolTip = "Bluetooth device to pull"
        pullPicker.isHidden = true
        pullPicker.heightAnchor.constraint(equalToConstant: 22).isActive = true

        let muteRow = makeStack([makeLabel("Mute", size: 11, color: .secondaryLabelColor), muteSwitch], axis: .horizontal, spacing: 5, alignment: .centerY)
        let outputHeader = sectionHeader("Output", symbol: "hifispeaker.fill", accessory: muteRow)
        let inputHeader = sectionHeader("Input", symbol: "mic.fill", accessory: nil)
        let outputStack = makeColumn([outputHeader, outputList, outputVolume, outputBalance, outputHint])
        outputStack.setCustomSpacing(6, after: outputHeader)
        outputStack.setCustomSpacing(8, after: outputList)
        outputStack.setCustomSpacing(0, after: outputVolume)
        let inputStack = makeColumn([inputHeader, inputList, inputVolume, inputHint])
        inputStack.setCustomSpacing(6, after: inputHeader)
        inputStack.setCustomSpacing(8, after: inputList)
        outputList.heightAnchor.constraint(equalToConstant: DeviceListView.fixedHeight).isActive = true
        inputList.heightAnchor.constraint(equalToConstant: DeviceListView.fixedHeight).isActive = true

        let divider = Hairline(vertical: true)
        let columns = makeStack([outputStack, divider, inputStack], axis: .horizontal, spacing: Layout.columnGap, alignment: .top)
        columns.distribution = .fill
        columns.setHuggingPriority(.required, for: .vertical)
        columns.setClippingResistancePriority(.required, for: .vertical)
        columns.setContentCompressionResistancePriority(.required, for: .vertical)
        NSLayoutConstraint.activate([
            outputStack.widthAnchor.constraint(equalToConstant: Layout.columnWidth),
            inputStack.widthAnchor.constraint(equalToConstant: Layout.columnWidth),
            divider.heightAnchor.constraint(equalTo: columns.heightAnchor),
            columns.heightAnchor.constraint(greaterThanOrEqualTo: outputStack.heightAnchor),
            columns.heightAnchor.constraint(greaterThanOrEqualTo: inputStack.heightAnchor),
        ])

        let buttonRow = makeStack([disconnectButton, pullButton], axis: .horizontal, spacing: 8, alignment: .centerY, detach: true)
        buttonRow.distribution = .fillEqually
        buttonRow.setContentCompressionResistancePriority(.required, for: .vertical)
        buttonRow.setClippingResistancePriority(.required, for: .vertical)
        buttonRow.heightAnchor.constraint(equalToConstant: 28).isActive = true
        disconnectButton.setContentCompressionResistancePriority(.required, for: .vertical)
        pullButton.setContentCompressionResistancePriority(.required, for: .vertical)

        let footerRule = Hairline(vertical: false)
        let footer = makeFooterRow()
        configureNoteRow()
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        mainStack.edgeInsets = NSEdgeInsets(top: Layout.margin, left: Layout.margin, bottom: 12, right: Layout.margin)
        mainStack.setHuggingPriority(.required, for: .vertical)
        mainStack.translatesAutoresizingMaskIntoConstraints = false
        for v: NSView in [columns, pullPicker, buttonRow, footerRule, footer, noteRow, statusLabel] {
            add(v, to: mainStack, width: Layout.contentWidth)
        }
        for (spacing, after): (CGFloat, NSView) in [(12, columns), (8, pullPicker), (12, buttonRow), (8, footerRule), (4, footer), (4, noteRow)] {
            mainStack.setCustomSpacing(spacing, after: after)
        }

        root.addSubview(mainStack)
        let bottom = mainStack.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        let trailing = mainStack.trailingAnchor.constraint(equalTo: root.trailingAnchor)
        bottom.priority = .init(999)
        trailing.priority = .init(999)
        NSLayoutConstraint.activate([
            mainStack.topAnchor.constraint(equalTo: root.topAnchor),
            mainStack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            mainStack.widthAnchor.constraint(equalToConstant: Layout.width),
            trailing,
            bottom,
        ])
        outputHint.preferredMaxLayoutWidth = Layout.columnWidth
        inputHint.preferredMaxLayoutWidth = Layout.columnWidth
        updatePreferredSize()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        model.refreshLoginItemStatus()
        if !model.reload() {
            render()
        }
    }

    func render() {
        guard isViewLoaded else { return }
        let s = model.snapshot
        if s.defaultOutputID != renderedOutputID {
            renderedOutputID = s.defaultOutputID
            outputVolumeHold = .distantPast
            balanceHold = .distantPast
        }
        if s.defaultInputID != renderedInputID {
            renderedInputID = s.defaultInputID
            inputVolumeHold = .distantPast
        }

        outputList.setDevices(s.outputs, selected: s.defaultOutputID, direction: .output, disconnectIDs: s.perRowDisconnectIDs, disconnectEnabled: !s.pullInProgress)
        inputList.setDevices(s.inputs, selected: s.defaultInputID, direction: .input, disconnectIDs: s.perRowDisconnectIDs, disconnectEnabled: !s.pullInProgress)
        renderBluetooth(s)

        let now = Date()
        if now >= outputVolumeHold {
            outputVolume.value = Double(s.outputVolume ?? 0)
        }
        outputVolume.isEnabled = s.outputVolumeEnabled
        outputVolume.symbol = s.statusSymbol
        outputHint.stringValue = s.outputVolumeEnabled ? "" : "No volume control on device"
        outputHint.isHidden = s.outputVolumeEnabled

        if now >= balanceHold {
            outputBalance.value = Double(s.balance ?? 0.5)
        }
        outputBalance.isEnabled = s.balanceEnabled
        muteSwitch.state = s.outputMuted ? .on : .off
        muteSwitch.isEnabled = s.outputMuteEnabled

        if now >= inputVolumeHold {
            inputVolume.value = Double(s.inputVolume ?? 0)
        }
        inputVolume.isEnabled = s.inputVolumeEnabled
        inputHint.stringValue = s.inputVolumeEnabled ? "" : "No volume control on device"
        inputHint.isHidden = s.inputVolumeEnabled

        loginSwitch.state = s.launchAtLogin ? .on : .off
        if let msg = s.loginMessage, !msg.isEmpty {
            noteLabel.stringValue = msg
            noteLabel.textColor = .systemRed
        } else if s.launchApprovalRequired {
            noteLabel.stringValue = "Allow AudioBar in System Settings → General → Login Items."
            noteLabel.textColor = .secondaryLabelColor
        } else {
            noteLabel.stringValue = ""
        }
        noteLabel.isHidden = noteLabel.stringValue.isEmpty
        settingsButton.isHidden = !s.launchApprovalRequired
        noteRow.isHidden = noteLabel.isHidden && settingsButton.isHidden

        statusLabel.stringValue = s.statusText
        statusLabel.isHidden = s.statusText.isEmpty
        statusLabel.textColor = s.statusIsError ? .systemRed : .secondaryLabelColor
        updatePreferredSize()
    }

    private func updatePreferredSize() {
        mainStack.layoutSubtreeIfNeeded()
        let size = NSSize(width: Layout.width, height: ceil(mainStack.fittingSize.height))
        if abs(preferredContentSize.height - size.height) > 0.5 || preferredContentSize.width != size.width {
            preferredContentSize = size
        }
    }

    @objc private func disconnectPressed() {
        model.disconnectCurrentBluetooth()
    }

    @objc private func pullPressed() {
        let addr = (pullPicker.selectedItem?.representedObject as? String) ?? selectedPullAddress ?? ""
        model.pullBluetooth(address: addr)
    }

    @objc private func pullPickerChanged() {
        userPickedPullAddress = true
        selectedPullAddress = pullPicker.selectedItem?.representedObject as? String
    }

    @objc private func loginChanged(_ sender: NSSwitch) {
        model.setLaunchAtLogin(sender.state == .on)
    }

    @objc private func muteChanged(_ sender: NSSwitch) {
        model.setOutputMuted(sender.state == .on)
    }

    @objc private func openLoginSettings() {
        model.openLoginItemsSettings()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func configureAction(_ button: NSButton, _ symbol: String, _ action: Selector, _ tip: String) {
        button.bezelStyle = .rounded
        button.controlSize = .regular
        button.font = .systemFont(ofSize: 12, weight: .medium)
        button.image = Symbols.image(symbol, pointSize: 12, weight: .medium)
        button.imagePosition = .imageLeading
        button.imageHugsTitle = true
        button.target = self
        button.action = action
        button.toolTip = tip
        button.setContentHuggingPriority(.defaultLow, for: .horizontal)
    }

    private func renderBluetooth(_ s: AudioSnapshot) {
        disconnectButton.isHidden = !s.showColumnDisconnect
        disconnectButton.isEnabled = s.columnDisconnectEnabled
        let sig = s.pullCandidates.map { "\($0.address)|\($0.name)" }
        if sig != pullMenuSignature {
            pullMenuSignature = sig
            pullPicker.removeAllItems()
            for c in s.pullCandidates {
                pullPicker.addItem(withTitle: c.name)
                pullPicker.lastItem?.representedObject = c.address
            }
        }
        let addrs = s.pullCandidates.map(\.address)
        if !(userPickedPullAddress && selectedPullAddress.map(addrs.contains) == true) {
            userPickedPullAddress = false
            selectedPullAddress = s.preferredPullAddress
        }
        if let sel = selectedPullAddress, let idx = addrs.firstIndex(of: sel) {
            pullPicker.selectItem(at: idx)
        }
        pullPicker.isHidden = s.pullCandidates.count < 2
        pullPicker.isEnabled = s.pullEnabled
        pullButton.isEnabled = s.pullEnabled
    }

    // Self-held width constraints survive detachesHiddenViews; constraints to the stack do not.
    private func add(_ view: NSView, to stack: NSStackView, width: CGFloat) {
        view.translatesAutoresizingMaskIntoConstraints = false
        view.widthAnchor.constraint(equalToConstant: width).isActive = true
        stack.addArrangedSubview(view)
    }

    private func makeColumn(_ views: [NSView]) -> NSStackView {
        let stack = makeStack(axis: .vertical, spacing: 6, alignment: .leading, detach: true)
        stack.setHuggingPriority(.required, for: .vertical)
        stack.setClippingResistancePriority(.required, for: .vertical)
        stack.setContentCompressionResistancePriority(.required, for: .vertical)
        for v in views {
            add(v, to: stack, width: Layout.columnWidth)
        }
        return stack
    }

    private func sectionHeader(_ title: String, symbol: String, accessory: NSView?) -> NSView {
        let icon = NSImageView(image: Symbols.image(symbol, pointSize: 11, weight: .semibold))
        icon.contentTintColor = .secondaryLabelColor
        icon.imageScaling = .scaleProportionallyDown
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 14),
            icon.heightAnchor.constraint(equalToConstant: 14),
        ])
        let label = NSTextField(labelWithString: "")
        label.attributedStringValue = NSAttributedString(
            string: title.uppercased(),
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: NSColor.secondaryLabelColor,
                .kern: 0.6,
            ]
        )
        label.setAccessibilityLabel(title)
        let row = makeStack([icon, label, makeSpacer()] + (accessory.map { [$0] } ?? []), axis: .horizontal, spacing: 6, alignment: .centerY)
        row.distribution = .fill
        row.heightAnchor.constraint(equalToConstant: 20).isActive = true
        return row
    }

    private func makeFooterRow() -> NSView {
        loginSwitch.controlSize = .mini
        loginSwitch.target = self
        loginSwitch.action = #selector(loginChanged)
        loginSwitch.setAccessibilityLabel("Launch at login")
        let quit = NSButton(title: "Quit", target: self, action: #selector(quit))
        quit.bezelStyle = .rounded
        quit.controlSize = .small
        quit.font = .systemFont(ofSize: 11, weight: .medium)
        quit.toolTip = "Quit AudioBar"
        let footer = makeStack([loginSwitch, makeLabel("Launch at login", size: 12, color: .secondaryLabelColor), makeSpacer(), quit], axis: .horizontal, spacing: 6, alignment: .centerY)
        footer.distribution = .fill
        return footer
    }

    private func configureNoteRow() {
        noteLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        noteLabel.preferredMaxLayoutWidth = Layout.contentWidth - 140
        settingsButton.title = "Login Items Settings…"
        settingsButton.bezelStyle = .recessed
        settingsButton.isBordered = false
        settingsButton.font = .systemFont(ofSize: 11, weight: .medium)
        settingsButton.contentTintColor = .controlAccentColor
        settingsButton.target = self
        settingsButton.action = #selector(openLoginSettings)
        settingsButton.setContentHuggingPriority(.required, for: .horizontal)
        settingsButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        settingsButton.isHidden = true
        noteRow.setViews([noteLabel, settingsButton], in: .leading)
        noteRow.isHidden = true
    }

    private func makeSpacer() -> NSView {
        let v = NSView(frame: .zero)
        v.setContentHuggingPriority(.init(1), for: .horizontal)
        return v
    }
}

enum Layout {
    static let width: CGFloat = 520
    static let margin: CGFloat = 14
    static let columnGap: CGFloat = 12
    static let contentWidth: CGFloat = width - margin * 2
    static let columnWidth: CGFloat = (contentWidth - columnGap * 2 - 1) / 2
}

@MainActor
private func makeLabel(
    _ text: String = "",
    size: CGFloat,
    weight: NSFont.Weight = .regular,
    color: NSColor,
    lines: Int = 1,
    hidden: Bool = false
) -> NSTextField {
    let l = NSTextField(labelWithString: text)
    l.font = .systemFont(ofSize: size, weight: weight)
    l.textColor = color
    l.maximumNumberOfLines = lines
    l.usesSingleLineMode = lines == 1
    if lines > 1 {
        l.lineBreakMode = .byWordWrapping
    }
    l.isHidden = hidden
    return l
}

@MainActor
private func makeStack(
    _ views: [NSView] = [],
    axis: NSUserInterfaceLayoutOrientation,
    spacing: CGFloat,
    alignment: NSLayoutConstraint.Attribute,
    detach: Bool = false
) -> NSStackView {
    let s = NSStackView(views: views)
    s.orientation = axis
    s.spacing = spacing
    s.alignment = alignment
    s.detachesHiddenViews = detach
    return s
}

private final class SliderRow: NSView {
    enum Style {
        case volume(symbol: String)
        case balance
    }

    var onChanged: ((Double) -> Void)?
    private let style: Style
    private let slider = NSSlider(frame: .zero)
    private let iconView = NSImageView(frame: .zero)
    private let valueLabel = NSTextField(labelWithString: "")
    private var appliedSymbol: String?

    var value: Double {
        get { slider.doubleValue }
        set {
            slider.doubleValue = newValue
            updateValueLabel()
        }
    }

    var isEnabled: Bool {
        get { slider.isEnabled }
        set {
            guard slider.isEnabled != newValue else { return }
            slider.isEnabled = newValue
            iconView.contentTintColor = newValue ? .secondaryLabelColor : .tertiaryLabelColor
            updateValueLabel()
        }
    }

    var symbol: String? {
        get { appliedSymbol }
        set {
            guard case .volume = style, let newValue, newValue != appliedSymbol else { return }
            appliedSymbol = newValue
            iconView.image = Symbols.image(newValue, pointSize: 12, weight: .regular)
        }
    }

    init(style: Style, accessibilityLabel: String) {
        self.style = style
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        slider.minValue = 0
        slider.maxValue = 1
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(sliderChanged)
        slider.translatesAutoresizingMaskIntoConstraints = false
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        slider.setAccessibilityLabel(accessibilityLabel)
        addSubview(slider)

        let leading: NSView
        let trailing: NSView
        let rowHeight: CGFloat
        switch style {
        case .volume(let sym):
            appliedSymbol = sym
            iconView.image = Symbols.image(sym, pointSize: 12, weight: .regular)
            iconView.contentTintColor = .secondaryLabelColor
            iconView.imageScaling = .scaleProportionallyDown
            iconView.setAccessibilityElement(false)
            valueLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            valueLabel.textColor = .secondaryLabelColor
            valueLabel.alignment = .right
            valueLabel.setAccessibilityElement(false)
            leading = iconView
            trailing = valueLabel
            slider.controlSize = .small
            rowHeight = 22
        case .balance:
            leading = Self.mark("L", .center)
            trailing = Self.mark("R", .left)
            slider.controlSize = .mini
            rowHeight = 16
        }
        leading.translatesAutoresizingMaskIntoConstraints = false
        trailing.translatesAutoresizingMaskIntoConstraints = false
        addSubview(leading)
        addSubview(trailing)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: rowHeight),
            leading.leadingAnchor.constraint(equalTo: leadingAnchor),
            leading.centerYAnchor.constraint(equalTo: centerYAnchor),
            leading.widthAnchor.constraint(equalToConstant: 16),
            slider.leadingAnchor.constraint(equalTo: leading.trailingAnchor, constant: 6),
            slider.centerYAnchor.constraint(equalTo: centerYAnchor),
            trailing.leadingAnchor.constraint(equalTo: slider.trailingAnchor, constant: 6),
            trailing.trailingAnchor.constraint(equalTo: trailingAnchor),
            trailing.centerYAnchor.constraint(equalTo: centerYAnchor),
            trailing.widthAnchor.constraint(equalToConstant: 34),
        ])
        if case .volume = style {
            iconView.heightAnchor.constraint(equalToConstant: 16).isActive = true
        }
        updateValueLabel()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError()
    }

    @objc private func sliderChanged(_ sender: NSSlider) {
        updateValueLabel()
        onChanged?(sender.doubleValue)
    }

    private func updateValueLabel() {
        guard case .volume = style else { return }
        valueLabel.stringValue = slider.isEnabled ? "\(Int((slider.doubleValue * 100).rounded()))%" : "—"
        valueLabel.textColor = slider.isEnabled ? .secondaryLabelColor : .tertiaryLabelColor
        slider.setAccessibilityValueDescription(valueLabel.stringValue)
    }

    private static func mark(_ text: String, _ alignment: NSTextAlignment) -> NSTextField {
        let l = makeLabel(text, size: 9, weight: .semibold, color: .tertiaryLabelColor)
        l.alignment = alignment
        l.setAccessibilityElement(false)
        return l
    }
}

private final class Hairline: NSView {
    private let vertical: Bool

    init(vertical: Bool) {
        self.vertical = vertical
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: vertical ? .horizontal : .vertical)
        setContentCompressionResistancePriority(.required, for: vertical ? .horizontal : .vertical)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError()
    }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = NSColor.separatorColor.cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        vertical ? NSSize(width: 1, height: NSView.noIntrinsicMetric) : NSSize(width: NSView.noIntrinsicMetric, height: 1)
    }
}

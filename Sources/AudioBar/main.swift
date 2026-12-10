import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let model = AudioModel()
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var popoverController: PopoverViewController!
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var appliedSymbol: String?
    private var ignoreResignUntil = Date.distantPast
    private var menuTracking = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        ProcessInfo.processInfo.disableAutomaticTermination("AudioBar stays in the menu bar")
        ProcessInfo.processInfo.disableSuddenTermination()
        installMainMenu()

        popoverController = PopoverViewController(model: model)
        popover.contentViewController = popoverController
        _ = popoverController.view
        popover.contentSize = popoverController.preferredContentSize
        popover.behavior = .applicationDefined
        popover.animates = true
        popover.delegate = self

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.autosaveName = "AudioBar"
        if let button = statusItem.button {
            button.imagePosition = .imageOnly
            button.image = Symbols.image("speaker.wave.2.fill", pointSize: 16, description: "AudioBar")
            button.target = self
            button.action = #selector(togglePopover(_:))
            // Mouse-up avoids the opening click also firing the outside-click close monitor.
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.setAccessibilityLabel("AudioBar")
        }

        model.onChange = { [weak self] in
            self?.updateStatusItem()
            self?.popoverController.render()
        }
        model.start()
        updateStatusItem()

        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(appDidResignActive), name: NSApplication.didResignActiveNotification, object: nil)
        nc.addObserver(self, selector: #selector(menuTrackingBegan), name: NSMenu.didBeginTrackingNotification, object: nil)
        nc.addObserver(self, selector: #selector(menuTrackingEnded), name: NSMenu.didEndTrackingNotification, object: nil)
    }

    @objc private func menuTrackingBegan() { menuTracking = true }
    @objc private func menuTrackingEnded() { menuTracking = false }
    func applicationWillTerminate(_ notification: Notification) { removeMonitors() }
    func popoverDidClose(_ notification: Notification) { removeMonitors() }

    @objc private func togglePopover(_ sender: Any?) {
        popover.isShown ? closePopover() : showPopover()
    }

    @objc private func appDidResignActive() {
        if !menuTracking && Date() >= ignoreResignUntil { closePopover() }
    }

    private func showPopover() {
        guard let button = statusItem.button else { return }
        ignoreResignUntil = Date().addingTimeInterval(0.35)
        NSApp.activate()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        installMonitors()
    }

    private func closePopover() {
        removeMonitors()
        if popover.isShown { popover.performClose(nil) }
    }

    private func installMonitors() {
        removeMonitors()
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            // Defer removal so we never remove a monitor inside its own callback.
            DispatchQueue.main.async {
                guard let self, !self.menuTracking else { return }
                self.closePopover()
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return event }
            DispatchQueue.main.async { self?.closePopover() }
            return nil
        }
    }

    private func removeMonitors() {
        if let m = globalMonitor {
            NSEvent.removeMonitor(m)
            globalMonitor = nil
        }
        if let m = localMonitor {
            NSEvent.removeMonitor(m)
            localMonitor = nil
        }
    }

    private func updateStatusItem() {
        guard let button = statusItem.button else { return }
        let symbol = model.snapshot.statusSymbol
        if appliedSymbol != symbol {
            appliedSymbol = symbol
            button.image = Symbols.image(symbol, pointSize: 16, description: "AudioBar")
        }
        let tip = model.snapshot.statusToolTip
        if button.toolTip != tip { button.toolTip = tip }
    }

    private func installMainMenu() {
        let mainMenu = NSMenu(), appItem = NSMenuItem(), appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "Quit AudioBar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)
        NSApp.mainMenu = mainMenu
    }
}

let application = NSApplication.shared
application.setActivationPolicy(.accessory)
let appDelegate = AppDelegate()
application.delegate = appDelegate
application.run()

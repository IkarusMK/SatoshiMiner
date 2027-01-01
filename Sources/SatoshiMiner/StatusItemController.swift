import AppKit
import Observation
import SwiftUI

/// The menu bar symbol and the popover below it.
///
/// The popover never closes by itself (`.applicationDefined`). Otherwise two
/// places decide about the same click: macOS closes it, and the symbol's
/// action opens it again right away.
@MainActor
final class StatusItemController: NSObject, NSPopoverDelegate {
    private static let symbolSize: CGFloat = 16
    private static let escapeKey: UInt16 = 53
    /// Events within this time still belong to the click that just toggled.
    private static let sameClick: TimeInterval = 0.3

    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let popover = NSPopover()
    let panel = PanelState()
    private let model: MinerModel
    private var monitors: [Any] = []
    private var openedAt: TimeInterval = 0
    private var closedOutsideAt: TimeInterval = 0

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(model: MinerModel) {
        self.model = model
        super.init()
        panel.showsSettings = !model.isConfigured
        let content = NSHostingController(rootView: PanelView(model: model, panel: panel))
        content.sizingOptions = .preferredContentSize
        popover.contentViewController = content
        popover.behavior = .applicationDefined
        popover.animates = false
        popover.delegate = self
        item.button?.target = self
        item.button?.action = #selector(toggle)
        // React on mouse down, like the symbols of macOS itself.
        item.button?.sendAction(on: .leftMouseDown)
        updateSymbol()
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(otherAppActivated), name: NSWorkspace.didActivateApplicationNotification, object: nil)
    }

    @objc func toggle() {
        if popover.isShown { return popover.close() }
        // The same click already arrived as an outside click and closed it.
        guard now - closedOutsideAt > Self.sameClick else { return }
        open()
    }

    private func open() {
        guard let button = item.button else { return }
        openedAt = now
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: true)
        popover.contentViewController?.view.window?.makeKey()
        watchForClosing()
    }

    func closeFromOutside() {
        guard popover.isShown, now - openedAt > Self.sameClick else { return }
        closedOutsideAt = now
        popover.close()
    }

    func popoverDidClose(_ notification: Notification) {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        // Reset now, so the panel opens in the right size next time instead
        // of visibly jumping.
        panel.showsSettings = !model.isConfigured
    }

    private func watchForClosing() {
        let clicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.closeFromOutside() }
        }
        let keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == Self.escapeKey else { return event }
            MainActor.assumeIsolated { self?.popover.close() }
            return nil
        }
        monitors = [clicks, keys].compactMap { $0 }
    }

    @objc private func otherAppActivated(_ notification: Notification) {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if app != .current { closeFromOutside() }
    }

    /// Redraws the symbol whenever mining starts or stops.
    private func updateSymbol() {
        let isMining = withObservationTracking { model.isMining } onChange: { [weak self] in
            Task { @MainActor in self?.updateSymbol() }
        }
        item.button?.image = BitcoinSymbol.image(isMining: isMining, size: Self.symbolSize)
        item.button?.setAccessibilityLabel(isMining ? String(localized: "SatoshiMiner, mining") : String(localized: "SatoshiMiner, waiting"))
    }
}

import AppKit
import CrossBarAccounts
import KeyboardShortcuts
import SwiftUI

/// Owns the menu-bar status item and the panel that shows the dashboard.
///
/// Deliberately not SwiftUI's `MenuBarExtra`: its `.window` panel never became a proper key window for
/// text input (the Settings shortcut recorder silently ignored key presses) and there is no public API
/// to present it programmatically. A plain `NSStatusItem` + a key-capable `NSPanel` gives a real key
/// window and a real show/hide pair the global shortcut can call directly.
@MainActor
final class StatusItemController: NSObject {
    private let container: AppContainer
    private let statusItem: NSStatusItem
    private var stripGate = StripGate()
    private let panel: MenuBarPanel
    private let heightController: PanelHeightController
    private lazy var outsideClickMonitor = PanelOutsideClickMonitor(
        panel: panel,
        statusItem: statusItem,
        isMorphing: { [weak self] in self?.heightController.isMorphing ?? false },
        onInsidePanelClick: { [weak self] in self?.panel.clearStrayFocus() },
        onDismiss: { [weak self] in self?.hidePanel() }
    )
    private let host: NSHostingView<AnyView>

    init(container: AppContainer) {
        self.container = container
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.statusItem = statusItem

        let host = NSHostingView(
            rootView: AnyView(
                DashboardView()
                    .reduceAnimationsWhenRequested()
                    .environment(container)
                    .environment(container.layout)
                    .environment(container.limitsStore)
                    .environment(container.renaming)
                    .environment(container.usageHistory)
                    .environment(container.sessionList)
                    .environment(container.sessionSync)
                    .environment(container.popover)
            )
        )
        self.host = host

        let panel = MenuBarPanel(contentRect: NSRect(
            x: 0,
            y: 0,
            width: PanelMetrics.width,
            height: PanelHeightController.defaultHeight
        ))
        self.panel = panel
        heightController = PanelHeightController(
            panel: panel,
            currentScreen: { container.popover.screen },
            currentTab: { container.popover.dashboardTab }
        )

        super.init()

        configurePanel()
        configureStatusItem()
        updateImage()

        KeyboardShortcuts.onKeyUp(for: .togglePopover) { [weak self] in
            AppLog.info(.statusItem, "Global shortcut fired; toggling popover")
            self?.togglePopover()
        }

        panel.onDismiss = { [weak self] in
            self?.hidePanel()
        }
        AppNotifications.shared.registerAsDelegate { [weak self] in
            guard let self else { return }
            container.popover.screen = .dashboard
            if panel.isVisible {
                container.popover.dashboardTab = .usage
                panel.makeKeyAndOrderFront(nil)
                statusItem.button?.highlight(true)
            } else {
                showPanel(dashboardTab: .usage)
            }
        }

        heightController.installBridge()

        let shortcut = KeyboardShortcuts.getShortcut(for: .togglePopover)?.description ?? "none"
        AppLog.info(.statusItem, "Status item ready (button: \(self.statusItem.button != nil), shortcut: \(shortcut))")
    }

    private func configurePanel() {
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        panel.hasShadow = true
        panel.isMovable = false
        panel.animationBehavior = .none
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        panel.host(host)
    }

    private func configureStatusItem() {
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(statusButtonClicked)
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }

    /// Shows a strip only when its content changed: setting even an identical image costs a full
    /// status-item redraw through WindowServer on macOS 26+.
    struct StripGate {
        private var shown: MenuBarContent?

        mutating func show(_ content: MenuBarContent, using show: (MenuBarContent) -> Void) {
            guard content != shown else { return }
            shown = content
            show(content)
        }
    }

    private func updateImage() {
        let content = withObservationTracking {
            container.hideFromScreenShare.isConcealing ? MenuBarContent(accounts: []) : MenuBarContentBuilder.build(
                cards: container.layout.enabledCards(),
                hiddenAccountIDs: container.display.menuBarHiddenAccountIDs,
                mergesSameKind: container.display.menuBarMergesSameKind,
                descriptors: container.layout.registry.descriptors(for:),
                data: container.limitsStore.data(for:)
            )
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(50))
                self?.updateImage()
            }
        }
        stripGate.show(content) { content in
            statusItem.button?.image = MenuBarStripRenderer.image(for: content)
                ?? MenuBarStripRenderer.appIcon
        }
    }

    @objc private func statusButtonClicked() {
        let event = NSApp.currentEvent
        let isContextClick = event?.type == .rightMouseUp
            || event?.modifierFlags.contains(.control) == true
        if isContextClick {
            showContextMenu()
        } else {
            togglePopover()
        }
    }

    /// Right-click / control-click on the status item: a native menu mirroring the Settings and Quit
    /// items in the popover footer's Options menu (same titles, symbols, and ⌘ shortcuts). Assigning
    /// `statusItem.menu` for the span of one `performClick` shows the menu anchored under the item and
    /// highlights the button, then clearing it restores the left-click toggle behavior.
    private func showContextMenu() {
        if panel.isVisible { hidePanel() }

        let menu = NSMenu()
        menu.addItem(ClosureMenuItem(title: "Settings", systemSymbol: "gearshape", keyEquivalent: ",") { [weak self] in
            self?.openSettings()
        })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(title: "Quit CrossBar", systemSymbol: "power", keyEquivalent: "q") {
            NSApplication.shared.terminate(nil)
        })

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    private func openSettings() {
        container.popover.screen = .settings
        if !panel.isVisible {
            showPanel()
        }
    }

    func togglePopover() {
        if panel.isVisible {
            hidePanel()
        } else {
            showPanel()
        }
    }

    private func showPanel(dashboardTab: DashboardTab = .preferred()) {
        guard let button = statusItem.button, let buttonWindow = button.window else {
            AppLog.error(.statusItem, "Cannot show panel: status item has no button")
            return
        }
        let buttonRectOnScreen = buttonWindow.convertToScreen(button.convert(button.bounds, to: nil))
        heightController.prepareForOpening(below: buttonRectOnScreen, tab: dashboardTab)
        container.popover.show(dashboardTab: dashboardTab)
        container.panelDidOpen()

        host.layoutSubtreeIfNeeded()

        panel.makeKeyAndOrderFront(nil)
        panel.clearStrayFocus()
        button.highlight(true)
        outsideClickMonitor.start()
    }

    private func hidePanel() {
        dismissOverlays()
        panel.clearStrayFocus()
        heightController.saveBeforeClosing()
        container.popover.popoverShown = false
        panel.orderOut(nil)
        outsideClickMonitor.stop()
        statusItem.button?.highlight(false)
        heightController.finishClosing()
    }

    private func dismissOverlays() {
        HoverTooltips.dismissAll()
        HoverPopoverState.dismissAll()
        ReducedMotionPopoverController.dismissAll()
    }
}

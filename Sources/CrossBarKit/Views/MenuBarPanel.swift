import AppKit
import KeyboardShortcuts
import SwiftUI

/// The dashboard's host window: a borderless, **non-activating** panel that can still become key.
///
/// This is the fix for `NSPopover`'s fundamental limitation in a menu-bar accessory app. A popover's
/// window is only key while the whole app is active, and activating an `LSUIElement` app is
/// asynchronous — on macOS 26+ it lands several runloop ticks later or is denied — so the popover is
/// on-screen but not key, the keystroke goes to the focused status-item button instead (Enter
/// re-toggles it shut; Esc is lost), and you need a second click/keypress. A `.nonactivatingPanel`
/// whose `canBecomeKey` is `true` becomes key the instant it's ordered front, *without* activating the
/// app, so keyboard input (Esc/Return navigation, the Settings shortcut recorder) works on the first
/// try. (The pattern keyboard-first menu-bar apps use; cross-checked via GitHits.)
class MenuBarPanel: NSPanel {
    static let cornerRadius: CGFloat = 20

    /// A clear, borderless panel whose frame view is clipped to the rounded shape. The clip lives on
    /// the frame view, not the content view: AppKit inserts a sheet's dimming view as the content
    /// view's sibling, so only the frame view's mask keeps it inside the rounded corners.
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        guard let frameView = contentView?.superview else { return }
        frameView.wantsLayer = true
        frameView.layer?.cornerRadius = Self.cornerRadius
        frameView.layer?.cornerCurve = .continuous
        frameView.layer?.masksToBounds = true
    }

    var onDismiss: (() -> Void)?
    private var ignoresClick = false

    /// Hosts the dashboard one level below the content view. Under the SwiftUI App lifecycle a hosting
    /// view that is its window's content view resizes the window to its root size on every layout,
    /// whatever its `sizingOptions` (`animatesWindowRootSize`), which fought `PanelHeightController` for
    /// the frame until AppKit threw "more Update Constraints in Window passes than there are views".
    func host(_ view: NSHostingView<some View>) {
        guard let contentView else { return }
        view.sizingOptions = []
        view.layerContentsRedrawPolicy = .duringViewResize
        view.frame = contentView.bounds
        view.autoresizingMask = [.width, .height]
        contentView.addSubview(view)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func makeKeyAndOrderFront(_ sender: Any?) {
        let configuredLevel = level
        super.makeKeyAndOrderFront(sender)
        // AppKit can reset the panel to the normal window level on macOS 27 (#1773).
        level = configuredLevel
    }

    /// A click on the panel while it isn't key (the app deactivated, or a menu or popover took key)
    /// makes it key first. Otherwise AppKit spends the click on making the panel key and the view under
    /// the pointer never sees it, so a double-click on a name reads as one click and opens no rename.
    /// A click that belongs to a reset popover stops here, along with the rest of its double-click.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, !(ignoresClick && event.clickCount > 1) {
            ignoresClick = HoverPopoverState.takesClick(at: convertPoint(toScreen: event.locationInWindow))
        }
        if ignoresClick, [.leftMouseDown, .leftMouseDragged, .leftMouseUp].contains(event.type) { return }
        if !isKeyWindow, attachedSheet == nil,
           [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type) {
            makeKey()
        }
        super.sendEvent(event)
    }

    /// Settings stays mounted offscreen until the panel closes, where its shortcut recorder is disabled.
    /// A disabled recorder still accepts focus, and then records the next key press as the global
    /// shortcut, so the panel refuses to focus it.
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        if let recorder = responder as? KeyboardShortcuts.RecorderCocoa, !recorder.isEnabled { return false }
        return super.makeFirstResponder(responder)
    }

    /// Drops keyboard focus inside the panel so a clicked plain-styled control (a metric row's
    /// Used/Left + reset toggles) doesn't keep the system focus ring lingering as a stray outline:
    /// AppKit leaves the control first responder until focus moves, which a click on empty space or a
    /// close otherwise never does. Skips a live text field, whose focus is the user's intent, but not the
    /// shortcut recorder: AppKit can focus it without a click, and then it records the next key press.
    func clearStrayFocus() {
        let recording = (firstResponder as? NSTextView)?.delegate is KeyboardShortcuts.RecorderCocoa
        guard recording || !(firstResponder is NSText) else { return }
        _ = makeFirstResponder(nil)
    }
}

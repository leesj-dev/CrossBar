import AppKit
import SwiftUI

/// A page of the panel, which scrolls under the bars `panelBars` sets above and below it.
struct PopoverScrollView<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView(.vertical) {
            content
        }
        .scrollIndicators(.never)
        .scrollBounceBehavior(.basedOnSize)
    }
}

extension CoordinateSpaceProtocol where Self == NamedCoordinateSpace {
    /// The panel's own area, which a page can be taller than while the panel grows to it.
    static var panel: NamedCoordinateSpace { .named("panel") }
}

extension View {
    /// Sets `top` and `bottom` over a scrolling page of the panel. Content scrolls cleanly under the
    /// top bar, which hides it. Content under the bottom bar blurs behind it unless `opaqueFooter` is
    /// true (in which case the bottom bar hides content behind the panel's color, matching the top bar):
    /// from macOS 27 with the system's soft scroll edge effect, before it with frosted glass. Nothing is
    /// drawn behind the bottom bar while nothing is under it. While the panel isn't yet at the page's
    /// height, the bottom bar hides what is under it behind the panel's color. The bottom bar of a page taller than
    /// the `panel` coordinate space stays at that space's bottom edge.
    func panelBars(
        opaqueFooter: Bool = false,
        @ViewBuilder top: () -> some View,
        @ViewBuilder bottom: () -> some View
    ) -> some View {
        modifier(PanelBars(opaqueFooter: opaqueFooter, top: top(), bottom: bottom()))
    }
}

/// Where the page is under the bars. Read only where it is drawn, so scrolling redraws neither bar.
@Observable
@MainActor
private final class PanelBarsState {
    /// How much of the bottom bar's frost shows, from 0 with nothing under the bar to 1.
    var underBottom: CGFloat = 0
    var hasContentUnderBottom = false
    /// Whether the panel is at another height than this page's. A tab switch draws its new rows a frame
    /// before the panel takes their height, and in that frame they would show through the bottom bar.
    var isResizing = false
}

private struct FooterBackdrop: View {
    let opaque: Bool
    let state: PanelBarsState

    var body: some View {
        if opaque || state.isResizing {
            Theme.panelBody
        } else if #unavailable(macOS 27) {
            FooterFrost(opacity: state.underBottom)
                .padding(.top, -FooterFrost.reach)
        }
    }
}

private struct PanelBars<Top: View, Bottom: View>: ViewModifier {
    /// How far content must be under the bottom bar to frost it fully.
    private static var fullFrost: CGFloat { 12 }

    let opaqueFooter: Bool
    let top: Top
    let bottom: Bottom
    @State private var state = PanelBarsState()

    /// `opaqueFooter` must not pick a branch here: that would rebuild the page and its top bar.
    func body(content: Content) -> some View {
        let barred = content
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                let below = geometry.contentSize.height + geometry.contentInsets.bottom
                    - geometry.containerSize.height - geometry.contentOffset.y
                return min(max(below / Self.fullFrost, 0), 1)
            } action: { _, under in
                state.underBottom = under
                // The system's edge effect is all or nothing, so a point or less left over from rounding must
                // not count: it would draw a band above the footer of a page that fits.
                let isUnder = under * Self.fullFrost > 1
                if state.hasContentUnderBottom != isUnder { state.hasContentUnderBottom = isUnder }
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                guard let clampHeight = MenuBarPopover.clampHeight else { return false }
                let ideal = geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom
                return abs(geometry.visibleRect.height - clampHeight(ideal)) > 1
            } action: { _, resizing in
                state.isResizing = resizing
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                top.background(Theme.panelBody)
            }
        let footer = bottom.background { FooterBackdrop(opaque: opaqueFooter, state: state) }
            .visualEffect { bar, geometry in
                let panelBottom = geometry.bounds(of: .panel)?.maxY ?? geometry.size.height
                return bar.offset(y: min(0, panelBottom - geometry.size.height))
            }
        if #available(macOS 27, *) {
            barred
                .safeAreaBar(edge: .bottom, spacing: 0) { footer }
                .scrollEdgeEffectStyle(.soft, for: .bottom)
                .scrollEdgeEffectHidden(true, for: !opaqueFooter && state.hasContentUnderBottom ? .top : .vertical)
        } else {
            barred.safeAreaInset(edge: .bottom, spacing: 0) { footer }
        }
    }
}

/// The frosted glass behind the bottom bar before macOS 27: an in-window blur of what is under it, in
/// the material whose tint comes closest to the panel's, washed halfway back to the panel's color so the
/// tint barely shows. It is full from the panel's edge to just short of the bar's top and fades out a
/// little above it.
private struct FooterFrost: NSViewRepresentable {
    /// How far the frost reaches above the bar into the page.
    static let reach: CGFloat = 10

    let opacity: CGFloat

    func makeNSView(context: Context) -> FrostView { FrostView() }

    func updateNSView(_ view: FrostView, context: Context) {
        view.alphaValue = opacity
    }

    final class FrostView: NSView {
        private let blur = NSVisualEffectView()
        private let wash = CALayer()
        private let fade = CAGradientLayer()

        init() {
            super.init(frame: .zero)
            blur.material = .menu
            blur.blendingMode = .withinWindow
            blur.state = .active
            addSubview(blur)
            wantsLayer = true
            wash.zPosition = 1
            layer?.addSublayer(wash)
            fade.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
            fade.startPoint = CGPoint(x: 0.5, y: 0)
            fade.endPoint = CGPoint(x: 0.5, y: 1)
            layer?.mask = fade
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            needsLayout = true
        }

        override func layout() {
            super.layout()
            blur.frame = bounds
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            fade.frame = bounds
            wash.frame = bounds
            effectiveAppearance.performAsCurrentDrawingAppearance {
                wash.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.5).cgColor
            }
            let fadeLength = FooterFrost.reach + 4
            fade.locations = [0, NSNumber(value: Double(max(bounds.height - fadeLength, 0) / max(bounds.height, 1))), 1]
            CATransaction.commit()
        }
    }
}

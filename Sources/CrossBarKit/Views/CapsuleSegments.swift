import AppKit
import SwiftUI

/// A row of choices on a capsule track, with a white thumb that slides to the chosen one.
struct CapsuleSegments<Value: Hashable>: View {
    let options: [(value: Value, label: String)]
    @Binding var selection: Value
    /// Picks a segment as the mouse goes down, like a native tab.
    var selectsOnPress = false
    /// Whether programmatic or user selection changes animate the sliding thumb.
    var animates = true

    @Environment(\.reduceAnimations) private var reduceAnimations

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.value) { segment($0.value, label: $0.label) }
        }
        .background {
            CapsuleThumb(
                count: options.count,
                selectedIndex: options.firstIndex { $0.value == selection },
                animates: animates && !reduceAnimations
            )
            .allowsHitTesting(false)
        }
        .padding(2)
        .frame(height: 28)
        .background(Theme.controlFill, in: Capsule())
    }

    private func segment(_ value: Value, label: String) -> some View {
        let isSelected = selection == value
        return Button {
            selection = value
        } label: {
            Text(label)
                .font(.system(size: 13, weight: isSelected ? .medium : .regular))
                .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in
            if selectsOnPress, !isSelected { selection = value }
        })
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The thumb, a layer on a `CASpringAnimation`: the render server slides it, so mounting the picked tab
/// on the main thread doesn't make it stutter.
private struct CapsuleThumb: NSViewRepresentable {
    let count: Int
    let selectedIndex: Int?
    let animates: Bool

    func makeNSView(context: Context) -> TrackView { TrackView() }

    func updateNSView(_ view: TrackView, context: Context) {
        view.select(selectedIndex, of: count, animated: animates)
    }

    final class TrackView: NSView {
        private let thumb = CALayer()
        private var count = 1
        private var selectedIndex: Int?

        init() {
            super.init(frame: .zero)
            wantsLayer = true
            thumb.cornerCurve = .continuous
            thumb.borderWidth = 0.5
            thumb.shadowOpacity = 0.12
            thumb.shadowRadius = 1.5
            thumb.shadowOffset = CGSize(width: 0, height: -1)
            layer?.addSublayer(thumb)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

        override var wantsUpdateLayer: Bool { true }

        override func updateLayer() {
            thumb.backgroundColor = NSColor(Theme.segmentThumb).cgColor
            thumb.borderColor = NSColor(Theme.hairline).cgColor
        }

        override func layout() {
            super.layout()
            // The panel's height morph lays this view out again at the same size, mid-slide.
            if thumb.bounds.size != slotSize { placeThumb(animated: false) }
        }

        func select(_ index: Int?, of count: Int, animated: Bool) {
            guard index != selectedIndex || count != self.count else { return }
            let slides = animated && selectedIndex != nil
            selectedIndex = index
            self.count = count
            placeThumb(animated: slides)
        }

        private var slotSize: CGSize {
            CGSize(width: bounds.width / CGFloat(max(count, 1)), height: bounds.height)
        }

        private func placeThumb(animated: Bool) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            thumb.isHidden = selectedIndex == nil
            guard let selectedIndex else { return }

            let from = thumb.presentation()?.position.x ?? thumb.position.x
            let frame = CGRect(origin: CGPoint(x: CGFloat(selectedIndex) * slotSize.width, y: 0), size: slotSize)
            let radius = frame.height / 2
            thumb.frame = frame
            thumb.cornerRadius = radius
            thumb.shadowPath = CGPath(
                roundedRect: thumb.bounds, cornerWidth: min(radius, frame.width / 2), cornerHeight: radius, transform: nil
            )
            thumb.removeAllAnimations()
            guard animated else { return }
            let slide = CASpringAnimation(
                perceptualDuration: Motion.springResponse, bounce: 1 - Motion.springDampingFraction
            )
            slide.keyPath = "position.x"
            slide.fromValue = from
            slide.toValue = thumb.position.x
            slide.duration = slide.settlingDuration
            thumb.add(slide, forKey: nil)
        }
    }
}

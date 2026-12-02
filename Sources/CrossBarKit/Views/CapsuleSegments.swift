import SwiftUI

/// A row of choices on a capsule track, with a white thumb that slides to the chosen one.
struct CapsuleSegments<Value: Hashable>: View {
    let options: [(value: Value, label: String)]
    @Binding var selection: Value
    var height: CGFloat = 28
    var fontSize: CGFloat = 13
    var segmentWidth: CGFloat?
    /// Picks a segment as the mouse goes down, like a native tab.
    var selectsOnPress = false
    /// Whether programmatic or user selection changes animate the sliding thumb.
    var animates = true

    @Environment(\.reduceAnimations) private var reduceAnimations

    var body: some View {
        let selectedIndex = options.firstIndex { $0.value == selection }
        let thumbAnimation: Animation? = reduceAnimations || !animates ? nil : Motion.spring
        HStack(spacing: 0) {
            ForEach(options, id: \.value) { segment($0.value, label: $0.label) }
        }
        // One persistent capsule slid by offset: pure CoreAnimation transform on the GPU, so the thumb
        // glides smoothly without matchedGeometryEffect layout passes or view insertion/removal.
        .background(alignment: .leading) {
            if let selectedIndex {
                GeometryReader { geo in
                    let slotWidth = segmentWidth ?? (geo.size.width / CGFloat(max(options.count, 1)))
                    Capsule()
                        .fill(Theme.segmentThumb)
                        .shadow(color: .black.opacity(0.12), radius: 1.5, y: 1)
                        .overlay { Capsule().strokeBorder(Theme.hairline, lineWidth: 0.5) }
                        .frame(width: slotWidth, height: geo.size.height)
                        .offset(x: CGFloat(selectedIndex) * slotWidth)
                        .animation(thumbAnimation, value: selectedIndex)
                }
                .allowsHitTesting(false)
            }
        }
        .padding(2)
        .frame(height: height)
        .background(Theme.controlFill, in: Capsule())
    }

    private func segment(_ value: Value, label: String) -> some View {
        let isSelected = selection == value
        return Button {
            selection = value
        } label: {
            Text(label)
                .font(.system(size: fontSize, weight: isSelected ? .medium : .regular))
                .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .frame(width: segmentWidth)
                .frame(maxWidth: segmentWidth == nil ? .infinity : nil, maxHeight: .infinity)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in
            if selectsOnPress, !isSelected { selection = value }
        })
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

import SwiftUI

/// What the sessions are grouped by, and by dragging the grips in which order.
struct SessionGroupList: View {
    private static let space = "session-groups"

    @Binding var order: SessionGroupOrder
    /// Those there are now, in `order`.
    let groupings: [SessionGrouping]
    let isOn: (SessionGrouping) -> Binding<Bool>

    @State private var frameStore = ReorderFrameStore()
    @State private var draggedID: String?
    @State private var lift: ReorderLift?

    var body: some View {
        VStack(spacing: 0) {
            ForEach(groupings, id: \.rawValue) { grouping in
                CheckboxMenuRow(title: grouping.title, isOn: isOn(grouping)) {
                    ReorderGrip().highPriorityGesture(dragGesture(for: grouping))
                }
                .opacity(draggedID == grouping.rawValue ? 0 : 1)
                .reorderFrame(id: grouping.rawValue, in: .named(Self.space))
            }
        }
        .onPreferenceChange(ReorderFramePreferenceKey.self) { [frameStore] in frameStore.frames = $0 }
        .overlay(alignment: .topLeading) {
            if let lift { ReorderLiftPreview(lift: lift) }
        }
        .coordinateSpace(name: Self.space)
    }

    private func dragGesture(for grouping: SessionGrouping) -> some Gesture {
        reorderDragGesture(
            id: grouping.rawValue,
            coordinateSpaceName: Self.space,
            frameStore: frameStore,
            active: $draggedID,
            lift: $lift,
            makeLift: { value in
                ReorderLift.make(
                    id: grouping.rawValue,
                    preview: AnyView(CheckboxMenuRow(title: grouping.title, isOn: isOn(grouping)) { ReorderGrip() }.liftedRowSurface()),
                    value: value, frames: frameStore.frames)
            },
            orderedIDs: { groupings.map(\.rawValue) },
            reorder: { order.move(grouping.rawValue, to: $0) }
        )
    }
}

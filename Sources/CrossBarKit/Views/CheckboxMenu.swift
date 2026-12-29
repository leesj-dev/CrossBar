import AppKit
import SwiftUI

/// A small menu of checkboxes above a list. It opens a popover, which stays open while several of them change, and in
/// which rows can be dragged.
struct CheckboxMenu<Rows: View>: View {
    let title: String
    @ViewBuilder let rows: Rows

    @Environment(PopoverState.self) private var popover: PopoverState?
    @Environment(\.reduceAnimations) private var reduceAnimations
    @State private var isOpen = false
    @State private var closedAt = Date.distantPast

    var body: some View {
        Button(action: toggle) { MenuLabel(title: title).contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .fixedSize()
            .motionAwarePopover(isPresented: presented, reduceAnimations: reduceAnimations, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 0) { rows }
                    .padding(6)
            }
            // The view outlives the panel, and would open the popover again with it.
            .onChange(of: popover?.popoverShown) { _, shown in
                if shown == false { isOpen = false }
            }
    }

    /// The popover closes itself on a click elsewhere. That can be the click on this button, which must not open it again,
    /// so the time is taken here: a change of `isOpen` is seen only after the button's action.
    private var presented: Binding<Bool> {
        Binding(
            get: { isOpen },
            set: {
                isOpen = $0
                if !$0 { closedAt = Date() }
            })
    }

    private func toggle() {
        isOpen = !isOpen && Date().timeIntervalSince(closedAt) > 0.3
    }
}

struct CheckboxMenuRow<Grip: View>: View {
    let title: String
    @Binding var isOn: Bool
    @ViewBuilder var grip: Grip

    var body: some View {
        HStack(spacing: 6) {
            grip
            Checkbox(title: title, isOn: $isOn)
                .fixedSize()
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .frame(minHeight: 26)
    }
}

extension CheckboxMenuRow where Grip == EmptyView {
    init(title: String, isOn: Binding<Bool>) {
        self.init(title: title, isOn: isOn) { EmptyView() }
    }
}

/// AppKit's checkbox. On macOS 26, nothing in a row with SwiftUI's can be dragged, however the two are laid out.
private struct Checkbox: NSViewRepresentable {
    let title: String
    @Binding var isOn: Bool

    func makeNSView(context: Context) -> NSButton {
        NSButton(checkboxWithTitle: title, target: context.coordinator, action: #selector(Coordinator.changed))
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.isOn = $isOn
        button.title = title
        button.state = isOn ? .on : .off
    }

    func makeCoordinator() -> Coordinator { Coordinator(isOn: $isOn) }

    @MainActor
    final class Coordinator: NSObject {
        var isOn: Binding<Bool>

        init(isOn: Binding<Bool>) { self.isOn = isOn }

        @objc func changed(_ button: NSButton) { isOn.wrappedValue = button.state == .on }
    }
}

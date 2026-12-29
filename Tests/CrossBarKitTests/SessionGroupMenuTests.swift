import SwiftUI
import XCTest
@testable import CrossBarKit

@MainActor @Observable
final class GroupChoice {
    var order = SessionGroupOrder.standard
    var on: Set<SessionGrouping> = [.device]

    func isOn(_ grouping: SessionGrouping) -> Binding<Bool> {
        Binding(get: { self.on.contains(grouping) }, set: { if $0 { self.on.insert(grouping) } else { self.on.remove(grouping) } })
    }
}

@MainActor
final class SessionGroupMenuTests: QuietWindowTestCase {
    private struct List: View {
        @Bindable var choice: GroupChoice
        var hidden: SessionGrouping?
        var body: some View {
            SessionGroupList(order: $choice.order, groupings: choice.order.groupings.filter { $0 != hidden }, isOn: choice.isOn)
        }
    }

    private struct Menu: View {
        @Bindable var choice: GroupChoice
        let popover: PopoverState
        let reduceAnimations: Bool
        var body: some View {
            CheckboxMenu(title: "Group") { SessionGroupList(order: $choice.order, groupings: choice.order.groupings, isOn: choice.isOn) }
                .environment(popover)
                .environment(\.reduceAnimations, reduceAnimations)
                .frame(width: 200, height: 100)
        }
    }

    private func drag(from start: CGPoint, to end: CGPoint, _ window: NSWindow, _ host: NSView) {
        send(.leftMouseDown, at: start, window, host)
        send(.leftMouseDragged, at: CGPoint(x: start.x, y: start.y + (end.y > start.y ? 6 : -6)), window, host)
        send(.leftMouseDragged, at: end, window, host)
        send(.leftMouseUp, at: end, window, host)
    }

    /// From the top.
    private func checkboxes(in view: NSView) -> [NSButton] {
        func all(_ view: NSView) -> [NSButton] { [view as? NSButton].compactMap { $0 } + view.subviews.flatMap(all) }
        return all(view).sorted { $0.convert($0.bounds, to: nil).minY > $1.convert($1.bounds, to: nil).minY }
    }

    func testDraggingAGripReordersTheGroups() async throws {
        let choice = GroupChoice()
        let (window, host) = show(List(choice: choice))
        try await Task.sleep(for: .milliseconds(50))
        let row = host.bounds.height / 3
        drag(from: CGPoint(x: 14, y: row * 2.5), to: CGPoint(x: 14, y: row * 0.4), window, host)
        try await waitUntil { choice.order.groupings == [.provider, .device, .project] }
        XCTAssertEqual(choice.on, [.device])
        try await Task.sleep(for: .milliseconds(500))
        let boxes = checkboxes(in: host)
        XCTAssertEqual(boxes.map(\.title), ["Provider", "Device", "Project"])
        XCTAssertEqual(boxes.map(\.state), [.off, .on, .off])
        // A press on a real checkbox waits for the pointer's next event, which isn't in the queue here.
        let last = try XCTUnwrap(boxes.last)
        let center = last.convert(NSPoint(x: last.bounds.midX, y: last.bounds.midY), to: host.superview)
        XCTAssertIdentical(host.hitTest(center), last, "something covers the checkbox")
        last.performClick(nil)
        try await waitUntil { choice.on == [.device, .project] }
    }

    /// With one Mac there is no Device to drag past, and it keeps its place for when there is.
    func testAHiddenGroupingKeepsItsPlace() async throws {
        let choice = GroupChoice()
        let (window, host) = show(List(choice: choice, hidden: .device))
        try await Task.sleep(for: .milliseconds(50))
        let row = host.bounds.height / 2
        drag(from: CGPoint(x: 14, y: row * 1.5), to: CGPoint(x: 14, y: row * 0.4), window, host)
        try await waitUntil { choice.order.groupings == [.device, .provider, .project] }
    }

    func testTheListOpensBelowTheButtonAndClosesWithThePanel() async throws {
        for reduceAnimations in [false, true] {
            let popover = PopoverState()
            popover.popoverShown = true
            let (window, host) = show(Menu(choice: GroupChoice(), popover: popover, reduceAnimations: reduceAnimations))
            let before = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
            func list() -> NSWindow? { NSApp.windows.first { $0.isVisible && !before.contains(ObjectIdentifier($0)) } }

            click(CGPoint(x: 100, y: 50), window, host)
            try await waitUntil { list() != nil }
            XCTAssertLessThan(try XCTUnwrap(list()).frame.width, 160, "as wide as its rows")
            XCTAssertLessThan(try XCTUnwrap(list()).frame.midY, window.frame.midY, "the menu is at the top of the panel")

            click(CGPoint(x: 100, y: 50), window, host)
            try await waitUntil { list() == nil }
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertNil(list())

            click(CGPoint(x: 100, y: 50), window, host)
            try await waitUntil { list() != nil }
            popover.popoverShown = false
            try await waitUntil { list() == nil }
            window.close()
        }
    }

    /// AppKit closes the popover as the button is pressed, before the button does anything.
    func testTheClickThatClosedTheListDoesNotOpenItAgain() async throws {
        let (window, host) = show(Menu(choice: GroupChoice(), popover: PopoverState(), reduceAnimations: true))
        let before = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        func list() -> NSWindow? { NSApp.windows.first { $0.isVisible && !before.contains(ObjectIdentifier($0)) } }
        click(CGPoint(x: 100, y: 50), window, host)
        try await waitUntil { list() != nil }

        ReducedMotionPopoverController.dismissAll()
        try await waitUntil { list() == nil }
        click(CGPoint(x: 100, y: 50), window, host)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertNil(list())
        click(CGPoint(x: 100, y: 50), window, host)
        try await waitUntil { list() != nil }
        ReducedMotionPopoverController.dismissAll()
    }
}

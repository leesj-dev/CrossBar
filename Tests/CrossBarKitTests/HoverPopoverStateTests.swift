import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class HoverPopoverStateTests: XCTestCase {
    func testClickAfterResetDoesNotReachUnderlyingRow() async throws {
        HoverPopoverState.dismissAll()
        defer { HoverPopoverState.dismissAll() }
        let state = HoverPopoverState()
        state.openDetails()
        state.setPinned(true)
        XCTAssertTrue(HoverPopoverState.takesClick(at: .zero))
        XCTAssertFalse(state.isPresented)
        XCTAssertFalse(HoverPopoverState.takesClick(at: .zero))

        state.openDetails()
        state.resetPressed(at: .zero)
        state.dismiss()
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertTrue(HoverPopoverState.takesClick(at: .zero))
        XCTAssertFalse(HoverPopoverState.takesClick(at: .zero))
        state.openDetails()
        state.dismiss()
        XCTAssertFalse(HoverPopoverState.takesClick(at: .zero))
    }

    func testActivatingDetailsWithoutHoverKeepsThemOpenUntilDismissal() async throws {
        let state = HoverPopoverState(revealDelay: .zero, hideGrace: .zero)
        state.openDetails()
        XCTAssertTrue(state.isPresented)
        XCTAssertTrue(state.openedExplicitly)
        state.setPinned(true)
        state.setPinned(false)
        state.detailHover(false)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(state.isPresented)
        state.dismiss()
        XCTAssertFalse(state.isPresented)
        XCTAssertFalse(state.openedExplicitly)
    }

    func testAPinnedPopoverSurvivesHoverOutAndClosesWhenUnpinned() async throws {
        let state = HoverPopoverState(revealDelay: .zero, hideGrace: .zero)
        state.inlineHover(true)
        try await waitUntil { state.isPresented }

        state.setPinned(true)
        state.inlineHover(false)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(state.isPresented, "a pinned popover survives the pointer leaving its row")

        state.setPinned(false)

        try await waitUntil { !state.isPresented }
    }
}

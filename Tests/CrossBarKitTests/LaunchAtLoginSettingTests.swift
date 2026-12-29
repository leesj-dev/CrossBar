import Observation
import os
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class LaunchAtLoginSettingTests: XCTestCase {
    func testRapidChangesFinishInRequestOrder() async throws {
        let calls = OSAllocatedUnfairLock(initialState: [Bool]())
        let started = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let setting = LaunchAtLoginSetting(initialStatus: false, backgroundStatus: { calls.withLock { $0.last ?? false } },
                                           backgroundSetEnabled: { enabled in
                                               if enabled {
                                                   started.withLock { $0 = true }
                                                   release.wait()
                                               }
                                               calls.withLock { $0.append(enabled) }
                                           })
        setting.update(to: true)
        try await waitUntil { started.withLock { $0 } }
        setting.update(to: false)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(calls.withLock { $0.isEmpty })
        release.signal()
        try await waitUntil { calls.withLock { $0.count == 2 } }
        XCTAssertEqual(calls.withLock { $0 }, [true, false])
        XCTAssertFalse(setting.isEnabled)
    }

    func testAFailureIsStillToldWhenSettingsOpenAgainMeanwhile() async throws {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let setting = LaunchAtLoginSetting(initialStatus: false, backgroundStatus: { false }, backgroundSetEnabled: { _ in
            release.wait()
            throw TestError.rejected
        })
        setting.update(to: true)
        setting.refreshStatusInBackground()
        release.signal()
        try await waitUntil { setting.errorMessage != nil }
        XCTAssertFalse(setting.isEnabled)
    }

    func testFailedChangeRollsBackWithoutMakingASecondSystemCall() {
        let systemEnabled = false
        var requestedValues: [Bool] = []
        let setting = LaunchAtLoginSetting(
            currentStatus: { systemEnabled },
            setEnabled: { enabled in
                requestedValues.append(enabled)
                throw TestError.rejected
            }
        )

        setting.update(to: true)

        XCTAssertEqual(requestedValues, [true])
        XCTAssertFalse(setting.isEnabled)
        XCTAssertEqual(setting.errorMessage, LaunchAtLoginSetting.failureMessage)
    }

    func testLaterSuccessUpdatesTheSwitchAndClearsTheError() {
        var systemEnabled = false
        var shouldFail = true
        let setting = LaunchAtLoginSetting(
            currentStatus: { systemEnabled },
            setEnabled: { enabled in
                if shouldFail { throw TestError.rejected }
                systemEnabled = enabled
            }
        )
        setting.update(to: true)
        shouldFail = false

        setting.update(to: true)

        XCTAssertTrue(setting.isEnabled)
        XCTAssertNil(setting.errorMessage)
    }

    func testRefreshStatusReflectsExternalChangesWithoutUpdatingTheLoginItem() {
        var systemEnabled = false
        var requestedValues: [Bool] = []
        let setting = LaunchAtLoginSetting(
            currentStatus: { systemEnabled },
            setEnabled: { requestedValues.append($0) }
        )

        systemEnabled = true
        setting.refreshStatus()

        XCTAssertTrue(setting.isEnabled)
        XCTAssertTrue(requestedValues.isEmpty)
    }

    func testRefreshStatusClearsStaleErrorAfterExternalChange() {
        var systemEnabled = false
        let setting = LaunchAtLoginSetting(
            currentStatus: { systemEnabled },
            setEnabled: { _ in throw TestError.rejected }
        )
        setting.update(to: true)
        XCTAssertEqual(setting.errorMessage, LaunchAtLoginSetting.failureMessage)

        systemEnabled = true
        setting.refreshStatus()

        XCTAssertTrue(setting.isEnabled)
        XCTAssertNil(setting.errorMessage)
    }

    func testUnchangedRefreshDoesNotInvalidateStatusObservers() {
        let setting = LaunchAtLoginSetting(
            currentStatus: { false },
            setEnabled: { _ in XCTFail("Refreshing must not update the login item") }
        )
        let invalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = setting.isEnabled
        } onChange: {
            invalidated.withLock { $0 = true }
        }

        setting.refreshStatus()

        XCTAssertFalse(invalidated.withLock { $0 })
    }

    func testBackgroundRefreshRunsOffMainThreadAndUpdatesStatus() async {
        let ranOffMainThread = OSAllocatedUnfairLock(initialState: false)
        let setting = LaunchAtLoginSetting(
            initialStatus: false,
            backgroundStatus: {
                ranOffMainThread.withLock { $0 = !Thread.isMainThread }
                return true
            },
            backgroundSetEnabled: { _ in }
        )

        XCTAssertFalse(setting.isEnabled, "init with initialStatus must not query synchronously")

        setting.refreshStatusInBackground()

        for _ in 0..<50 where !setting.isEnabled {
            try? await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertTrue(ranOffMainThread.withLock { $0 })
        XCTAssertTrue(setting.isEnabled)
    }

    func testUpdateSupersedesInFlightBackgroundRefresh() async {
        let started = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        let systemEnabled = OSAllocatedUnfairLock(initialState: false)
        let firstCall = OSAllocatedUnfairLock(initialState: true)
        let setting = LaunchAtLoginSetting(
            initialStatus: false,
            backgroundStatus: {
                let isFirst = firstCall.withLock { value -> Bool in
                    let current = value
                    value = false
                    return current
                }
                if isFirst {
                    started.withLock { $0 = true }
                    release.wait()
                    return false
                }
                return systemEnabled.withLock { $0 }
            },
            backgroundSetEnabled: { enabled in
                systemEnabled.withLock { $0 = enabled }
            }
        )

        setting.refreshStatusInBackground()
        for _ in 0..<50 where !started.withLock({ $0 }) {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(started.withLock { $0 })

        setting.update(to: true)
        release.signal()

        for _ in 0..<50 where !systemEnabled.withLock({ $0 }) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        try? await Task.sleep(for: .milliseconds(30))

        XCTAssertTrue(setting.isEnabled)
        XCTAssertNil(setting.errorMessage)
    }

    private enum TestError: Error {
        case rejected
    }
}

import XCTest
@testable import BigDaddy

final class PresenceReportingTests: XCTestCase {
    func testLifecycleEventsNeverWaitForBrowser() {
        for event: EventType in [.start, .idle, .resume, .screenLock, .screenUnlock,
                                 .sleep, .wake, .shutdown, .systemShutdown, .forceKill] {
            XCTAssertFalse(event.needsActivityDetails)
        }
        XCTAssertTrue(EventType.heartbeat.needsActivityDetails)
        XCTAssertTrue(EventType.appSwitch.needsActivityDetails)
    }

    /// 全屏看视频几分钟不碰键鼠，人还在屏幕前：不能当成空闲，否则定时截图和使用时长一起停掉。
    func testWatchingVideoIsNotIdle() {
        func idle(_ seconds: Double, prevented: Bool?, audio: Bool?) -> Bool {
            BigDaddyClient.isIdle(secondsWithoutInput: seconds, threshold: 180,
                                  displaySleepPrevented: prevented, audioActive: audio)
        }
        XCTAssertFalse(idle(1200, prevented: true, audio: true))
        // 只占一条的都算走开：保持唤醒的工具不出声；放着音乐走开不阻止息屏
        XCTAssertTrue(idle(1200, prevented: true, audio: false))
        XCTAssertTrue(idle(1200, prevented: false, audio: true))
        // 读不出信号时按没有处理，维持原来只看键鼠的判断
        XCTAssertTrue(idle(1200, prevented: nil, audio: nil))
        XCTAssertFalse(idle(60, prevented: false, audio: false))
    }

    func testPlaybackSignalsAreNotReadBeforeTheIdleThreshold() {
        func unexpected() -> Bool? { XCTFail("还没到空闲阈值，不该去读播放信号"); return true }
        XCTAssertFalse(BigDaddyClient.isIdle(secondsWithoutInput: 60, threshold: 180,
                                             displaySleepPrevented: unexpected(), audioActive: unexpected()))
    }

    func testRecoveryDoesNotReportLockedOrSleepingMacAsActive() {
        XCTAssertEqual(EventType.currentPresence(isSleeping: true, isLocked: true, isIdle: false), .sleep)
        XCTAssertEqual(EventType.currentPresence(isSleeping: false, isLocked: true, isIdle: false), .screenLock)
        XCTAssertEqual(EventType.currentPresence(isSleeping: false, isLocked: false, isIdle: true), .idle)
        XCTAssertEqual(EventType.currentPresence(isSleeping: false, isLocked: false, isIdle: false), .resume)
    }
}

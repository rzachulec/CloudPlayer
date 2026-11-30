import XCTest
@testable import CloudPlayer

@MainActor
final class ToastTimerTests: XCTestCase {
    private func sleep(_ seconds: TimeInterval) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    func testFiresAfterDuration() async {
        let timer = ToastTimer(gracePeriod: 0.1)
        var fired = false
        timer.start(after: 0.05) { fired = true }
        await sleep(0.2)
        XCTAssertTrue(fired)
    }

    func testHeldTimerDoesNotFireUntilReleasedPlusGrace() async {
        let timer = ToastTimer(gracePeriod: 0.2)
        var fired = false
        timer.start(after: 0.05) { fired = true }
        timer.hold()
        await sleep(0.2)
        XCTAssertFalse(fired, "a held toast must outlive its duration")

        timer.release()
        await sleep(0.05)
        XCTAssertFalse(fired, "dismissal waits for the grace period after release")
        await sleep(0.4)
        XCTAssertTrue(fired)
    }

    func testReleaseKeepsRemainingDurationWhenLongerThanGrace() async {
        let timer = ToastTimer(gracePeriod: 0.05)
        var fired = false
        timer.start(after: 0.5) { fired = true }
        timer.hold()
        timer.release()
        await sleep(0.2)
        XCTAssertFalse(fired)
        await sleep(0.6)
        XCTAssertTrue(fired)
    }

    func testNewToastWhileHeldStaysPaused() async {
        let timer = ToastTimer(gracePeriod: 0.1)
        var fired: [Int] = []
        timer.start(after: 0.05) { fired.append(1) }
        timer.hold()
        timer.start(after: 0.05) { fired.append(2) }
        await sleep(0.2)
        XCTAssertEqual(fired, [])
        timer.release()
        await sleep(0.4)
        XCTAssertEqual(fired, [2], "only the latest toast's action runs")
    }

    func testCancelDisarms() async {
        let timer = ToastTimer(gracePeriod: 0.05)
        var fired = false
        timer.start(after: 0.05) { fired = true }
        timer.hold()
        timer.cancel()
        XCTAssertFalse(timer.isHeld)
        timer.release()
        await sleep(0.2)
        XCTAssertFalse(fired)
    }
}

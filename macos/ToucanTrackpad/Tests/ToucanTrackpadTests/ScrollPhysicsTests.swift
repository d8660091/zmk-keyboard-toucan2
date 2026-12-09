import XCTest
@testable import ToucanTrackpad

final class ScrollPhysicsTests: XCTestCase {
    func testActiveScrollingEmitsBeganThenChangedWithSubpixelRemainder() {
        var config = TrackpadConfig()
        config.scrollSpeed = 0.5
        config.scrollAcceleration = 0.0
        config.axisLockEnabled = false

        let physics = ScrollPhysics(config: config)

        let first = physics.processRawScroll(dx: 0, dy: 1, at: 1.000)
        XCTAssertEqual(first.count, 1)
        XCTAssertEqual(first[0].scrollPhase, .began)
        XCTAssertEqual(first[0].momentumPhase, .none)
        XCTAssertEqual(first[0].pixelY, 0) // 0.5 accumulated, truncated to 0
        XCTAssertEqual(first[0].exactY, 0.5, accuracy: 1e-6)

        let second = physics.processRawScroll(dx: 0, dy: 1, at: 1.010)
        XCTAssertEqual(second.count, 1)
        XCTAssertEqual(second[0].scrollPhase, .changed)
        XCTAssertEqual(second[0].pixelY, 1) // 0.5 + 0.5 = 1.0
    }

    func testBareTouchDoesNotEmitMayBegin() {
        let physics = ScrollPhysics()
        let events = physics.handleTouchDown(at: 1.0)
        XCTAssertTrue(events.isEmpty)
        XCTAssertTrue(physics.isTouching)
        XCTAssertTrue(physics.hasSeenTouchSignal)
    }

    func testF24LiftOffLaunchesMomentumDecaySequence() {
        var config = TrackpadConfig()
        config.scrollSpeed = 4.0
        config.scrollAcceleration = 0.0
        config.inertiaFriction = 0.90
        config.stopVelocity = 20.0
        config.axisLockEnabled = false

        let physics = ScrollPhysics(config: config)
        _ = physics.handleTouchDown(at: 1.000)
        _ = physics.processRawScroll(dx: 0, dy: 10, at: 1.005)
        _ = physics.processRawScroll(dx: 0, dy: 10, at: 1.013)
        _ = physics.processRawScroll(dx: 0, dy: 10, at: 1.021)

        let liftEvents = physics.handleTouchUp(at: 1.025)
        XCTAssertEqual(liftEvents.count, 1)
        XCTAssertEqual(liftEvents[0].scrollPhase, .ended)
        XCTAssertEqual(physics.state, .coasting)

        let m1 = physics.stepMomentum(dt: 1.0 / 60.0)
        XCTAssertEqual(m1.first?.momentumPhase, .begin)
        XCTAssertGreaterThan(m1.first?.exactY ?? 0, 0)

        var sawContinue = false
        var sawEnd = false
        for _ in 0..<200 {
            let step = physics.stepMomentum(dt: 1.0 / 60.0)
            for ev in step {
                if ev.momentumPhase == .continue { sawContinue = true }
                if ev.momentumPhase == .end { sawEnd = true }
            }
            if physics.state == .idle { break }
        }

        XCTAssertTrue(sawContinue)
        XCTAssertTrue(sawEnd)
        XCTAssertEqual(physics.state, .idle)
    }

    func testZeroMsStopOnTouchCancelsMomentumImmediately() {
        var config = TrackpadConfig()
        config.scrollSpeed = 4.0
        config.scrollAcceleration = 0.0

        let physics = ScrollPhysics(config: config)
        _ = physics.handleTouchDown(at: 1.000)
        _ = physics.processRawScroll(dx: 0, dy: 20, at: 1.005)
        _ = physics.processRawScroll(dx: 0, dy: 20, at: 1.013)
        _ = physics.handleTouchUp(at: 1.018)
        XCTAssertEqual(physics.state, .coasting)

        let stopEvents = physics.handleTouchDown(at: 1.030)
        XCTAssertEqual(stopEvents.count, 1)
        XCTAssertEqual(stopEvents[0].momentumPhase, .end)
        XCTAssertEqual(physics.state, .idle)
        XCTAssertEqual(physics.currentSpeed, 0, accuracy: 1e-6)
    }

    func testPauseBeforeLiftProducesZeroInertia() {
        var config = TrackpadConfig()
        config.scrollSpeed = 4.0

        let physics = ScrollPhysics(config: config)
        _ = physics.handleTouchDown(at: 1.000)
        _ = physics.processRawScroll(dx: 0, dy: 20, at: 1.005)
        _ = physics.processRawScroll(dx: 0, dy: 20, at: 1.015)

        // User pauses fingers for 80 ms before lifting
        let liftEvents = physics.handleTouchUp(at: 1.095)
        XCTAssertEqual(liftEvents.count, 1)
        XCTAssertEqual(liftEvents[0].scrollPhase, .ended)
        XCTAssertEqual(physics.state, .idle)
        XCTAssertEqual(physics.currentSpeed, 0, accuracy: 1e-6)
    }

    func testFallbackTimeoutWithoutF24LaunchesInertia() {
        var config = TrackpadConfig()
        config.scrollSpeed = 4.0
        config.fallbackLiftTimeoutMs = 55.0

        let physics = ScrollPhysics(config: config)
        XCTAssertFalse(physics.hasSeenTouchSignal)

        _ = physics.processRawScroll(dx: 0, dy: 15, at: 2.000)
        _ = physics.processRawScroll(dx: 0, dy: 15, at: 2.010)
        _ = physics.processRawScroll(dx: 0, dy: 15, at: 2.020)

        // Not yet timed out at 40 ms
        let early = physics.handleFallbackTimeout(at: 2.060)
        XCTAssertTrue(early.isEmpty)
        XCTAssertEqual(physics.state, .active)

        // At 55+ ms after last scroll event, fallback timeout ends active scroll and launches inertia
        let timedOut = physics.handleFallbackTimeout(at: 2.076)
        XCTAssertEqual(timedOut.first?.scrollPhase, .ended)
        XCTAssertEqual(physics.state, .coasting)
        XCTAssertGreaterThan(physics.currentSpeed, config.minInertiaVelocity)
    }

    func testAxisLockSuppressesSmallHorizontalNoiseAndAllowsBreakout() {
        var config = TrackpadConfig()
        config.scrollSpeed = 1.0
        config.scrollAcceleration = 0.0
        config.axisLockEnabled = true

        let physics = ScrollPhysics(config: config)
        // Strong vertical start locks to vertical
        let e1 = physics.processRawScroll(dx: 1, dy: 12, at: 1.000)
        XCTAssertEqual(e1[0].exactX, 0, accuracy: 1e-6)
        XCTAssertGreaterThan(e1[0].exactY, 0)

        // Small horizontal jitter should be suppressed
        let e2 = physics.processRawScroll(dx: 2, dy: 10, at: 1.010)
        XCTAssertEqual(e2[0].exactX, 0, accuracy: 1e-6)

        // Large intentional horizontal movement breaks out of vertical lock
        let e3 = physics.processRawScroll(dx: 30, dy: 5, at: 1.020)
        XCTAssertEqual(e3[0].exactX, 30, accuracy: 1e-6)
    }

    func testRefreshRateIndependence60HzVs120Hz() {
        var config = TrackpadConfig()
        config.scrollSpeed = 4.0
        config.scrollAcceleration = 0.0
        config.inertiaFriction = 0.952

        let physics60 = ScrollPhysics(config: config)
        let physics120 = ScrollPhysics(config: config)

        for p in [physics60, physics120] {
            _ = p.handleTouchDown(at: 1.000)
            _ = p.processRawScroll(dx: 0, dy: 15, at: 1.005)
            _ = p.processRawScroll(dx: 0, dy: 15, at: 1.013)
            _ = p.handleTouchUp(at: 1.018)
        }

        _ = physics60.stepMomentum(dt: 1.0 / 60.0)
        _ = physics120.stepMomentum(dt: 1.0 / 120.0)
        _ = physics120.stepMomentum(dt: 1.0 / 120.0)

        XCTAssertEqual(physics60.velocityY, physics120.velocityY, accuracy: 1e-6)
    }
}

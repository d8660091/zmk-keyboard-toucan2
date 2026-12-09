import XCTest
@testable import ToucanTrackpad

final class ScrollPhysicsTests: XCTestCase {
    func testActiveScrollingEmitsBeganThenChangedWithSubpixelRemainder() {
        var config = TrackpadConfig()
        config.scrollSpeed = 0.5
        config.scrollAcceleration = 0.0
        config.scrollSmoothing = 0.0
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
        _ = physics.stepActive(dt: 1.0 / 60.0)
        _ = physics.processRawScroll(dx: 0, dy: 10, at: 1.013)
        _ = physics.stepActive(dt: 1.0 / 60.0)
        _ = physics.processRawScroll(dx: 0, dy: 10, at: 1.021)

        let liftEvents = physics.handleTouchUp(at: 1.025)
        XCTAssertEqual(liftEvents.last?.scrollPhase, .ended)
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
        _ = physics.stepActive(dt: 1.0 / 60.0)
        _ = physics.processRawScroll(dx: 0, dy: 20, at: 1.015)

        // User pauses fingers for 80 ms before lifting
        let liftEvents = physics.handleTouchUp(at: 1.095)
        XCTAssertEqual(liftEvents.last?.scrollPhase, .ended)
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
        _ = physics.stepActive(dt: 1.0 / 60.0)
        _ = physics.processRawScroll(dx: 0, dy: 15, at: 2.010)
        _ = physics.stepActive(dt: 1.0 / 60.0)
        _ = physics.processRawScroll(dx: 0, dy: 15, at: 2.020)
        _ = physics.stepActive(dt: 1.0 / 60.0)

        // Not yet timed out at 40 ms
        let early = physics.handleFallbackTimeout(at: 2.060)
        XCTAssertTrue(early.isEmpty)
        XCTAssertEqual(physics.state, .active)

        // At 55+ ms after last scroll event, fallback timeout ends active scroll and launches inertia
        let timedOut = physics.handleFallbackTimeout(at: 2.076)
        XCTAssertEqual(timedOut.last?.scrollPhase, .ended)
        XCTAssertEqual(physics.state, .coasting)
        XCTAssertGreaterThan(physics.currentSpeed, config.minInertiaVelocity)
    }

    func testAxisLockSuppressesSmallHorizontalNoiseAndAllowsBreakout() {
        var config = TrackpadConfig()
        config.scrollSpeed = 1.0
        config.scrollAcceleration = 0.0
        config.scrollSmoothing = 0.0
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

    func testActiveSmoothingDistributesSlowTickAcrossVSyncFramesAndConservesDistance() {
        var config = TrackpadConfig()
        config.scrollSpeed = 3.2
        config.scrollAcceleration = 0.0
        config.scrollSmoothing = 0.55
        config.axisLockEnabled = false

        let physics = ScrollPhysics(config: config)
        let immediate = physics.processRawScroll(dx: 0, dy: 1, at: 1.000)
        XCTAssertTrue(immediate.isEmpty)
        XCTAssertTrue(physics.hasPendingActiveScroll)

        var frames: [ScrollOutputEvent] = []
        for _ in 0..<80 {
            let step = physics.stepActive(dt: 1.0 / 120.0)
            if step.isEmpty { break }
            frames.append(contentsOf: step)
        }

        XCTAssertGreaterThan(frames.count, 1)
        XCTAssertEqual(frames.first?.scrollPhase, .began)
        XCTAssertTrue(frames.dropFirst().allSatisfy { $0.scrollPhase == .changed })
        XCTAssertLessThan(frames.first?.exactY ?? 999, 0.8)

        let totalExactY = frames.reduce(0.0) { $0 + $1.exactY }
        XCTAssertEqual(totalExactY, 3.2, accuracy: 1e-6)
        XCTAssertFalse(physics.hasPendingActiveScroll)
    }

    func testActiveSmoothingDirectionReversalCancelsOpposingPendingBuffer() {
        var config = TrackpadConfig()
        config.scrollSpeed = 3.2
        config.scrollAcceleration = 0.0
        config.scrollSmoothing = 0.55
        config.axisLockEnabled = false

        let physics = ScrollPhysics(config: config)
        _ = physics.processRawScroll(dx: 0, dy: 5, at: 1.000)
        _ = physics.processRawScroll(dx: 0, dy: -1, at: 1.020)

        var totalExactY = 0.0
        for _ in 0..<80 {
            let step = physics.stepActive(dt: 1.0 / 120.0)
            if step.isEmpty { break }
            totalExactY += step.reduce(0.0) { $0 + $1.exactY }
        }

        XCTAssertEqual(totalExactY, -3.2, accuracy: 1e-6)
    }

    func testSlowSpeedCurveAttenuatesSlowTicksAndRemainsLinearWhenAccelZero() {
        var accelConfig = TrackpadConfig()
        accelConfig.scrollSpeed = 3.2
        accelConfig.scrollAcceleration = 0.35
        accelConfig.scrollSmoothing = 0.0
        accelConfig.axisLockEnabled = false

        let slowPhysics = ScrollPhysics(config: accelConfig)
        _ = slowPhysics.processRawScroll(dx: 0, dy: 1, at: 1.000)
        let slowTick = slowPhysics.processRawScroll(dx: 0, dy: 1, at: 1.120)

        let fastPhysics = ScrollPhysics(config: accelConfig)
        _ = fastPhysics.processRawScroll(dx: 0, dy: 4, at: 1.000)
        let fastTick = fastPhysics.processRawScroll(dx: 0, dy: 4, at: 1.010)
        let fastPerUnit = fastTick[0].exactY / 4.0

        XCTAssertLessThan(slowTick[0].exactY, 3.2)
        XCTAssertLessThan(slowTick[0].exactY, fastPerUnit)

        var linearConfig = accelConfig
        linearConfig.scrollAcceleration = 0.0
        let linearPhysics = ScrollPhysics(config: linearConfig)
        let linearSlow = linearPhysics.processRawScroll(dx: 0, dy: 1, at: 1.000)
        XCTAssertEqual(linearSlow[0].exactY, 3.2, accuracy: 1e-6)
    }

    func testSlowSparseTicksDoNotOverestimateVelocityOrTriggerFalseInertia() {
        var config = TrackpadConfig()
        config.scrollSpeed = 3.2
        config.scrollAcceleration = 0.35
        config.minInertiaVelocity = 55.0

        let physics = ScrollPhysics(config: config)
        _ = physics.handleTouchDown(at: 1.000)
        _ = physics.processRawScroll(dx: 0, dy: 1, at: 1.010)
        _ = physics.processRawScroll(dx: 0, dy: 1, at: 1.100)
        _ = physics.processRawScroll(dx: 0, dy: 1, at: 1.190)

        XCTAssertLessThan(physics.currentSpeed, config.minInertiaVelocity)
        let liftEvents = physics.handleTouchUp(at: 1.200)
        XCTAssertEqual(liftEvents.last?.scrollPhase, .ended)
        XCTAssertEqual(physics.state, .idle)
    }

    func testRapidLiftBeforeFirstVSyncStillEmitsBeganBeforeEnded() {
        var config = TrackpadConfig()
        config.scrollSpeed = 3.2
        config.scrollAcceleration = 0.0
        config.scrollSmoothing = 0.55

        let physics = ScrollPhysics(config: config)
        _ = physics.handleTouchDown(at: 1.000)
        let rawEvents = physics.processRawScroll(dx: 0, dy: 1, at: 1.005)
        XCTAssertTrue(rawEvents.isEmpty)

        let liftEvents = physics.handleTouchUp(at: 1.010)
        XCTAssertEqual(liftEvents.count, 2)
        XCTAssertEqual(liftEvents[0].scrollPhase, .began)
        XCTAssertEqual(liftEvents[0].exactY, 3.2, accuracy: 1e-6)
        XCTAssertEqual(liftEvents[1].scrollPhase, .ended)
    }

    func testLineDeltaAccumulatorScalesByOneTenth() {
        var config = TrackpadConfig()
        config.scrollSpeed = 1.0
        config.scrollAcceleration = 0.0
        config.scrollSmoothing = 0.0
        config.axisLockEnabled = false

        let physics = ScrollPhysics(config: config)
        for i in 1...10 {
            let events = physics.processRawScroll(dx: 0, dy: 1, at: 1.0 + Double(i) * 0.02)
            XCTAssertEqual(events.count, 1)
            if i < 10 {
                XCTAssertEqual(events[0].lineY, 0)
            } else {
                XCTAssertEqual(events[0].lineY, 1)
            }
        }
    }

    func testTrackpadConfigDecodesLegacyJSONWithoutScrollSmoothing() throws {
        let legacyJSON = """
        {
          "deviceNameMatch": "Toucan",
          "enabled": true,
          "scrollEnabled": true,
          "scrollSpeed": 2.8
        }
        """
        let data = try XCTUnwrap(legacyJSON.data(using: .utf8))
        let decoded = try JSONDecoder().decode(TrackpadConfig.self, from: data)
        XCTAssertEqual(decoded.scrollSpeed, 2.8, accuracy: 1e-6)
        XCTAssertEqual(decoded.scrollSmoothing, 0.65, accuracy: 1e-6)
        XCTAssertEqual(decoded.fallbackLiftTimeoutMs, 85.0, accuracy: 1e-6)
    }

    func testActiveSpringProducesSmoothBellCurveUnderBurstyBLEInput() {
        var config = TrackpadConfig()
        config.scrollSpeed = 1.0
        config.scrollAcceleration = 0.0
        config.scrollSmoothing = 0.65
        config.axisLockEnabled = false

        let physics = ScrollPhysics(config: config)
        let bursts: [(Double, Double)] = [
            (0.000, 15),
            (0.033, 55),
            (0.066, 95),
            (0.100, 110),
            (0.133, 85),
            (0.166, 40),
            (0.200, 15)
        ]

        var burstIdx = 0
        var activeDeltas: [Double] = []
        let dt = 1.0 / 60.0
        for frame in 0..<45 {
            let t = 1.0 + Double(frame) * dt
            while burstIdx < bursts.count && bursts[burstIdx].0 <= Double(frame) * dt + 1e-9 {
                _ = physics.processRawScroll(dx: 0, dy: bursts[burstIdx].1, at: t)
                burstIdx += 1
            }
            let step = physics.stepActive(dt: dt)
            if let ev = step.first {
                activeDeltas.append(ev.exactY)
            } else if frame <= 15 {
                activeDeltas.append(0)
            }
        }

        // First frame ramps in softly instead of snapping to the full packet delta
        XCTAssertGreaterThan(activeDeltas[0], 0.0)
        XCTAssertLessThan(activeDeltas[0], 5.0)

        // Zero freeze frames during the entire burst window (first 16 frames = 266 ms)
        XCTAssertTrue(activeDeltas.prefix(16).allSatisfy { $0 > 0.5 })

        // Total distance conserved once settled
        let total = activeDeltas.reduce(0.0, +)
        XCTAssertEqual(total, 415.0, accuracy: 0.1)
    }

    func testActiveSpringRefreshRateIndependence60HzVs120Hz() {
        var config = TrackpadConfig()
        config.scrollSpeed = 1.0
        config.scrollAcceleration = 0.0
        config.scrollSmoothing = 0.65
        config.axisLockEnabled = false

        let physics60 = ScrollPhysics(config: config)
        let physics120 = ScrollPhysics(config: config)

        // Input small enough that activeSpeed stays < 120 px/s (constant omega band)
        _ = physics60.processRawScroll(dx: 0, dy: 2.0, at: 1.000)
        _ = physics120.processRawScroll(dx: 0, dy: 2.0, at: 1.000)

        var sum60 = 0.0
        for _ in 0..<6 {
            sum60 += physics60.stepActive(dt: 1.0 / 60.0).reduce(0.0) { $0 + $1.exactY }
        }

        var sum120 = 0.0
        for _ in 0..<12 {
            sum120 += physics120.stepActive(dt: 1.0 / 120.0).reduce(0.0) { $0 + $1.exactY }
        }

        XCTAssertEqual(sum60, sum120, accuracy: 1e-4)
    }

    func testLiftAfterActiveFramesDoesNotDumpAftershockSpike() {
        var config = TrackpadConfig()
        config.scrollSpeed = 1.8
        config.scrollAcceleration = 0.0
        config.scrollSmoothing = 0.65
        config.minInertiaVelocity = 200.0
        config.axisLockEnabled = false

        let physics = ScrollPhysics(config: config)
        _ = physics.handleTouchDown(at: 1.000)
        _ = physics.processRawScroll(dx: 0, dy: 2, at: 1.005)
        _ = physics.stepActive(dt: 1.0 / 60.0)
        _ = physics.stepActive(dt: 1.0 / 60.0)
        _ = physics.processRawScroll(dx: 0, dy: 2, at: 1.060)

        let liftEvents = physics.handleTouchUp(at: 1.070)
        XCTAssertEqual(liftEvents.count, 1)
        XCTAssertEqual(liftEvents[0].scrollPhase, .ended)
        XCTAssertEqual(liftEvents[0].exactY, 0.0, accuracy: 1e-6)
        XCTAssertEqual(liftEvents[0].pixelY, 0)
    }
}

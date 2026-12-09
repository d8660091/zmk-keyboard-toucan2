import Foundation

public enum ScrollPhaseValue: Int64, Equatable, Sendable {
    case none = 0
    case began = 1
    case changed = 2
    case ended = 4
    case cancelled = 8
    case mayBegin = 128
}

public enum MomentumPhaseValue: Int64, Equatable, Sendable {
    case none = 0
    case begin = 1
    case `continue` = 2
    case end = 3
}

public enum ScrollState: String, Equatable, Sendable {
    case idle = "Idle"
    case active = "Tracking"
    case coasting = "Coasting"
}

public struct ScrollOutputEvent: Equatable, Sendable {
    public let pixelX: Int
    public let pixelY: Int
    public let exactX: Double
    public let exactY: Double
    public let lineX: Int
    public let lineY: Int
    public let scrollPhase: ScrollPhaseValue
    public let momentumPhase: MomentumPhaseValue

    public init(
        pixelX: Int,
        pixelY: Int,
        exactX: Double,
        exactY: Double,
        lineX: Int = 0,
        lineY: Int = 0,
        scrollPhase: ScrollPhaseValue,
        momentumPhase: MomentumPhaseValue
    ) {
        self.pixelX = pixelX
        self.pixelY = pixelY
        self.exactX = exactX
        self.exactY = exactY
        self.lineX = lineX
        self.lineY = lineY
        self.scrollPhase = scrollPhase
        self.momentumPhase = momentumPhase
    }
}

public final class ScrollPhysics {
    private enum LockedAxis {
        case none
        case vertical
        case horizontal
        case unlocked
    }

    private struct VelocitySample {
        let time: Double
        let dx: Double
        let dy: Double
    }

    public var config: TrackpadConfig
    public private(set) var state: ScrollState = .idle
    public private(set) var isTouching: Bool = false
    public private(set) var hasSeenTouchSignal: Bool = false
    public private(set) var velocityX: Double = 0
    public private(set) var velocityY: Double = 0

    private var samples: [VelocitySample] = []
    private var remX: Double = 0
    private var remY: Double = 0
    private var lineRemX: Double = 0
    private var lineRemY: Double = 0
    private var pendingX: Double = 0
    private var pendingY: Double = 0
    private var activeVelX: Double = 0
    private var activeVelY: Double = 0
    private var needsScrollBegin: Bool = false
    private var lastRawScrollTime: Double = 0
    private var lastRawInterval: Double = 0.080
    private var smoothedRawRate: Double = 0
    private var needsMomentumBegin: Bool = false

    // Soft axis-lock tracking per active gesture
    private var lockedAxis: LockedAxis = .none
    private var gestureAccumX: Double = 0
    private var gestureAccumY: Double = 0

    private let velocityWindowSeconds: Double = 0.080
    private let safetyWatchdogSeconds: Double = 0.300

    public var currentSpeed: Double {
        hypot(velocityX, velocityY)
    }

    public var hasPendingActiveScroll: Bool {
        hypot(pendingX, pendingY) > 1e-6 || hypot(activeVelX, activeVelY) > 1e-6
    }

    public init(config: TrackpadConfig = TrackpadConfig()) {
        self.config = config
    }

    public func handleTouchDown(at time: Double) -> [ScrollOutputEvent] {
        isTouching = true
        hasSeenTouchSignal = true

        // 0 ms instant stop-on-touch when coasting.
        // Do NOT emit .mayBegin on bare touch because single-finger cursor movement also triggers F24.
        if state == .coasting {
            return endMomentum()
        }
        return []
    }

    public func handleTouchUp(at time: Double) -> [ScrollOutputEvent] {
        isTouching = false
        hasSeenTouchSignal = true
        return finishActiveScroll(at: time)
    }

    public func processRawScroll(dx rawDx: Double, dy rawDy: Double, at time: Double) -> [ScrollOutputEvent] {
        guard config.scrollEnabled else { return [] }

        var events: [ScrollOutputEvent] = []
        if state == .coasting {
            events.append(contentsOf: endMomentum())
        }

        let isNewGesture = (state != .active)
        if isNewGesture {
            resetGestureTracking()
        }

        let dirX = config.invertScrollX ? -rawDx : rawDx
        let dirY = config.invertScrollY ? -rawDy : rawDy

        let rawDt = isNewGesture ? 0.055 : max(time - lastRawScrollTime, 0.004)
        lastRawScrollTime = time
        lastRawInterval = min(rawDt, 0.500)

        let instRawRate = hypot(dirX, dirY) / min(rawDt, 0.250)
        if isNewGesture {
            smoothedRawRate = instRawRate
        } else {
            smoothedRawRate = smoothedRawRate * 0.65 + instRawRate * 0.35
        }

        let accelGain: Double
        if config.scrollAcceleration <= 0 {
            accelGain = 1.0
        } else {
            let baseSpeed = smoothedRawRate * config.scrollSpeed
            let lowSpeedKnee = 220.0
            let t = min(max(baseSpeed / lowSpeedKnee, 0.0), 1.0)
            let smoothT = t * t * (3.0 - 2.0 * t)
            let minGain = max(0.45, 1.0 - min(config.scrollAcceleration, 0.45) * 1.35)
            let lowGain = minGain + (1.0 - minGain) * smoothT
            let highBoost = config.scrollAcceleration * min(max(baseSpeed - lowSpeedKnee, 0.0) / 900.0, 1.4)
            accelGain = lowGain + highBoost
        }

        var scaledDx = dirX * config.scrollSpeed * accelGain
        var scaledDy = dirY * config.scrollSpeed * accelGain

        (scaledDx, scaledDy) = applySoftAxisLock(dx: scaledDx, dy: scaledDy)

        samples.append(VelocitySample(time: time, dx: scaledDx, dy: scaledDy))
        pruneSamples(before: time - velocityWindowSeconds)

        let (vx, vy) = computeWindowVelocity(at: time)
        velocityX = vx
        velocityY = vy

        state = .active

        if config.scrollSmoothing <= 0.001 {
            needsScrollBegin = false
            let phase: ScrollPhaseValue = isNewGesture ? .began : .changed
            events.append(
                makeScrollEvent(
                    exactX: scaledDx,
                    exactY: scaledDy,
                    scrollPhase: phase,
                    momentumPhase: .none
                )
            )
            return events
        }

        if (scaledDx > 0 && (pendingX < 0 || activeVelX < 0)) ||
           (scaledDx < 0 && (pendingX > 0 || activeVelX > 0)) {
            pendingX = 0
            activeVelX = 0
            remX = 0
            lineRemX = 0
        }
        if (scaledDy > 0 && (pendingY < 0 || activeVelY < 0)) ||
           (scaledDy < 0 && (pendingY > 0 || activeVelY > 0)) {
            pendingY = 0
            activeVelY = 0
            remY = 0
            lineRemY = 0
        }

        pendingX += scaledDx
        pendingY += scaledDy
        if isNewGesture {
            needsScrollBegin = true
        }
        return events
    }

    public func stepActive(dt rawDt: Double) -> [ScrollOutputEvent] {
        guard state == .active, hasPendingActiveScroll else { return [] }

        let dt = min(max(rawDt, 0.001), 0.050)
        let s = min(max(config.scrollSmoothing, 0.0), 1.0)
        let tauSlow = 0.012 + 0.032 * s
        let tauFast = 0.008 + 0.022 * s
        let wSlow = 1.0 / tauSlow
        let wFast = 1.0 / tauFast
        let activeSpeed = hypot(activeVelX, activeVelY)
        let speedT = min(max((activeSpeed - 120.0) / 700.0, 0.0), 1.0)
        let smoothSpeedT = speedT * speedT * (3.0 - 2.0 * speedT)
        let omega = wSlow + (wFast - wSlow) * smoothSpeedT

        let exactX = stepSpringAxis(pending: &pendingX, velocity: &activeVelX, omega: omega, dt: dt)
        let exactY = stepSpringAxis(pending: &pendingY, velocity: &activeVelY, omega: omega, dt: dt)

        if abs(exactX) <= 1e-9 && abs(exactY) <= 1e-9 {
            return []
        }

        let phase: ScrollPhaseValue = needsScrollBegin ? .began : .changed
        needsScrollBegin = false

        return [
            makeScrollEvent(
                exactX: exactX,
                exactY: exactY,
                scrollPhase: phase,
                momentumPhase: .none
            )
        ]
    }

    public func stepMomentum(dt rawDt: Double) -> [ScrollOutputEvent] {
        guard state == .coasting else { return [] }

        let dt = min(max(rawDt, 0.001), 0.050)
        let friction = min(max(config.inertiaFriction, 0.50), 0.995)
        let decay = pow(friction, dt * 60.0)

        velocityX *= decay
        velocityY *= decay

        let exactX = velocityX * dt
        let exactY = velocityY * dt

        let phase: MomentumPhaseValue = needsMomentumBegin ? .begin : .continue
        needsMomentumBegin = false

        var events: [ScrollOutputEvent] = [
            makeScrollEvent(
                exactX: exactX,
                exactY: exactY,
                scrollPhase: .none,
                momentumPhase: phase
            )
        ]

        if hypot(velocityX, velocityY) < config.stopVelocity {
            events.append(contentsOf: endMomentum())
        }

        return events
    }

    public func handleFallbackTimeout(at time: Double) -> [ScrollOutputEvent] {
        guard state == .active else { return [] }
        let elapsed = time - lastRawScrollTime

        if !hasSeenTouchSignal {
            let threshold = max(0.020, config.fallbackLiftTimeoutMs / 1000.0)
            if elapsed >= threshold {
                // Evaluate velocity at the last received scroll packet since the timeout itself is post-lift wait
                return finishActiveScroll(at: lastRawScrollTime)
            }
        } else if elapsed >= safetyWatchdogSeconds {
            // Safety watchdog if a BLE F24 release packet was dropped
            isTouching = false
            return finishActiveScroll(at: time)
        }
        return []
    }

    public func cancelMomentum() -> [ScrollOutputEvent] {
        guard state == .coasting else { return [] }
        return endMomentum()
    }

    public func reset() {
        state = .idle
        isTouching = false
        velocityX = 0
        velocityY = 0
        samples.removeAll()
        remX = 0
        remY = 0
        lineRemX = 0
        lineRemY = 0
        pendingX = 0
        pendingY = 0
        activeVelX = 0
        activeVelY = 0
        needsScrollBegin = false
        lastRawInterval = 0.080
        smoothedRawRate = 0
        needsMomentumBegin = false
        resetGestureTracking()
    }

    // MARK: - Private helpers

    private func makeScrollEvent(
        exactX: Double,
        exactY: Double,
        scrollPhase: ScrollPhaseValue,
        momentumPhase: MomentumPhaseValue
    ) -> ScrollOutputEvent {
        remX += exactX
        remY += exactY
        let pixelX = Int(remX.rounded(.towardZero))
        let pixelY = Int(remY.rounded(.towardZero))
        remX -= Double(pixelX)
        remY -= Double(pixelY)

        lineRemX += exactX * 0.1
        lineRemY += exactY * 0.1
        let lineX = Int((lineRemX + (lineRemX >= 0 ? 1e-9 : -1e-9)).rounded(.towardZero))
        let lineY = Int((lineRemY + (lineRemY >= 0 ? 1e-9 : -1e-9)).rounded(.towardZero))
        lineRemX -= Double(lineX)
        lineRemY -= Double(lineY)

        return ScrollOutputEvent(
            pixelX: pixelX,
            pixelY: pixelY,
            exactX: exactX,
            exactY: exactY,
            lineX: lineX,
            lineY: lineY,
            scrollPhase: scrollPhase,
            momentumPhase: momentumPhase
        )
    }

    private func stepSpringAxis(
        pending: inout Double,
        velocity: inout Double,
        omega: Double,
        dt: Double
    ) -> Double {
        if abs(pending) <= 1e-6 && abs(velocity) <= 1e-6 {
            pending = 0
            velocity = 0
            return 0
        }

        if pending * velocity > 0 && abs(velocity) > omega * abs(pending) {
            velocity = pending > 0 ? omega * abs(pending) : -omega * abs(pending)
        } else if pending * velocity < 0 {
            velocity = 0
        }
        if abs(pending) <= 1e-6 {
            pending = 0
            velocity = 0
            return 0
        }

        let e0 = pending
        let v0 = velocity
        let expTerm = exp(-omega * dt)
        let e1 = expTerm * (e0 - (v0 - omega * e0) * dt)
        let v1 = expTerm * (v0 + omega * (omega * e0 - v0) * dt)

        var delta: Double
        if e0 != 0 && e1 * e0 < 0 {
            delta = e0
            pending = 0
            velocity = 0
        } else {
            delta = e0 - e1
            pending = e1
            velocity = v1
        }

        if abs(pending) < 0.05 && abs(velocity) < 5.0 {
            delta += pending
            pending = 0
            velocity = 0
        }
        return delta
    }

    private func finishActiveScroll(at time: Double) -> [ScrollOutputEvent] {
        guard state == .active else { return [] }

        pruneSamples(before: time - velocityWindowSeconds)
        let (winVx, winVy) = computeWindowVelocity(at: time)

        let launchVx: Double
        let launchVy: Double
        if config.scrollSmoothing > 0.001 && !needsScrollBegin && (winVx != 0 || winVy != 0) && hypot(activeVelX, activeVelY) > 1.0 {
            launchVx = (activeVelX * winVx > 0) ? (0.5 * activeVelX + 0.5 * winVx) : winVx
            launchVy = (activeVelY * winVy > 0) ? (0.5 * activeVelY + 0.5 * winVy) : winVy
        } else {
            launchVx = winVx
            launchVy = winVy
        }

        let boostedVx = launchVx * config.inertiaBoost
        let boostedVy = launchVy * config.inertiaBoost

        let speed = hypot(boostedVx, boostedVy)
        let willCoast = config.inertiaEnabled && speed >= config.minInertiaVelocity

        var events: [ScrollOutputEvent] = []
        if needsScrollBegin {
            events.append(
                makeScrollEvent(
                    exactX: pendingX,
                    exactY: pendingY,
                    scrollPhase: .began,
                    momentumPhase: .none
                )
            )
            pendingX = 0
            pendingY = 0
            activeVelX = 0
            activeVelY = 0
            needsScrollBegin = false
        }

        events.append(
            ScrollOutputEvent(
                pixelX: 0,
                pixelY: 0,
                exactX: 0,
                exactY: 0,
                lineX: 0,
                lineY: 0,
                scrollPhase: .ended,
                momentumPhase: .none
            )
        )

        samples.removeAll()
        remX = 0
        remY = 0
        lineRemX = 0
        lineRemY = 0
        pendingX = 0
        pendingY = 0
        activeVelX = 0
        activeVelY = 0
        needsScrollBegin = false
        resetGestureTracking()

        if willCoast {
            state = .coasting
            velocityX = boostedVx
            velocityY = boostedVy
            needsMomentumBegin = true
        } else {
            state = .idle
            velocityX = 0
            velocityY = 0
            needsMomentumBegin = false
        }

        return events
    }

    private func endMomentum() -> [ScrollOutputEvent] {
        state = .idle
        velocityX = 0
        velocityY = 0
        remX = 0
        remY = 0
        lineRemX = 0
        lineRemY = 0
        pendingX = 0
        pendingY = 0
        activeVelX = 0
        activeVelY = 0
        needsScrollBegin = false
        needsMomentumBegin = false
        return [
            ScrollOutputEvent(
                pixelX: 0,
                pixelY: 0,
                exactX: 0,
                exactY: 0,
                lineX: 0,
                lineY: 0,
                scrollPhase: .none,
                momentumPhase: .end
            )
        ]
    }

    private func pruneSamples(before cutoff: Double) {
        samples.removeAll { $0.time < cutoff }
    }

    private func computeWindowVelocity(at time: Double) -> (Double, Double) {
        guard let first = samples.first, let last = samples.last else {
            return (0, 0)
        }
        // If finger paused > 45 ms since last scroll sample before lifting, suppress false flicks
        if time - last.time > 0.045 {
            return (0, 0)
        }
        let sumX = samples.reduce(0.0) { $0 + $1.dx }
        let sumY = samples.reduce(0.0) { $0 + $1.dy }
        let span: Double
        if samples.count == 1 {
            span = max(velocityWindowSeconds, lastRawInterval, time - first.time)
        } else {
            span = max(0.016, min(velocityWindowSeconds, time - first.time))
        }
        return (sumX / span, sumY / span)
    }

    private func resetGestureTracking() {
        samples.removeAll()
        remX = 0
        remY = 0
        lineRemX = 0
        lineRemY = 0
        pendingX = 0
        pendingY = 0
        activeVelX = 0
        activeVelY = 0
        needsScrollBegin = false
        lastRawInterval = 0.080
        smoothedRawRate = 0
        lockedAxis = .none
        gestureAccumX = 0
        gestureAccumY = 0
    }

    private func applySoftAxisLock(dx: Double, dy: Double) -> (Double, Double) {
        guard config.axisLockEnabled else { return (dx, dy) }

        gestureAccumX += abs(dx)
        gestureAccumY += abs(dy)

        switch lockedAxis {
        case .none:
            let total = gestureAccumX + gestureAccumY
            if total >= 6.0 {
                if gestureAccumY > gestureAccumX * 2.2 {
                    lockedAxis = .vertical
                    return (0, dy)
                } else if gestureAccumX > gestureAccumY * 2.2 {
                    lockedAxis = .horizontal
                    return (dx, 0)
                } else {
                    lockedAxis = .unlocked
                }
            }
            return (dx, dy)
        case .vertical:
            // Break out if user intentionally scrolls diagonally/horizontally
            if gestureAccumX > 24.0 && gestureAccumX > gestureAccumY * 0.65 {
                lockedAxis = .unlocked
                return (dx, dy)
            }
            let suppressX = (dy == 0) ? (abs(dx) <= 4.0) : (abs(dx) < abs(dy) * 0.35)
            return (suppressX ? 0 : dx, dy)
        case .horizontal:
            if gestureAccumY > 24.0 && gestureAccumY > gestureAccumX * 0.65 {
                lockedAxis = .unlocked
                return (dx, dy)
            }
            let suppressY = (dx == 0) ? (abs(dy) <= 4.0) : (abs(dy) < abs(dx) * 0.35)
            return (dx, suppressY ? 0 : dy)
        case .unlocked:
            return (dx, dy)
        }
    }
}

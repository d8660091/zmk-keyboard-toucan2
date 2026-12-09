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
    public let scrollPhase: ScrollPhaseValue
    public let momentumPhase: MomentumPhaseValue

    public init(
        pixelX: Int,
        pixelY: Int,
        exactX: Double,
        exactY: Double,
        scrollPhase: ScrollPhaseValue,
        momentumPhase: MomentumPhaseValue
    ) {
        self.pixelX = pixelX
        self.pixelY = pixelY
        self.exactX = exactX
        self.exactY = exactY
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
    private var lastRawScrollTime: Double = 0
    private var needsMomentumBegin: Bool = false

    // Soft axis-lock tracking per active gesture
    private var lockedAxis: LockedAxis = .none
    private var gestureAccumX: Double = 0
    private var gestureAccumY: Double = 0

    private let velocityWindowSeconds: Double = 0.060
    private let safetyWatchdogSeconds: Double = 0.300

    public var currentSpeed: Double {
        hypot(velocityX, velocityY)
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

        let dt = isNewGesture ? 0.016 : min(max(time - lastRawScrollTime, 0.004), 0.060)
        lastRawScrollTime = time

        let baseDx = dirX * config.scrollSpeed
        let baseDy = dirY * config.scrollSpeed
        let instSpeed = hypot(baseDx, baseDy) / dt
        let accelGain = 1.0 + config.scrollAcceleration * min(instSpeed / 900.0, 1.8)

        var scaledDx = baseDx * accelGain
        var scaledDy = baseDy * accelGain

        (scaledDx, scaledDy) = applySoftAxisLock(dx: scaledDx, dy: scaledDy)

        samples.append(VelocitySample(time: time, dx: scaledDx, dy: scaledDy))
        pruneSamples(before: time - velocityWindowSeconds)

        let (vx, vy) = computeWindowVelocity(at: time)
        velocityX = vx
        velocityY = vy

        remX += scaledDx
        remY += scaledDy
        let pixelX = Int(remX.rounded(.towardZero))
        let pixelY = Int(remY.rounded(.towardZero))
        remX -= Double(pixelX)
        remY -= Double(pixelY)

        state = .active
        let phase: ScrollPhaseValue = isNewGesture ? .began : .changed
        events.append(
            ScrollOutputEvent(
                pixelX: pixelX,
                pixelY: pixelY,
                exactX: scaledDx,
                exactY: scaledDy,
                scrollPhase: phase,
                momentumPhase: .none
            )
        )
        return events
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

        remX += exactX
        remY += exactY
        let pixelX = Int(remX.rounded(.towardZero))
        let pixelY = Int(remY.rounded(.towardZero))
        remX -= Double(pixelX)
        remY -= Double(pixelY)

        let phase: MomentumPhaseValue = needsMomentumBegin ? .begin : .continue
        needsMomentumBegin = false

        var events: [ScrollOutputEvent] = [
            ScrollOutputEvent(
                pixelX: pixelX,
                pixelY: pixelY,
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
        needsMomentumBegin = false
        resetGestureTracking()
    }

    // MARK: - Private helpers

    private func finishActiveScroll(at time: Double) -> [ScrollOutputEvent] {
        guard state == .active else { return [] }

        pruneSamples(before: time - velocityWindowSeconds)
        let (vx, vy) = computeWindowVelocity(at: time)
        let boostedVx = vx * config.inertiaBoost
        let boostedVy = vy * config.inertiaBoost

        let events: [ScrollOutputEvent] = [
            ScrollOutputEvent(
                pixelX: 0,
                pixelY: 0,
                exactX: 0,
                exactY: 0,
                scrollPhase: .ended,
                momentumPhase: .none
            )
        ]

        samples.removeAll()
        remX = 0
        remY = 0
        resetGestureTracking()

        let speed = hypot(boostedVx, boostedVy)
        if config.inertiaEnabled && speed >= config.minInertiaVelocity {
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
        needsMomentumBegin = false
        return [
            ScrollOutputEvent(
                pixelX: 0,
                pixelY: 0,
                exactX: 0,
                exactY: 0,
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
        let span = max(0.016, min(velocityWindowSeconds, time - first.time))
        return (sumX / span, sumY / span)
    }

    private func resetGestureTracking() {
        samples.removeAll()
        remX = 0
        remY = 0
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

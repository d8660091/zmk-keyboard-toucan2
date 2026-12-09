import CoreGraphics
import Foundation
import os
import QuartzCore

public final class EventTapInterceptor {
    public static let syntheticEventTag: Int64 = 0x544F_5543_414E // "TOUCAN"

    public struct SharedState: Sendable {
        public var enabled: Bool = true
        public var scrollEnabled: Bool = true
        public var cancelInertiaOnModifier: Bool = true
        public var isTouching: Bool = false
        public var isScrollActive: Bool = false
        public var lastToucanScrollTime: Double = 0
        public var lastToucanMoveTime: Double = 0
        public var lastToucanRawSpeed: Double = 0
        public var lastTouchUpTime: Double?
        public var flickBoostAmount: Double = 0.0
        public var liftAntiJitterEnabled: Bool = true
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: SharedState())
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    public var onCancelMomentum: (@Sendable () -> Void)?

    public init() {}

    deinit {
        stop()
    }

    public func updateConfig(_ config: TrackpadConfig) {
        stateLock.withLock { state in
            state.enabled = config.enabled
            state.scrollEnabled = config.scrollEnabled
            state.cancelInertiaOnModifier = config.cancelInertiaOnModifier
            state.flickBoostAmount = config.smallPadFlickBoost
            state.liftAntiJitterEnabled = config.liftAntiJitterEnabled
        }
    }

    public func recordTouchDown(at time: Double) {
        stateLock.withLock { state in
            state.isTouching = true
            state.lastTouchUpTime = nil
        }
    }

    public func recordTouchUp(at time: Double) {
        stateLock.withLock { state in
            state.isTouching = false
            state.lastTouchUpTime = time
        }
    }

    public func recordToucanScroll(at time: Double) {
        stateLock.withLock { state in
            state.lastToucanScrollTime = time
        }
    }

    public func setScrollActive(_ active: Bool) {
        stateLock.withLock { state in
            state.isScrollActive = active
        }
    }

    public func recordToucanMove(at time: Double, rawSpeed: Double) {
        stateLock.withLock { state in
            state.lastToucanMoveTime = time
            state.lastToucanRawSpeed = rawSpeed
        }
    }

    @discardableResult
    public func start() -> Bool {
        if eventTap != nil { return true }

        let mask: CGEventMask =
            (1 << CGEventType.scrollWheel.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.otherMouseDown.rawValue) |
            (1 << CGEventType.mouseMoved.rawValue)

        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                guard let refcon else {
                    return Unmanaged.passUnretained(event)
                }
                let interceptor = Unmanaged<EventTapInterceptor>.fromOpaque(refcon).takeUnretainedValue()
                return interceptor.handleTapEvent(type: type, event: event)
            },
            userInfo: context
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.eventTap = tap
        self.runLoopSource = source
        return true
    }

    public func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
    }

    // MARK: - Event handling

    private func handleTapEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        // Never re-intercept our own synthetic events
        if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticEventTag {
            return Unmanaged.passUnretained(event)
        }

        let snapshot = stateLock.withLock { $0 }
        guard snapshot.enabled else {
            return Unmanaged.passUnretained(event)
        }

        let now = CACurrentMediaTime()

        switch type {
        case .scrollWheel:
            let isContinuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
            if isContinuous {
                // Built-in MacBook trackpad or another continuous trackpad: stop Toucan inertia and pass through
                triggerCancelMomentum()
                return Unmanaged.passUnretained(event)
            }

            if snapshot.scrollEnabled && (snapshot.isTouching || snapshot.isScrollActive || (now - snapshot.lastToucanScrollTime) < 0.350) {
                // Swallow discrete Toucan HID scroll wheel ticks; ScrollInertiaEngine emits phased continuous CGEvents
                return nil
            }
            return Unmanaged.passUnretained(event)

        case .flagsChanged:
            if snapshot.cancelInertiaOnModifier {
                let flags = event.flags
                if flags.contains(.maskCommand) || flags.contains(.maskControl) {
                    triggerCancelMomentum()
                }
            }
            return Unmanaged.passUnretained(event)

        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            triggerCancelMomentum()
            return Unmanaged.passUnretained(event)

        case .mouseMoved:
            let isRecentToucanMove = snapshot.isTouching || (now - snapshot.lastToucanMoveTime) < 0.050
            guard isRecentToucanMove else {
                return Unmanaged.passUnretained(event)
            }

            let dx = Double(event.getIntegerValueField(.mouseEventDeltaX))
            let dy = Double(event.getIntegerValueField(.mouseEventDeltaY))

            if snapshot.liftAntiJitterEnabled,
               let upTime = snapshot.lastTouchUpTime,
               CursorCurveMath.shouldSuppressLiftJitter(dx: dx, dy: dy, timeSinceTouchUp: now - upTime) {
                return nil
            }

            if snapshot.flickBoostAmount > 0 {
                let boosted = CursorCurveMath.applyFlickBoost(
                    dx: dx,
                    dy: dy,
                    speed: snapshot.lastToucanRawSpeed,
                    boostAmount: snapshot.flickBoostAmount
                )
                let extraX = boosted.dx - dx
                let extraY = boosted.dy - dy
                if abs(extraX) >= 0.5 || abs(extraY) >= 0.5 {
                    let currentLoc = event.location
                    let newLoc = CGPoint(x: currentLoc.x + extraX, y: currentLoc.y + extraY)
                    CGWarpMouseCursorPosition(newLoc)
                    event.location = newLoc
                }
            }
            return Unmanaged.passUnretained(event)

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func triggerCancelMomentum() {
        guard let handler = onCancelMomentum else { return }
        DispatchQueue.main.async {
            handler()
        }
    }
}

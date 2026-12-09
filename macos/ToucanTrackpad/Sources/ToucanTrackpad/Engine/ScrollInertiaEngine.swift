import AppKit
import CoreGraphics
import Foundation
import QuartzCore

@MainActor
public final class ScrollInertiaEngine: NSObject {
    public private(set) var physics: ScrollPhysics
    public var onStateChanged: ((ScrollState, Double, Bool) -> Void)?

    private var displayLink: CADisplayLink?
    private var lastDisplayTimestamp: CFTimeInterval = 0
    private var watchdogTimer: Timer?

    public init(config: TrackpadConfig = TrackpadConfig()) {
        self.physics = ScrollPhysics(config: config)
        super.init()
    }

    public func updateConfig(_ config: TrackpadConfig) {
        physics.config = config
        if !config.enabled || !config.scrollEnabled {
            stopEverything()
        }
    }

    public func handleTouchDown(at time: Double) {
        let events = physics.handleTouchDown(at: time)
        post(events)
        syncRunners()
        notifyObserver()
    }

    public func handleTouchUp(at time: Double) {
        let events = physics.handleTouchUp(at: time)
        post(events)
        syncRunners()
        notifyObserver()
    }

    public func processRawScroll(dx: Double, dy: Double, at time: Double) {
        guard physics.config.enabled, physics.config.scrollEnabled else { return }
        let events = physics.processRawScroll(dx: dx, dy: dy, at: time)
        post(events)
        syncRunners()
        notifyObserver()
    }

    public func cancelMomentum() {
        let events = physics.cancelMomentum()
        post(events)
        syncRunners()
        notifyObserver()
    }

    public func stopEverything() {
        let events = physics.cancelMomentum()
        post(events)
        physics.reset()
        stopDisplayLink()
        stopWatchdog()
        notifyObserver()
    }

    // MARK: - DisplayLink & Watchdog

    private func syncRunners() {
        if physics.state != .idle {
            startDisplayLink()
        } else {
            stopDisplayLink()
        }

        if physics.state == .active {
            startWatchdog()
        } else {
            stopWatchdog()
        }
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let screen = screenUnderCursor() ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }

        let link = screen.displayLink(target: self, selector: #selector(handleDisplayLink(_:)))
        lastDisplayTimestamp = 0
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        lastDisplayTimestamp = 0
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt: Double
        if lastDisplayTimestamp > 0 {
            dt = now - lastDisplayTimestamp
        } else {
            dt = max(1.0 / 120.0, link.targetTimestamp - link.timestamp)
        }
        lastDisplayTimestamp = now

        let prevState = physics.state
        let events: [ScrollOutputEvent]
        switch prevState {
        case .active:
            events = physics.stepActive(dt: dt)
        case .coasting:
            events = physics.stepMomentum(dt: dt)
        case .idle:
            events = []
        }

        if !events.isEmpty {
            post(events)
        }
        syncRunners()
        if !events.isEmpty || physics.state != prevState {
            notifyObserver()
        }
    }

    private func startWatchdog() {
        guard watchdogTimer == nil else { return }
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 0.015, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkWatchdog()
            }
        }
    }

    private func stopWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
    }

    private func checkWatchdog() {
        let events = physics.handleFallbackTimeout(at: CACurrentMediaTime())
        if !events.isEmpty {
            post(events)
            syncRunners()
            notifyObserver()
        }
    }

    private func screenUnderCursor() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) }
    }

    private func notifyObserver() {
        onStateChanged?(physics.state, physics.currentSpeed, physics.hasSeenTouchSignal)
    }

    // MARK: - Synthetic CGEvent emission

    private func post(_ events: [ScrollOutputEvent]) {
        for ev in events {
            guard let cgEvent = CGEvent(
                scrollWheelEvent2Source: nil,
                units: .pixel,
                wheelCount: 2,
                wheel1: 0,
                wheel2: 0,
                wheel3: 0
            ) else { continue }

            cgEvent.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            cgEvent.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: Int64(ev.lineY))
            cgEvent.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: Int64(ev.lineX))
            cgEvent.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(ev.pixelY))
            cgEvent.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(ev.pixelX))
            cgEvent.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: ev.exactY * 0.1)
            cgEvent.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: ev.exactX * 0.1)
            cgEvent.setIntegerValueField(.scrollWheelEventScrollPhase, value: ev.scrollPhase.rawValue)
            cgEvent.setIntegerValueField(.scrollWheelEventMomentumPhase, value: ev.momentumPhase.rawValue)
            cgEvent.setIntegerValueField(.eventSourceUserData, value: EventTapInterceptor.syntheticEventTag)

            cgEvent.post(tap: .cghidEventTap)
        }
    }
}

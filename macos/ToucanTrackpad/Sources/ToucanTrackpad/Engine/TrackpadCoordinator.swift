import AppKit
import Combine
import Foundation

@MainActor
public final class TrackpadCoordinator: ObservableObject {
    @Published public var config: TrackpadConfig {
        didSet {
            ConfigStore.save(config)
            applyConfigChange(oldValue: oldValue)
        }
    }

    @Published public private(set) var connectedDevices: [ToucanDeviceInfo] = []
    @Published public private(set) var f24SignalDetected: Bool = false
    @Published public private(set) var isTouching: Bool = false
    @Published public private(set) var scrollState: ScrollState = .idle
    @Published public private(set) var currentScrollVelocity: Double = 0
    @Published public private(set) var pointerDriverStatus: String = "Not applied"
    @Published public private(set) var eventTapActive: Bool = false
    @Published public private(set) var hasAccessibilityPermission: Bool = false
    @Published public private(set) var hasInputMonitoringPermission: Bool = false

    private let hidMonitor: ToucanHIDMonitor
    private let scrollEngine: ScrollInertiaEngine
    private let cursorEngine: CursorOptimizerEngine
    private let eventTap: EventTapInterceptor
    private var permissionTimer: Timer?

    public init() {
        let loaded = ConfigStore.load()
        self.config = loaded
        self.hidMonitor = ToucanHIDMonitor(deviceNameMatch: loaded.deviceNameMatch)
        self.scrollEngine = ScrollInertiaEngine(config: loaded)
        self.cursorEngine = CursorOptimizerEngine()
        self.eventTap = EventTapInterceptor()

        wireSubsystems()
        refreshPermissions()
        startServices()

        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.shutdown()
            }
        }
    }

    public func applyPreset(_ preset: TrackpadPreset) {
        config.applyPreset(preset)
    }

    public func reapplyPointerDriver() {
        pointerDriverStatus = cursorEngine.applyDriverConfig(config)
    }

    public func refreshPermissions() {
        hasAccessibilityPermission = PermissionsHelper.isAccessibilityGranted(prompt: false)
        hasInputMonitoringPermission = PermissionsHelper.isInputMonitoringGranted()
        if hasAccessibilityPermission && !eventTapActive {
            eventTapActive = eventTap.start()
        }
    }

    public func requestPermissionsAndStart() {
        hasAccessibilityPermission = PermissionsHelper.isAccessibilityGranted(prompt: true)
        if !PermissionsHelper.isInputMonitoringGranted() {
            _ = PermissionsHelper.requestInputMonitoring()
        }
        hasInputMonitoringPermission = PermissionsHelper.isInputMonitoringGranted()
        if hasAccessibilityPermission {
            eventTapActive = eventTap.start()
        }
        hidMonitor.stop()
        hidMonitor.start()
        reapplyPointerDriver()
    }

    public func shutdown() {
        permissionTimer?.invalidate()
        permissionTimer = nil
        scrollEngine.stopEverything()
        eventTap.stop()
        hidMonitor.stop()
        cursorEngine.restoreDefaults()
    }

    // MARK: - Private wiring

    private func wireSubsystems() {
        scrollEngine.onStateChanged = { [weak self] state, velocity, seenF24 in
            guard let self else { return }
            self.scrollState = state
            self.currentScrollVelocity = velocity
            self.f24SignalDetected = seenF24
            self.eventTap.setScrollActive(state == .active)
        }

        hidMonitor.onDevicesChanged = { [weak self] devices in
            guard let self else { return }
            self.connectedDevices = devices
            self.reapplyPointerDriver()
        }

        hidMonitor.onTouchChanged = { [weak self] touching, time in
            guard let self else { return }
            self.isTouching = touching
            self.f24SignalDetected = true
            if touching {
                self.eventTap.recordTouchDown(at: time)
                self.scrollEngine.handleTouchDown(at: time)
            } else {
                self.eventTap.recordTouchUp(at: time)
                self.scrollEngine.handleTouchUp(at: time)
            }
        }

        hidMonitor.onRawScroll = { [weak self] dx, dy, time in
            guard let self else { return }
            self.eventTap.recordToucanScroll(at: time)
            self.scrollEngine.processRawScroll(dx: dx, dy: dy, at: time)
        }

        hidMonitor.onRawPointerMove = { [weak self] dx, dy, time in
            guard let self else { return }
            let speed = self.cursorEngine.recordRawPointerDelta(dx: dx, dy: dy, at: time)
            self.eventTap.recordToucanMove(at: time, rawSpeed: speed)
        }

        eventTap.onCancelMomentum = { [weak self] in
            Task { @MainActor [weak self] in
                self?.scrollEngine.cancelMomentum()
            }
        }
    }

    private func startServices() {
        eventTap.updateConfig(config)
        hidMonitor.start()
        eventTapActive = eventTap.start()
        reapplyPointerDriver()

        // Periodically check TCC permission changes if user toggles them in System Settings
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPermissions()
            }
        }
    }

    private func applyConfigChange(oldValue: TrackpadConfig) {
        if config.deviceNameMatch != oldValue.deviceNameMatch {
            hidMonitor.updateDeviceNameMatch(config.deviceNameMatch)
        }
        scrollEngine.updateConfig(config)
        eventTap.updateConfig(config)

        let driverChanged =
            config.enabled != oldValue.enabled ||
            config.deviceNameMatch != oldValue.deviceNameMatch ||
            config.cursorMode != oldValue.cursorMode ||
            config.pointerResolutionDPI != oldValue.pointerResolutionDPI ||
            config.trackpadAcceleration != oldValue.trackpadAcceleration

        if driverChanged {
            reapplyPointerDriver()
        }
    }
}

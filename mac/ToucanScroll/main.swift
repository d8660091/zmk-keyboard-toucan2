//
// ToucanScroll — macOS Menu-Bar HID Resolution Multiplier & Smooth Scroll App
//
// Features:
//   - Auto-attaches to Toucan over Bluetooth LE and USB (hot-plug & wake resilient)
//   - Negotiates HID Resolution Multiplier (0x01:0x48 -> 16x) and restores on quit
//   - Zero idle overhead: CGEventTap disabled when disconnected/paused; 120 Hz timer
//     runs on-demand only while scrolling or coasting
//   - 120 Hz continuous pixel CGEvents with native macOS scrollPhase & momentumPhase
//   - Instant touch-to-stop & zero-lag momentum launch via firmware F24 (INPUT_BTN_TOUCH)
//   - Native macOS Login Item toggle via SMAppService (macOS 13+)
//

import AppKit
import CoreGraphics
import Dispatch
import Foundation
import IOKit
import IOKit.hid
import ServiceManagement

// MARK: - Constants

private let kHIDUsageGDResolutionMultiplier: UInt32 = 0x48
private let kHIDUsageKeyboardF24: UInt32 = 0x73
private let kSyntheticEventTag: Int64 = 0x544F_5543_4853_4352 // "TOUCHSCR"

private let kScrollPhaseNone: Int64 = 0
private let kScrollPhaseBegan: Int64 = 1
private let kScrollPhaseChanged: Int64 = 2
private let kScrollPhaseEnded: Int64 = 4
private let kScrollPhaseMayBegin: Int64 = 128

private let kMomentumPhaseNone: Int64 = 0
private let kMomentumPhaseBegin: Int64 = 1
private let kMomentumPhaseContinue: Int64 = 2
private let kMomentumPhaseEnd: Int64 = 3

// MARK: - Settings

struct ScrollConfig {
    var deviceFilter: String = "Toucan"
    var pixelsPerDetent: Double = 160.0       // 160 / 16 = 10.0 px per raw HID unit
    var explicitScale: Double? = nil
    var accelSlope: Double = 0.08             // Fast-flick gain slope above accelKnee
    var accelKnee: Double = 3.0               // Strictly linear slow scroll for |raw| <= 3
    var curveExponent: Double = 1.0
    var tickHz: Double = 120.0
    var smoothingTauMs: Double = 18.0
    var gestureEndMs: Double = 50.0
    var liftEndMs: Double = 18.0
    var momentumEnabled: Bool = true
    var momentumDecaySec: Double = 0.25
    var momentumMinVelocity: Double = 600.0
    var momentumBoost: Double = 1.5
    var momentumMaxVelocity: Double = 32000.0
    var tapToStopMomentum: Bool = true
    var touchKeyUsage: UInt32 = kHIDUsageKeyboardF24
    var invertH: Bool = false
    var suppressWindowMs: Double = 55.0

    static func loadFromDefaults() -> ScrollConfig {
        var cfg = ScrollConfig()
        let ud = UserDefaults.standard
        if let f = ud.string(forKey: "deviceFilter"), !f.isEmpty { cfg.deviceFilter = f }
        if ud.object(forKey: "pixelsPerDetent") != nil { cfg.pixelsPerDetent = max(1.0, ud.double(forKey: "pixelsPerDetent")) }
        if ud.object(forKey: "explicitScale") != nil {
            let v = ud.double(forKey: "explicitScale")
            if v > 0 { cfg.explicitScale = v }
        }
        if ud.object(forKey: "accelSlope") != nil { cfg.accelSlope = max(0.0, ud.double(forKey: "accelSlope")) }
        if ud.object(forKey: "accelKnee") != nil { cfg.accelKnee = max(0.0, ud.double(forKey: "accelKnee")) }
        if ud.object(forKey: "smoothingTauMs") != nil { cfg.smoothingTauMs = max(0.0, ud.double(forKey: "smoothingTauMs")) }
        if ud.object(forKey: "momentumEnabled") != nil { cfg.momentumEnabled = ud.bool(forKey: "momentumEnabled") }
        if ud.object(forKey: "momentumDecaySec") != nil { cfg.momentumDecaySec = max(0.05, ud.double(forKey: "momentumDecaySec")) }
        if ud.object(forKey: "momentumMinVelocity") != nil { cfg.momentumMinVelocity = max(50.0, ud.double(forKey: "momentumMinVelocity")) }
        if ud.object(forKey: "momentumBoost") != nil { cfg.momentumBoost = max(0.1, ud.double(forKey: "momentumBoost")) }
        if ud.object(forKey: "tapToStopMomentum") != nil { cfg.tapToStopMomentum = ud.bool(forKey: "tapToStopMomentum") }
        if ud.object(forKey: "invertH") != nil { cfg.invertH = ud.bool(forKey: "invertH") }
        return cfg
    }
}

// MARK: - Timing & System Helpers

private let machTimebase: mach_timebase_info_data_t = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return info
}()

private func machTicksToSeconds(_ ticks: UInt64) -> Double {
    let nanos = Double(ticks) * Double(machTimebase.numer) / Double(machTimebase.denom)
    return nanos / 1_000_000_000.0
}

private func nowSeconds() -> Double {
    return machTicksToSeconds(mach_absolute_time())
}

private func systemNaturalScrollEnabled() -> Bool {
    if let val = CFPreferencesCopyAppValue("com.apple.swipescrolldirection" as CFString, kCFPreferencesAnyApplication) {
        if let b = val as? Bool { return b }
        if let n = val as? NSNumber { return n.boolValue }
    }
    return true
}

// MARK: - IOKit HID Helpers

private func hidDeviceString(_ device: IOHIDDevice, key: String) -> String {
    guard let val = IOHIDDeviceGetProperty(device, key as CFString) else { return "" }
    return String(describing: val)
}

private func hidDeviceInt(_ device: IOHIDDevice, key: String) -> Int? {
    guard let val = IOHIDDeviceGetProperty(device, key as CFString) else { return nil }
    if let num = val as? NSNumber { return num.intValue }
    return nil
}

private func physicalDeviceKey(_ device: IOHIDDevice) -> String {
    let transport = hidDeviceString(device, key: kIOHIDTransportKey)
    let vid = hidDeviceInt(device, key: kIOHIDVendorIDKey) ?? -1
    let pid = hidDeviceInt(device, key: kIOHIDProductIDKey) ?? -1
    let loc = hidDeviceInt(device, key: kIOHIDLocationIDKey) ?? -1
    let uniq = hidDeviceString(device, key: kIOHIDPhysicalDeviceUniqueIDKey)
    let serial = hidDeviceString(device, key: kIOHIDSerialNumberKey)
    return "\(transport)|\(vid)|\(pid)|\(loc)|\(uniq)|\(serial)"
}

private func deviceMatchesFilter(_ device: IOHIDDevice, filter: String) -> Bool {
    guard !filter.isEmpty else { return true }
    let product = hidDeviceString(device, key: kIOHIDProductKey)
    let manufacturer = hidDeviceString(device, key: kIOHIDManufacturerKey)
    return product.localizedCaseInsensitiveContains(filter)
        || manufacturer.localizedCaseInsensitiveContains(filter)
}

private struct ResolutionMultiplierElement {
    let element: IOHIDElement
    let reportID: UInt32
    let reportSize: UInt32
    let logicalMin: Int
    let logicalMax: Int
    let physicalMin: Int
    let physicalMax: Int
    var originalLogicalValue: Int?
    var activeLogicalValue: Int?

    func physicalMultiplier(forLogical logical: Int) -> Double {
        let logSpan = logicalMax - logicalMin
        let physSpan = physicalMax - physicalMin
        guard logSpan > 0, physSpan > 0 else { return Double(max(1, physicalMax)) }
        let clamped = max(logicalMin, min(logicalMax, logical))
        let frac = Double(clamped - logicalMin) / Double(logSpan)
        return max(1.0, Double(physicalMin) + frac * Double(physSpan))
    }

    var effectiveMultiplier: Double {
        if let v = activeLogicalValue {
            return physicalMultiplier(forLogical: v)
        }
        return Double(max(1, physicalMin))
    }
}

private struct DeviceScrollInfo {
    var hasWheel: Bool = false
    var hasACPan: Bool = false
    var wheelReportID: UInt32? = nil
    var panReportID: UInt32? = nil
    var resMultipliers: [ResolutionMultiplierElement] = []
}

private func readHIDElementInteger(_ device: IOHIDDevice, _ element: IOHIDElement) -> Int? {
    let valPtr = UnsafeMutablePointer<Unmanaged<IOHIDValue>>.allocate(capacity: 1)
    defer { valPtr.deallocate() }
    let kr = IOHIDDeviceGetValue(device, element, valPtr)
    guard kr == kIOReturnSuccess else { return nil }
    let v = valPtr.pointee.takeUnretainedValue()
    return IOHIDValueGetIntegerValue(v)
}

private func inspectDeviceScrollInfo(_ device: IOHIDDevice) -> DeviceScrollInfo {
    var info = DeviceScrollInfo()
    guard let elements = IOHIDDeviceCopyMatchingElements(device, nil, IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement] else {
        return info
    }
    for el in elements {
        let page = IOHIDElementGetUsagePage(el)
        let usage = IOHIDElementGetUsage(el)
        let type = IOHIDElementGetType(el)
        if page == UInt32(kHIDPage_GenericDesktop) && usage == UInt32(kHIDUsage_GD_Wheel) {
            info.hasWheel = true
            info.wheelReportID = IOHIDElementGetReportID(el)
        } else if page == UInt32(kHIDPage_Consumer) && usage == UInt32(kHIDUsage_Csmr_ACPan) {
            info.hasACPan = true
            info.panReportID = IOHIDElementGetReportID(el)
        } else if page == UInt32(kHIDPage_GenericDesktop) && usage == kHIDUsageGDResolutionMultiplier
            && type == kIOHIDElementTypeFeature
        {
            let orig = readHIDElementInteger(device, el)
            info.resMultipliers.append(
                ResolutionMultiplierElement(
                    element: el,
                    reportID: IOHIDElementGetReportID(el),
                    reportSize: IOHIDElementGetReportSize(el),
                    logicalMin: IOHIDElementGetLogicalMin(el),
                    logicalMax: IOHIDElementGetLogicalMax(el),
                    physicalMin: IOHIDElementGetPhysicalMin(el),
                    physicalMax: IOHIDElementGetPhysicalMax(el),
                    originalLogicalValue: orig,
                    activeLogicalValue: orig
                )
            )
        }
    }
    return info
}

private func applyMaxResolutionMultipliers(
    device: IOHIDDevice,
    elements: inout [ResolutionMultiplierElement]
) -> Double {
    guard !elements.isEmpty else { return 1.0 }

    var byReportID: [UInt32: [Int]] = [:]
    for idx in elements.indices {
        byReportID[elements[idx].reportID, default: []].append(idx)
    }

    for (repID, indices) in byReportID {
        var dict: [IOHIDElement: IOHIDValue] = [:]
        var targets: [(Int, Int)] = []
        for idx in indices {
            let rm = elements[idx]
            let targetLogical = rm.logicalMax
            dict[rm.element] = IOHIDValueCreateWithIntegerValue(kCFAllocatorDefault, rm.element, 0, CFIndex(targetLogical))
            targets.append((idx, targetLogical))
        }

        var kr = IOHIDDeviceSetValueMultiple(device, dict as CFDictionary)
        if kr != kIOReturnSuccess {
            var anySuccess = false
            for (idx, targetLogical) in targets {
                let rm = elements[idx]
                let hidVal = IOHIDValueCreateWithIntegerValue(kCFAllocatorDefault, rm.element, 0, CFIndex(targetLogical))
                let singleKr = IOHIDDeviceSetValue(device, rm.element, hidVal)
                if singleKr == kIOReturnSuccess { anySuccess = true }
                kr = singleKr
            }
            if !anySuccess && indices.count == 2 && elements[indices[0]].reportSize == 4 && elements[indices[1]].reportSize == 4 {
                let lo = UInt8(targets[0].1 & 0x0F)
                let hi = UInt8(targets[1].1 & 0x0F)
                var reportBytes: [UInt8] = [UInt8(repID & 0xFF), (hi << 4) | lo]
                kr = reportBytes.withUnsafeMutableBytes { buf in
                    IOHIDDeviceSetReport(
                        device,
                        kIOHIDReportTypeFeature,
                        CFIndex(repID),
                        buf.baseAddress!.assumingMemoryBound(to: UInt8.self),
                        buf.count
                    )
                }
            }
        }

        for (idx, targetLogical) in targets {
            let readBack = readHIDElementInteger(device, elements[idx].element)
            if kr == kIOReturnSuccess {
                elements[idx].activeLogicalValue = readBack ?? targetLogical
            } else {
                elements[idx].activeLogicalValue = readBack ?? elements[idx].originalLogicalValue
            }
        }
    }

    return elements.map { $0.effectiveMultiplier }.max() ?? 1.0
}

private func restoreResolutionMultipliers(device: IOHIDDevice, elements: [ResolutionMultiplierElement]) {
    guard !elements.isEmpty else { return }
    var dict: [IOHIDElement: IOHIDValue] = [:]
    for rm in elements {
        let orig = rm.originalLogicalValue ?? rm.logicalMin
        dict[rm.element] = IOHIDValueCreateWithIntegerValue(kCFAllocatorDefault, rm.element, 0, CFIndex(orig))
    }
    _ = IOHIDDeviceSetValueMultiple(device, dict as CFDictionary)
}

// MARK: - Smooth Scroll Engine (On-Demand 120 Hz + Native Phases + F24 Touch)

final class SmoothScrollEngine {
    var config: ScrollConfig
    var naturalScroll: Bool
    let eventSource: CGEventSource?

    var onTouchSensorDetected: (() -> Void)?

    private enum GestureState {
        case idle
        case active
        case momentum
    }

    private struct ScrollSample {
        let time: Double
        let dy: Double
        let dx: Double
    }

    private var state: GestureState = .idle
    private var pendingY: Double = 0.0
    private var pendingX: Double = 0.0
    private var fracRemY: Double = 0.0
    private var fracRemX: Double = 0.0
    private var recentSamples: [ScrollSample] = []

    private var lastInputTime: Double = 0.0
    private var lastTickTime: Double = 0.0

    private var momVelY: Double = 0.0
    private var momVelX: Double = 0.0
    private var momentumStartTime: Double = 0.0
    private var lastMomentumInterruptTime: Double = 0.0
    private let rightClickGraceSec: Double = 0.28

    private(set) var hasTouchSensor: Bool = false
    private(set) var isFingerTouching: Bool = false
    private var lastTouchDownTime: Double = 0.0
    private var lastTouchUpTime: Double = 0.0

    var activeMultiplier: Double = 1.0
    var descriptorMaxMultiplier: Double = 1.0

    var pixelsPerRawUnit: Double {
        if let explicit = config.explicitScale { return explicit }
        let denom = max(1.0, max(activeMultiplier, descriptorMaxMultiplier))
        return config.pixelsPerDetent / denom
    }

    var isCoasting: Bool { state == .momentum }

    var pendingSuppressCount: Int = 0
    var lastRawScrollTime: Double = 0.0
    var pendingSuppressRightClickCount: Int = 0
    var lastRightClickSuppressArmTime: Double = 0.0
    var suppressingRightMouseUp: Bool = false

    // On-demand 120 Hz timer: ONLY scheduled while scrolling or coasting (0 wakeups/s when idle)
    private var timer: DispatchSourceTimer?

    init(config: ScrollConfig) {
        self.config = config
        self.naturalScroll = systemNaturalScrollEnabled()
        self.eventSource = CGEventSource(stateID: .hidSystemState)
    }

    func refreshSystemScrollDirection() {
        self.naturalScroll = systemNaturalScrollEnabled()
    }

    private func ensureTimerRunning() {
        guard timer == nil else { return }
        lastTickTime = nowSeconds()
        let intervalNs = UInt64((1.0 / config.tickHz) * 1_000_000_000.0)
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        t.schedule(deadline: .now() + .nanoseconds(Int(intervalNs)), repeating: .nanoseconds(Int(intervalNs)), leeway: .microseconds(500))
        t.setEventHandler { [weak self] in
            self?.tick()
        }
        t.resume()
        self.timer = t
    }

    private func stopTimerIfIdle() {
        guard state == .idle && abs(pendingY) < 0.01 && abs(pendingX) < 0.01 else { return }
        timer?.cancel()
        timer = nil
    }

    func cancelActiveGesture() {
        if state == .active {
            postScrollEvent(dy: 0, dx: 0, phase: kScrollPhaseEnded, momentum: kMomentumPhaseNone)
        } else if state == .momentum {
            postScrollEvent(dy: 0, dx: 0, phase: kScrollPhaseNone, momentum: kMomentumPhaseEnd)
        }
        state = .idle
        pendingY = 0
        pendingX = 0
        fracRemY = 0
        fracRemX = 0
        momVelY = 0
        momVelX = 0
        recentSamples.removeAll(keepingCapacity: true)
        pendingSuppressCount = 0
        pendingSuppressRightClickCount = 0
        suppressingRightMouseUp = false
        stopTimerIfIdle()
    }

    func handleTouchStateChanged(touching: Bool) {
        let now = nowSeconds()
        if !hasTouchSensor {
            hasTouchSensor = true
            onTouchSensorDetected?()
        }
        if touching {
            if !isFingerTouching {
                isFingerTouching = true
                lastTouchDownTime = now
                if state == .momentum {
                    _ = interruptMomentum()
                }
            }
        } else {
            if isFingerTouching {
                isFingerTouching = false
                lastTouchUpTime = now
            }
        }
    }

    func resetTouchState() {
        isFingerTouching = false
    }

    @discardableResult
    func interruptMomentum() -> Bool {
        guard state == .momentum else { return false }
        let now = nowSeconds()
        postScrollEvent(dy: 0, dx: 0, phase: kScrollPhaseNone, momentum: kMomentumPhaseEnd)
        state = .idle
        momVelY = 0
        momVelX = 0
        fracRemY = 0
        fracRemX = 0
        lastMomentumInterruptTime = now
        stopTimerIfIdle()
        return true
    }

    func handleNonScrollTouchActivity() {
        _ = interruptMomentum()
    }

    func handleZeroDeltaTouchReport() {
        guard state == .momentum else { return }
        if nowSeconds() - momentumStartTime >= 0.035 {
            _ = interruptMomentum()
        }
    }

    func handleRightButtonDown() -> Bool {
        let now = nowSeconds()
        let wasCoasting = interruptMomentum()
        let recentlyInterrupted = (now - lastMomentumInterruptTime) <= rightClickGraceSec
        if config.tapToStopMomentum && (wasCoasting || recentlyInterrupted) {
            pendingSuppressRightClickCount += 1
            lastRightClickSuppressArmTime = now
            return true
        }
        return false
    }

    func shouldSuppressRightMouseDownFromTap() -> Bool {
        guard config.tapToStopMomentum else { return false }
        let now = nowSeconds()
        if pendingSuppressRightClickCount > 0 && (now - lastRightClickSuppressArmTime) <= 0.12 {
            pendingSuppressRightClickCount -= 1
            return true
        }
        if state == .momentum {
            _ = interruptMomentum()
            return true
        }
        if (now - lastMomentumInterruptTime) <= rightClickGraceSec {
            return true
        }
        return false
    }

    func enqueueRawScroll(rawV: Int, rawH: Int, addSuppressToken: Bool) {
        guard rawV != 0 || rawH != 0 else { return }

        let now = nowSeconds()
        if addSuppressToken {
            // Expire any old tokens before adding a new one
            if pendingSuppressCount > 0 && (now - lastRawScrollTime) * 1000.0 > config.suppressWindowMs * 2.0 {
                pendingSuppressCount = 0
            }
            pendingSuppressCount += 1
        }
        lastRawScrollTime = now

        let signV: Double = naturalScroll ? -1.0 : 1.0
        let signH: Double = (naturalScroll ? 1.0 : -1.0) * (config.invertH ? -1.0 : 1.0)

        let scale = pixelsPerRawUnit
        let shapedV = shapeDelta(Double(rawV), scale: scale) * signV
        let shapedH = shapeDelta(Double(rawH), scale: scale) * signH

        if state == .momentum {
            _ = interruptMomentum()
            pendingY = 0
            pendingX = 0
            recentSamples.removeAll(keepingCapacity: true)
        } else if state == .idle && (now - lastInputTime) > 0.15 {
            recentSamples.removeAll(keepingCapacity: true)
        }

        recentSamples.append(ScrollSample(time: now, dy: shapedV, dx: shapedH))
        let cutoff = now - 0.110
        if let firstValid = recentSamples.firstIndex(where: { $0.time >= cutoff }), firstValid > 0 {
            recentSamples.removeFirst(firstValid)
        }

        lastInputTime = now
        pendingY += shapedV
        pendingX += shapedH

        ensureTimerRunning()

        if config.smoothingTauMs <= 0.01 {
            drainNow(fraction: 1.0)
        }
    }

    private func computeReleaseVelocity(relativeToNow: Bool) -> (Double, Double) {
        guard !recentSamples.isEmpty else { return (0, 0) }
        let now = nowSeconds()
        let windowSec = 0.085
        let tEnd = relativeToNow ? now : lastInputTime
        let tStart = tEnd - windowSec
        if relativeToNow && (now - lastInputTime) > windowSec {
            return (0, 0)
        }
        var sumY = 0.0
        var sumX = 0.0
        var earliest = tEnd
        var count = 0
        for s in recentSamples where s.time >= tStart {
            sumY += s.dy
            sumX += s.dx
            if s.time < earliest { earliest = s.time }
            count += 1
        }
        guard count > 0 else { return (0, 0) }
        let span = max(0.050, lastInputTime - earliest + 0.015)
        return (sumY / span, sumX / span)
    }

    private func shapeDelta(_ raw: Double, scale: Double) -> Double {
        let mag = abs(raw)
        var mult = 1.0
        if mag > config.accelKnee && config.accelSlope > 0 {
            mult += config.accelSlope * (mag - config.accelKnee)
        }
        let base = config.curveExponent == 1.0 ? mag : pow(mag, config.curveExponent)
        return copysign(base * scale * mult, raw)
    }

    private func tick() {
        let now = nowSeconds()
        let dt = max(0.001, min(0.05, now - lastTickTime))
        lastTickTime = now

        if pendingSuppressCount > 0 && (now - lastRawScrollTime) * 1000.0 > config.suppressWindowMs * 2.0 {
            pendingSuppressCount = 0
        }
        if pendingSuppressRightClickCount > 0 && (now - lastRightClickSuppressArmTime) > 0.15 {
            pendingSuppressRightClickCount = 0
        }

        switch state {
        case .idle:
            if abs(pendingY) >= 0.01 || abs(pendingX) >= 0.01 {
                drainNow(fraction: drainFraction(dt: dt))
            } else {
                stopTimerIfIdle()
            }

        case .active:
            let idleMs = (now - lastInputTime) * 1000.0

            // Safety valve in case F24 UP was dropped by RF
            if hasTouchSensor && isFingerTouching && idleMs > 3000.0 && (now - lastTouchDownTime) > 3.0 {
                isFingerTouching = false
            }

            let shouldEndGesture: Bool
            if hasTouchSensor {
                if isFingerTouching {
                    shouldEndGesture = false
                } else {
                    let sinceLiftMs = (now - lastTouchUpTime) * 1000.0
                    shouldEndGesture = (sinceLiftMs >= config.liftEndMs) || (idleMs >= config.gestureEndMs)
                }
            } else {
                shouldEndGesture = (idleMs >= config.gestureEndMs)
            }

            if shouldEndGesture {
                let (relVelY, relVelX) = computeReleaseVelocity(relativeToNow: hasTouchSensor)
                let speed = hypot(relVelY, relVelX)

                if config.momentumEnabled && speed >= config.momentumMinVelocity {
                    if abs(pendingY) >= 1.0 || abs(pendingX) >= 1.0 {
                        drainNow(fraction: drainFraction(dt: dt))
                    }
                    var launchY = relVelY * config.momentumBoost + pendingY / config.momentumDecaySec
                    var launchX = relVelX * config.momentumBoost + pendingX / config.momentumDecaySec
                    let launchSpeed = hypot(launchY, launchX)
                    if launchSpeed > config.momentumMaxVelocity {
                        let clamp = config.momentumMaxVelocity / launchSpeed
                        launchY *= clamp
                        launchX *= clamp
                    }

                    pendingY = 0
                    pendingX = 0
                    fracRemY = 0
                    fracRemX = 0
                    recentSamples.removeAll(keepingCapacity: true)

                    postScrollEvent(dy: 0, dx: 0, phase: kScrollPhaseEnded, momentum: kMomentumPhaseNone)

                    momVelY = launchY
                    momVelX = launchX
                    momentumStartTime = now
                    state = .momentum
                    stepMomentum(dt: dt, isBegin: true)
                    return
                }

                if abs(pendingY) >= 1.0 || abs(pendingX) >= 1.0 {
                    drainNow(fraction: drainFraction(dt: dt))
                    return
                }

                let remDy = Int32((pendingY + fracRemY).rounded())
                let remDx = Int32((pendingX + fracRemX).rounded())
                if remDy != 0 || remDx != 0 {
                    postScrollEvent(dy: remDy, dx: remDx, phase: kScrollPhaseChanged, momentum: kMomentumPhaseNone)
                }
                pendingY = 0
                pendingX = 0
                fracRemY = 0
                fracRemX = 0
                recentSamples.removeAll(keepingCapacity: true)

                postScrollEvent(dy: 0, dx: 0, phase: kScrollPhaseEnded, momentum: kMomentumPhaseNone)
                state = .idle
                stopTimerIfIdle()
                return
            }

            if abs(pendingY) >= 0.25 || abs(pendingX) >= 0.25 {
                drainNow(fraction: drainFraction(dt: dt))
            }

        case .momentum:
            stepMomentum(dt: dt, isBegin: false)
        }
    }

    private func drainFraction(dt: Double) -> Double {
        guard config.smoothingTauMs > 0.01 else { return 1.0 }
        return 1.0 - exp(-dt / (config.smoothingTauMs / 1000.0))
    }

    private func drainNow(fraction: Double) {
        let stepY = pendingY * fraction
        let stepX = pendingX * fraction
        pendingY -= stepY
        pendingX -= stepX

        fracRemY += stepY
        fracRemX += stepX

        let intY = Int32(fracRemY.rounded(.towardZero))
        let intX = Int32(fracRemX.rounded(.towardZero))
        fracRemY -= Double(intY)
        fracRemX -= Double(intX)

        guard intY != 0 || intX != 0 else { return }

        if state == .idle {
            state = .active
            postScrollEvent(dy: 0, dx: 0, phase: kScrollPhaseMayBegin, momentum: kMomentumPhaseNone)
            postScrollEvent(dy: intY, dx: intX, phase: kScrollPhaseBegan, momentum: kMomentumPhaseNone)
        } else {
            postScrollEvent(dy: intY, dx: intX, phase: kScrollPhaseChanged, momentum: kMomentumPhaseNone)
        }
    }

    private func stepMomentum(dt: Double, isBegin: Bool) {
        let decay = exp(-dt / config.momentumDecaySec)
        if !isBegin {
            momVelY *= decay
            momVelX *= decay
        }

        fracRemY += momVelY * dt
        fracRemX += momVelX * dt

        let intY = Int32(fracRemY.rounded(.towardZero))
        let intX = Int32(fracRemX.rounded(.towardZero))
        fracRemY -= Double(intY)
        fracRemX -= Double(intX)

        let speed = hypot(momVelY, momVelX)
        if !isBegin && speed < 45.0 && intY == 0 && intX == 0 {
            postScrollEvent(dy: 0, dx: 0, phase: kScrollPhaseNone, momentum: kMomentumPhaseEnd)
            state = .idle
            momVelY = 0
            momVelX = 0
            fracRemY = 0
            fracRemX = 0
            stopTimerIfIdle()
            return
        }

        if intY != 0 || intX != 0 || isBegin {
            let momPhase = isBegin ? kMomentumPhaseBegin : kMomentumPhaseContinue
            postScrollEvent(dy: intY, dx: intX, phase: kScrollPhaseNone, momentum: momPhase)
        }
    }

    private func postScrollEvent(dy: Int32, dx: Int32, phase: Int64, momentum: Int64) {
        guard let ev = CGEvent(
            scrollWheelEvent2Source: eventSource,
            units: .pixel,
            wheelCount: 2,
            wheel1: dy,
            wheel2: dx,
            wheel3: 0
        ) else { return }

        ev.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        ev.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(dy))
        ev.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(dx))
        ev.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Double(dy) / 10.0)
        ev.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: Double(dx) / 10.0)
        ev.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        ev.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        ev.setIntegerValueField(.eventSourceUserData, value: kSyntheticEventTag)

        ev.post(tap: .cgSessionEventTap)
    }
}

// MARK: - HID & EventTap Controller

private final class AttachedDevice {
    let device: IOHIDDevice
    let physicalKey: String
    let productName: String
    let transport: String
    var scrollInfo: DeviceScrollInfo
    var activeMultiplier: Double = 1.0
    var lastScrollVTimestamp: UInt64 = 0
    var lastScrollHTimestamp: UInt64 = 0
    var lastSuppressedReportTimestamp: UInt64 = 0
    var lastScrollV: Int = 0
    var lastScrollH: Int = 0
    var reportBuffer: UnsafeMutablePointer<UInt8>? = nil

    init(device: IOHIDDevice, physicalKey: String, scrollInfo: DeviceScrollInfo) {
        self.device = device
        self.physicalKey = physicalKey
        let name = hidDeviceString(device, key: kIOHIDProductKey)
        self.productName = name.isEmpty ? "HID Device" : name
        let t = hidDeviceString(device, key: kIOHIDTransportKey)
        self.transport = t.isEmpty ? "HID" : t
        self.scrollInfo = scrollInfo
    }

    deinit {
        reportBuffer?.deallocate()
    }
}

final class SmoothScrollController {
    let engine: SmoothScrollEngine
    var onStateChanged: (() -> Void)?

    private var hidManager: IOHIDManager?
    private var eventTap: CFMachPort?
    private var attachedByPtr: [UnsafeMutableRawPointer: AttachedDevice] = [:]
    private var attachedPhysicalKeys: Set<String> = []
    private var touchKeyDevicesByPtr: [UnsafeMutableRawPointer: String] = [:]
    private var touchKeyPhysicalKeys: Set<String> = []
    private var permissionPollTimer: Timer?

    private(set) var isEnabled: Bool = true
    private(set) var hasAccessibilityPermission: Bool = false
    private(set) var hasInputMonitoringPermission: Bool = false

    var connectedSummaries: [String] {
        attachedByPtr.values.map { dev in
            let mult = Int(dev.activeMultiplier.rounded())
            let shortTransport = dev.transport == "Bluetooth Low Energy" ? "BLE" : dev.transport
            return "\(dev.productName) (\(shortTransport) • \(mult)x)"
        }.sorted()
    }

    var isConnected: Bool { !attachedByPtr.isEmpty }
    var permissionsReady: Bool { hasAccessibilityPermission && hasInputMonitoringPermission && eventTap != nil && hidManager != nil }

    init(config: ScrollConfig) {
        self.engine = SmoothScrollEngine(config: config)
        self.engine.onTouchSensorDetected = { [weak self] in
            self?.onStateChanged?()
        }
    }

    func start(promptIfNeeded: Bool) {
        checkAndInitialize(promptIfNeeded: promptIfNeeded)

        if !permissionsReady {
            permissionPollTimer?.invalidate()
            permissionPollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
                guard let self = self else { return }
                self.checkAndInitialize(promptIfNeeded: false)
                if self.permissionsReady {
                    self.permissionPollTimer?.invalidate()
                    self.permissionPollTimer = nil
                }
            }
        }
    }

    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        if !enabled {
            engine.cancelActiveGesture()
        } else {
            engine.refreshSystemScrollDirection()
            reapplyMultipliers()
        }
        updateEventTapState()
        onStateChanged?()
    }

    func handleWillSleep() {
        engine.cancelActiveGesture()
        engine.resetTouchState()
    }

    func handleDidWake() {
        engine.refreshSystemScrollDirection()
        engine.resetTouchState()
        reapplyMultipliers()
        updateEventTapState()
        onStateChanged?()
    }

    func shutdown() {
        permissionPollTimer?.invalidate()
        permissionPollTimer = nil
        engine.cancelActiveGesture()

        for attached in attachedByPtr.values {
            if !attached.scrollInfo.resMultipliers.isEmpty {
                restoreResolutionMultipliers(device: attached.device, elements: attached.scrollInfo.resMultipliers)
            }
        }
        attachedByPtr.removeAll()
        attachedPhysicalKeys.removeAll()
        touchKeyDevicesByPtr.removeAll()
        touchKeyPhysicalKeys.removeAll()

        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            eventTap = nil
        }
        if let mgr = hidManager {
            IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            hidManager = nil
        }
    }

    private func reapplyMultipliers() {
        for attached in attachedByPtr.values {
            let mult = applyMaxResolutionMultipliers(device: attached.device, elements: &attached.scrollInfo.resMultipliers)
            attached.activeMultiplier = mult
            engine.activeMultiplier = mult
        }
    }

    private func checkAndInitialize(promptIfNeeded: Bool) {
        let axOptions = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: promptIfNeeded] as CFDictionary
        hasAccessibilityPermission = AXIsProcessTrustedWithOptions(axOptions)

        let hidAccess = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
        if hidAccess == kIOHIDAccessTypeGranted {
            hasInputMonitoringPermission = true
        } else {
            if promptIfNeeded {
                _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
            }
            hasInputMonitoringPermission = (IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted)
        }

        if hasAccessibilityPermission && eventTap == nil {
            _ = setupEventTap()
        }
        if hasInputMonitoringPermission && hidManager == nil {
            _ = setupHIDManager()
        }

        updateEventTapState()
        onStateChanged?()
    }

    /// Only keep CGEventTap enabled when the app is enabled AND a target Toucan is actually connected.
    private func updateEventTapState() {
        guard let tap = eventTap else { return }
        let shouldBeActive = isEnabled && !attachedByPtr.isEmpty
        CGEvent.tapEnable(tap: tap, enable: shouldBeActive)
    }

    private func setupEventTap() -> Bool {
        let mask = CGEventMask(1 << CGEventType.scrollWheel.rawValue)
            | CGEventMask(1 << CGEventType.rightMouseDown.rawValue)
            | CGEventMask(1 << CGEventType.rightMouseUp.rawValue)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: cgEventTapCallback,
            userInfo: ctx
        ) else {
            return false
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        self.eventTap = tap
        updateEventTapState()
        return true
    }

    private func setupHIDManager() -> Bool {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching: [[String: Any]] = [
            [kIOHIDDeviceUsagePageKey as String: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey as String: kHIDUsage_GD_Mouse],
            [kIOHIDDeviceUsagePageKey as String: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey as String: kHIDUsage_GD_Pointer],
            [kIOHIDDeviceUsagePageKey as String: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey as String: kHIDUsage_GD_Keyboard],
        ]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matching as CFArray)

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, hidDeviceMatchedCallback, ctx)
        IOHIDManagerRegisterDeviceRemovalCallback(manager, hidDeviceRemovedCallback, ctx)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)

        let kr = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        guard kr == kIOReturnSuccess else {
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            return false
        }
        self.hidManager = manager
        return true
    }

    private func deviceHasTouchKey(_ device: IOHIDDevice) -> Bool {
        guard let elements = IOHIDDeviceCopyMatchingElements(device, nil, IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement] else {
            return false
        }
        for el in elements {
            if IOHIDElementGetUsagePage(el) == UInt32(kHIDPage_KeyboardOrKeypad)
                && IOHIDElementGetUsage(el) == engine.config.touchKeyUsage
            {
                return true
            }
        }
        return false
    }

    func onDeviceMatched(_ device: IOHIDDevice) {
        guard deviceMatchesFilter(device, filter: engine.config.deviceFilter) else { return }

        var info = inspectDeviceScrollInfo(device)
        let pKey = physicalDeviceKey(device)
        let ptr = Unmanaged.passUnretained(device).toOpaque()

        if !info.hasWheel && !info.hasACPan {
            if deviceHasTouchKey(device) && !attachedPhysicalKeys.contains(pKey) && !touchKeyPhysicalKeys.contains(pKey) {
                touchKeyDevicesByPtr[ptr] = pKey
                touchKeyPhysicalKeys.insert(pKey)
                let ctx = Unmanaged.passUnretained(self).toOpaque()
                IOHIDDeviceRegisterInputValueCallback(device, hidInputValueCallback, ctx)
                IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
            }
            return
        }

        if attachedPhysicalKeys.contains(pKey) {
            return
        }

        let mult = applyMaxResolutionMultipliers(device: device, elements: &info.resMultipliers)
        let attached = AttachedDevice(device: device, physicalKey: pKey, scrollInfo: info)
        attached.activeMultiplier = mult
        attachedByPtr[ptr] = attached
        attachedPhysicalKeys.insert(pKey)

        let maxPhys = Double(info.resMultipliers.map { $0.physicalMax }.max() ?? 1)
        engine.activeMultiplier = mult
        engine.descriptorMaxMultiplier = max(1.0, maxPhys)
        engine.refreshSystemScrollDirection()

        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputValueCallback(device, hidInputValueCallback, ctx)
        let maxReportSize = max(64, hidDeviceInt(device, key: kIOHIDMaxInputReportSizeKey) ?? 64)
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: maxReportSize)
        attached.reportBuffer = buf
        IOHIDDeviceRegisterInputReportCallback(device, buf, maxReportSize, hidInputReportCallback, ctx)
        IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)

        updateEventTapState()
        onStateChanged?()
    }

    func onDeviceRemoved(_ device: IOHIDDevice) {
        let ptr = Unmanaged.passUnretained(device).toOpaque()
        if let removed = attachedByPtr.removeValue(forKey: ptr) {
            attachedPhysicalKeys.remove(removed.physicalKey)
            engine.cancelActiveGesture()
            engine.resetTouchState()
            updateEventTapState()
            onStateChanged?()
        } else if let removedKey = touchKeyDevicesByPtr.removeValue(forKey: ptr) {
            touchKeyPhysicalKeys.remove(removedKey)
            engine.resetTouchState()
        }
    }

    func onHIDInputValue(device: IOHIDDevice, value: IOHIDValue) {
        guard isEnabled else { return }

        let ptr = Unmanaged.passUnretained(device).toOpaque()
        let element = IOHIDValueGetElement(value)
        let page = IOHIDElementGetUsagePage(element)
        let usage = IOHIDElementGetUsage(element)
        let intVal = IOHIDValueGetIntegerValue(value)

        if page == UInt32(kHIDPage_KeyboardOrKeypad) && usage == engine.config.touchKeyUsage {
            if attachedByPtr[ptr] != nil || touchKeyDevicesByPtr[ptr] != nil {
                engine.handleTouchStateChanged(touching: intVal != 0)
            }
            return
        }

        guard let attached = attachedByPtr[ptr] else { return }

        if page == UInt32(kHIDPage_GenericDesktop) && usage == UInt32(kHIDUsage_GD_Wheel) {
            if intVal != 0 {
                let ts = IOHIDValueGetTimeStamp(value)
                if ts != 0 && ts == attached.lastScrollVTimestamp && intVal == attached.lastScrollV { return }
                let isNewReport = (ts == 0 || ts != attached.lastSuppressedReportTimestamp)
                attached.lastScrollVTimestamp = ts
                attached.lastScrollV = intVal
                if ts != 0 { attached.lastSuppressedReportTimestamp = ts }
                engine.activeMultiplier = attached.activeMultiplier
                engine.enqueueRawScroll(rawV: intVal, rawH: 0, addSuppressToken: isNewReport)
            }
            return
        }

        if page == UInt32(kHIDPage_Consumer) && usage == UInt32(kHIDUsage_Csmr_ACPan) {
            if intVal != 0 {
                let ts = IOHIDValueGetTimeStamp(value)
                if ts != 0 && ts == attached.lastScrollHTimestamp && intVal == attached.lastScrollH { return }
                let isNewReport = (ts == 0 || ts != attached.lastSuppressedReportTimestamp)
                attached.lastScrollHTimestamp = ts
                attached.lastScrollH = intVal
                if ts != 0 { attached.lastSuppressedReportTimestamp = ts }
                engine.activeMultiplier = attached.activeMultiplier
                engine.enqueueRawScroll(rawV: 0, rawH: intVal, addSuppressToken: isNewReport)
            }
            return
        }

        if intVal != 0 {
            if page == UInt32(kHIDPage_Button) && usage == 2 {
                _ = engine.handleRightButtonDown()
            } else if page == UInt32(kHIDPage_Button) {
                engine.handleNonScrollTouchActivity()
            } else if page == UInt32(kHIDPage_GenericDesktop) && (usage == UInt32(kHIDUsage_GD_X) || usage == UInt32(kHIDUsage_GD_Y)) {
                engine.handleNonScrollTouchActivity()
            }
        }
    }

    func onHIDRawReport(device: IOHIDDevice, reportID: UInt32, report: UnsafeMutablePointer<UInt8>, length: CFIndex) {
        guard isEnabled, engine.isCoasting else { return }
        let ptr = Unmanaged.passUnretained(device).toOpaque()
        guard let attached = attachedByPtr[ptr] else { return }
        guard let wheelRepID = attached.scrollInfo.wheelReportID, reportID == wheelRepID, length >= 2 else { return }

        let startIdx = (report[0] == UInt8(reportID & 0xFF)) ? 1 : 0
        guard startIdx < length else { return }
        for i in startIdx..<length {
            if report[i] != 0 { return }
        }
        engine.handleZeroDeltaTouchReport()
    }

    func onCGEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            updateEventTapState()
            return Unmanaged.passUnretained(event)
        }

        guard isEnabled, !attachedByPtr.isEmpty else {
            return Unmanaged.passUnretained(event)
        }

        if type == .rightMouseDown {
            if engine.shouldSuppressRightMouseDownFromTap() {
                engine.suppressingRightMouseUp = true
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        if type == .rightMouseUp {
            if engine.suppressingRightMouseUp {
                engine.suppressingRightMouseUp = false
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .scrollWheel else {
            return Unmanaged.passUnretained(event)
        }

        if event.getIntegerValueField(.eventSourceUserData) == kSyntheticEventTag {
            return Unmanaged.passUnretained(event)
        }

        if event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0 {
            return Unmanaged.passUnretained(event)
        }

        let ageMs = (nowSeconds() - engine.lastRawScrollTime) * 1000.0
        if engine.pendingSuppressCount > 0 && ageMs <= engine.config.suppressWindowMs {
            engine.pendingSuppressCount -= 1
            return nil
        }

        return Unmanaged.passUnretained(event)
    }
}

// MARK: - C Callbacks

private let hidDeviceMatchedCallback: IOHIDDeviceCallback = { context, _, _, device in
    guard let context = context else { return }
    Unmanaged<SmoothScrollController>.fromOpaque(context).takeUnretainedValue().onDeviceMatched(device)
}

private let hidDeviceRemovedCallback: IOHIDDeviceCallback = { context, _, _, device in
    guard let context = context else { return }
    Unmanaged<SmoothScrollController>.fromOpaque(context).takeUnretainedValue().onDeviceRemoved(device)
}

private let hidInputValueCallback: IOHIDValueCallback = { context, _, sender, value in
    guard let context = context, let sender = sender else { return }
    let ctrl = Unmanaged<SmoothScrollController>.fromOpaque(context).takeUnretainedValue()
    let device = Unmanaged<IOHIDDevice>.fromOpaque(sender).takeUnretainedValue()
    ctrl.onHIDInputValue(device: device, value: value)
}

private let hidInputReportCallback: IOHIDReportCallback = { context, _, sender, _, reportID, report, reportLength in
    guard let context = context, let sender = sender else { return }
    let ctrl = Unmanaged<SmoothScrollController>.fromOpaque(context).takeUnretainedValue()
    let device = Unmanaged<IOHIDDevice>.fromOpaque(sender).takeUnretainedValue()
    ctrl.onHIDRawReport(device: device, reportID: reportID, report: report, length: reportLength)
}

private let cgEventTapCallback: CGEventTapCallBack = { _, type, event, refcon in
    guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
    return Unmanaged<SmoothScrollController>.fromOpaque(refcon).takeUnretainedValue().onCGEvent(type: type, event: event)
}

// MARK: - Menu-Bar Application Delegate

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var controller: SmoothScrollController!

    private var statusHeaderItem: NSMenuItem!
    private var touchStatusItem: NSMenuItem!
    private var permissionItem: NSMenuItem!
    private var inputMonPermissionItem: NSMenuItem!
    private var enabledItem: NSMenuItem!
    private var momentumItem: NSMenuItem!
    private var tapStopItem: NSMenuItem!
    private var launchAtLoginItem: NSMenuItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Single-instance guard
        if let bundleID = Bundle.main.bundleIdentifier {
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            if running.count > 1 {
                NSApp.terminate(nil)
                return
            }
        }

        let config = ScrollConfig.loadFromDefaults()
        controller = SmoothScrollController(config: config)
        controller.onStateChanged = { [weak self] in
            DispatchQueue.main.async { self?.refreshUI() }
        }

        setupStatusBar()
        setupWorkspaceObservers()

        controller.start(promptIfNeeded: true)
        refreshUI()
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.shutdown()
    }

    private func setupWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(onWillSleep), name: NSWorkspace.willSleepNotification, object: nil)
        nc.addObserver(self, selector: #selector(onDidWake), name: NSWorkspace.didWakeNotification, object: nil)
    }

    @objc private func onWillSleep() {
        controller.handleWillSleep()
    }

    @objc private func onDidWake() {
        controller.handleDidWake()
    }

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()

        statusHeaderItem = NSMenuItem(title: "ToucanScroll", action: nil, keyEquivalent: "")
        statusHeaderItem.isEnabled = false
        menu.addItem(statusHeaderItem)

        touchStatusItem = NSMenuItem(title: "Touch-to-Stop (F24): Standby", action: nil, keyEquivalent: "")
        touchStatusItem.isEnabled = false
        menu.addItem(touchStatusItem)

        permissionItem = NSMenuItem(title: "Grant Accessibility Permission…", action: #selector(openAccessibilitySettings), keyEquivalent: "")
        permissionItem.target = self
        menu.addItem(permissionItem)

        inputMonPermissionItem = NSMenuItem(title: "Grant Input Monitoring Permission…", action: #selector(openInputMonitoringSettings), keyEquivalent: "")
        inputMonPermissionItem.target = self
        menu.addItem(inputMonPermissionItem)

        menu.addItem(.separator())

        enabledItem = NSMenuItem(title: "Enabled", action: #selector(toggleEnabled), keyEquivalent: "e")
        enabledItem.target = self
        menu.addItem(enabledItem)

        momentumItem = NSMenuItem(title: "Momentum Coasting", action: #selector(toggleMomentum), keyEquivalent: "")
        momentumItem.target = self
        menu.addItem(momentumItem)

        tapStopItem = NSMenuItem(title: "Touch / Tap Stops Coasting", action: #selector(toggleTapStop), keyEquivalent: "")
        tapStopItem.target = self
        menu.addItem(tapStopItem)

        menu.addItem(.separator())

        launchAtLoginItem = NSMenuItem(title: "Start at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launchAtLoginItem.target = self
        menu.addItem(launchAtLoginItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit ToucanScroll", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func setStatusIcon(symbol: String, fallback: String) {
        guard let button = statusItem.button else { return }
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "ToucanScroll") {
            img.isTemplate = true
            button.image = img
            button.title = ""
        } else {
            button.image = nil
            button.title = fallback
        }
    }

    private func refreshUI() {
        let missingAX = !controller.hasAccessibilityPermission
        let missingIM = !controller.hasInputMonitoringPermission

        permissionItem.isHidden = !missingAX
        inputMonPermissionItem.isHidden = !missingIM

        if missingAX || missingIM {
            statusHeaderItem.title = "Permissions Required"
            setStatusIcon(symbol: "exclamationmark.triangle", fallback: "TS!")
        } else if !controller.isEnabled {
            statusHeaderItem.title = "Paused"
            setStatusIcon(symbol: "pause.circle", fallback: "TS‖")
        } else if controller.isConnected {
            statusHeaderItem.title = controller.connectedSummaries.joined(separator: ", ")
            setStatusIcon(symbol: "arrow.up.arrow.down.circle.fill", fallback: "TS")
        } else {
            statusHeaderItem.title = "Waiting for \(controller.engine.config.deviceFilter)…"
            setStatusIcon(symbol: "arrow.up.arrow.down.circle", fallback: "ts")
        }

        touchStatusItem.isHidden = !controller.isConnected
        if controller.engine.hasTouchSensor {
            touchStatusItem.title = "Touch-to-Stop (F24): Active"
        } else {
            touchStatusItem.title = "Touch-to-Stop (F24): Waiting for touch"
        }

        enabledItem.state = controller.isEnabled ? .on : .off
        momentumItem.state = controller.engine.config.momentumEnabled ? .on : .off
        tapStopItem.state = controller.engine.config.tapToStopMomentum ? .on : .off

        if #available(macOS 13.0, *) {
            launchAtLoginItem.isHidden = false
            launchAtLoginItem.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        } else {
            launchAtLoginItem.isHidden = true
        }
    }

    @objc private func toggleEnabled() {
        controller.setEnabled(!controller.isEnabled)
    }

    @objc private func toggleMomentum() {
        let next = !controller.engine.config.momentumEnabled
        controller.engine.config.momentumEnabled = next
        UserDefaults.standard.set(next, forKey: "momentumEnabled")
        refreshUI()
    }

    @objc private func toggleTapStop() {
        let next = !controller.engine.config.tapToStopMomentum
        controller.engine.config.tapToStopMomentum = next
        UserDefaults.standard.set(next, forKey: "tapToStopMomentum")
        refreshUI()
    }

    @objc private func toggleLaunchAtLogin() {
        guard #available(macOS 13.0, *) else { return }
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not update Login Item"
            alert.informativeText = "Make sure ToucanScroll.app is installed in /Applications.\n\n\(error.localizedDescription)"
            alert.runModal()
        }
        refreshUI()
    }

    @objc private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openInputMonitoringSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

// MARK: - Entry Point

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()

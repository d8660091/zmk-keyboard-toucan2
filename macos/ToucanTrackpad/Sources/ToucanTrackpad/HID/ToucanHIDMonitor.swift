import Foundation
import IOKit
import IOKit.hid
import QuartzCore

public struct ToucanDeviceInfo: Identifiable, Equatable, Sendable {
    public let id: String
    public let productName: String
    public let vendorID: Int
    public let productID: Int
    public let transport: String

    public init(id: String, productName: String, vendorID: Int, productID: Int, transport: String) {
        self.id = id
        self.productName = productName
        self.vendorID = vendorID
        self.productID = productID
        self.transport = transport
    }
}

public final class ToucanHIDMonitor {
    public var deviceNameMatch: String
    public var onDevicesChanged: (([ToucanDeviceInfo]) -> Void)?
    public var onTouchChanged: ((Bool, Double) -> Void)?
    public var onRawScroll: ((Double, Double, Double) -> Void)?
    public var onRawPointerMove: ((Double, Double, Double) -> Void)?

    private var manager: IOHIDManager?
    private var matchedDevices: [UnsafeMutableRawPointer: ToucanDeviceInfo] = [:]
    private var isStarted = false

    public init(deviceNameMatch: String = "Toucan") {
        self.deviceNameMatch = deviceNameMatch
    }

    deinit {
        stop()
    }

    public func start() {
        guard !isStarted else { return }

        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching: [[String: Any]] = [
            [
                kIOHIDDeviceUsagePageKey as String: kHIDPage_GenericDesktop,
                kIOHIDDeviceUsageKey as String: kHIDUsage_GD_Mouse
            ],
            [
                kIOHIDDeviceUsagePageKey as String: kHIDPage_GenericDesktop,
                kIOHIDDeviceUsageKey as String: kHIDUsage_GD_Keyboard
            ],
            [
                kIOHIDDeviceUsagePageKey as String: kHIDPage_GenericDesktop,
                kIOHIDDeviceUsageKey as String: kHIDUsage_GD_Pointer
            ]
        ]

        IOHIDManagerSetDeviceMatchingMultiple(mgr, matching as CFArray)

        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(mgr, { ctx, _, _, device in
            guard let ctx else { return }
            let monitor = Unmanaged<ToucanHIDMonitor>.fromOpaque(ctx).takeUnretainedValue()
            monitor.handleDeviceMatched(device)
        }, context)

        IOHIDManagerRegisterDeviceRemovalCallback(mgr, { ctx, _, _, device in
            guard let ctx else { return }
            let monitor = Unmanaged<ToucanHIDMonitor>.fromOpaque(ctx).takeUnretainedValue()
            monitor.handleDeviceRemoved(device)
        }, context)

        IOHIDManagerRegisterInputValueCallback(mgr, { ctx, _, _, value in
            guard let ctx else { return }
            let monitor = Unmanaged<ToucanHIDMonitor>.fromOpaque(ctx).takeUnretainedValue()
            monitor.handleInputValue(value)
        }, context)

        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        let result = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        if result != kIOReturnSuccess {
            NSLog("ToucanHIDMonitor: IOHIDManagerOpen returned 0x%x", result)
        }

        self.manager = mgr
        self.isStarted = true
    }

    public func stop() {
        guard isStarted, let mgr = manager else { return }
        IOHIDManagerUnscheduleFromRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        manager = nil
        matchedDevices.removeAll()
        isStarted = false
        onDevicesChanged?([])
    }

    public func updateDeviceNameMatch(_ newMatch: String) {
        guard newMatch != deviceNameMatch else { return }
        deviceNameMatch = newMatch
        stop()
        start()
    }

    // MARK: - Callbacks

    private func handleDeviceMatched(_ device: IOHIDDevice) {
        guard let info = extractMatchingInfo(device) else { return }
        let key = Unmanaged.passUnretained(device).toOpaque()
        matchedDevices[key] = info
        notifyDevicesChanged()
    }

    private func handleDeviceRemoved(_ device: IOHIDDevice) {
        let key = Unmanaged.passUnretained(device).toOpaque()
        if matchedDevices.removeValue(forKey: key) != nil {
            notifyDevicesChanged()
        }
    }

    private func handleInputValue(_ value: IOHIDValue) {
        let element = IOHIDValueGetElement(value)
        let device = IOHIDElementGetDevice(element)
        let key = Unmanaged.passUnretained(device).toOpaque()
        guard matchedDevices[key] != nil else { return }

        let usagePage = IOHIDElementGetUsagePage(element)
        let usage = IOHIDElementGetUsage(element)
        let intValue = IOHIDValueGetIntegerValue(value)
        let now = CACurrentMediaTime()

        // Keyboard Usage Page 0x07, Usage 0x73 = F24 (ZMK hybrid touch signal)
        if usagePage == UInt32(kHIDPage_KeyboardOrKeypad) && usage == 0x73 {
            onTouchChanged?(intValue != 0, now)
            return
        }

        // Scroll Wheel (Vertical)
        if usagePage == UInt32(kHIDPage_GenericDesktop) && usage == UInt32(kHIDUsage_GD_Wheel) {
            if intValue != 0 {
                onRawScroll?(0, Double(intValue), now)
            }
            return
        }

        // Consumer AC Pan (Horizontal scroll)
        if usagePage == UInt32(kHIDPage_Consumer) && usage == UInt32(kHIDUsage_Csmr_ACPan) {
            if intValue != 0 {
                onRawScroll?(Double(intValue), 0, now)
            }
            return
        }

        // Pointer X / Y
        if usagePage == UInt32(kHIDPage_GenericDesktop) {
            if usage == UInt32(kHIDUsage_GD_X) && intValue != 0 {
                onRawPointerMove?(Double(intValue), 0, now)
            } else if usage == UInt32(kHIDUsage_GD_Y) && intValue != 0 {
                onRawPointerMove?(0, Double(intValue), now)
            }
        }
    }

    private func extractMatchingInfo(_ device: IOHIDDevice) -> ToucanDeviceInfo? {
        let product = stringProperty(device, key: kIOHIDProductKey) ?? ""
        let trimmedMatch = deviceNameMatch.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedMatch.isEmpty {
            guard product.localizedCaseInsensitiveContains(trimmedMatch) else { return nil }
        }

        let vendorID = intProperty(device, key: kIOHIDVendorIDKey) ?? 0
        let productID = intProperty(device, key: kIOHIDProductIDKey) ?? 0
        let locationID = intProperty(device, key: kIOHIDLocationIDKey) ?? Int(bitPattern: Unmanaged.passUnretained(device).toOpaque())
        let transport = stringProperty(device, key: kIOHIDTransportKey) ?? "Unknown"
        let id = "\(vendorID)-\(productID)-\(locationID)"

        return ToucanDeviceInfo(
            id: id,
            productName: product.isEmpty ? "Unknown HID Device" : product,
            vendorID: vendorID,
            productID: productID,
            transport: transport
        )
    }

    private func notifyDevicesChanged() {
        var seen = Set<String>()
        let unique = matchedDevices.values.filter { info in
            seen.insert(info.id).inserted
        }.sorted { $0.productName < $1.productName }
        onDevicesChanged?(unique)
    }

    private func stringProperty(_ device: IOHIDDevice, key: String) -> String? {
        IOHIDDeviceGetProperty(device, key as CFString) as? String
    }

    private func intProperty(_ device: IOHIDDevice, key: String) -> Int? {
        (IOHIDDeviceGetProperty(device, key as CFString) as? NSNumber)?.intValue
    }
}

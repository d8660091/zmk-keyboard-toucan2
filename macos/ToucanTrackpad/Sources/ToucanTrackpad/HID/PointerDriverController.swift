import Foundation
import IOKit.hid
import CIOKitBridge

public final class PointerDriverController {
    private struct PropertySnapshot {
        let accelerationType: AnyObject?
        let mouseAcceleration: AnyObject?
        let trackpadAcceleration: AnyObject?
        let pointerResolution: AnyObject?
    }

    private static let keyAccelType = "HIDPointerAccelerationType" as CFString
    private static let keyMouseAccel = "HIDMouseAcceleration" as CFString
    private static let keyTrackpadAccel = "HIDTrackpadAcceleration" as CFString
    private static let keyPointerResolution = "HIDPointerResolution" as CFString
    private static let keyProduct = "Product" as CFString

    private var snapshots: [UInt64: PropertySnapshot] = [:]
    public private(set) var lastStatus: String = "Not applied"
    public private(set) var matchedServiceCount: Int = 0

    public init() {}

    @discardableResult
    public func apply(config: TrackpadConfig) -> String {
        let client = makeEventSystemClient()

        let services = matchingMouseServices(client: client, nameMatch: config.deviceNameMatch)
        matchedServiceCount = services.count

        guard !services.isEmpty else {
            lastStatus = "Waiting for \(config.deviceNameMatch) pointer service"
            return lastStatus
        }

        if !config.enabled || config.cursorMode == .systemDefault {
            restore(services: services)
            lastStatus = config.enabled ? "System Default (Restored)" : "Disabled (Restored)"
            return lastStatus
        }

        for service in services {
            snapshotIfNeeded(service: service)

            let fixedRes = NSNumber(value: Int32(max(100.0, config.pointerResolutionDPI) * 65536.0))
            _ = IOHIDServiceClientSetProperty(service, Self.keyPointerResolution, fixedRes)

            switch config.cursorMode {
            case .magicTrackpad:
                _ = IOHIDServiceClientSetProperty(
                    service,
                    Self.keyAccelType,
                    "HIDTrackpadAcceleration" as CFString
                )
                let fixedAccel = NSNumber(value: Int32(config.trackpadAcceleration * 65536.0))
                _ = IOHIDServiceClientSetProperty(service, Self.keyTrackpadAccel, fixedAccel)

            case .linear:
                _ = IOHIDServiceClientSetProperty(
                    service,
                    Self.keyAccelType,
                    "HIDMouseAcceleration" as CFString
                )
                // -1.0 in 16.16 fixed-point disables macOS pointer acceleration
                let disabledAccel = NSNumber(value: Int32(-65536))
                _ = IOHIDServiceClientSetProperty(service, Self.keyMouseAccel, disabledAccel)

            case .systemDefault:
                break
            }
        }

        lastStatus = "\(config.cursorMode.displayName) (\(Int(config.pointerResolutionDPI)) DPI)"
        return lastStatus
    }

    public func restoreAll() {
        guard !snapshots.isEmpty else {
            return
        }
        let client = makeEventSystemClient()
        guard let cfServices = IOHIDEventSystemClientCopyServices(client) else {
            return
        }

        let count = CFArrayGetCount(cfServices)
        var allServices: [IOHIDServiceClient] = []
        for idx in 0..<count {
            guard let ptr = CFArrayGetValueAtIndex(cfServices, idx) else { continue }
            let service = unsafeBitCast(ptr, to: IOHIDServiceClient.self)
            allServices.append(service)
        }
        restore(services: allServices)
        lastStatus = "Restored defaults"
    }

    // MARK: - Private helpers

    private func makeEventSystemClient() -> IOHIDEventSystemClient {
        IOHIDEventSystemClientCreate(kCFAllocatorDefault)
            ?? IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
    }

    private func matchingMouseServices(client: IOHIDEventSystemClient, nameMatch: String) -> [IOHIDServiceClient] {
        guard let cfServices = IOHIDEventSystemClientCopyServices(client) else {
            return []
        }

        let trimmedMatch = nameMatch.trimmingCharacters(in: .whitespacesAndNewlines)
        let count = CFArrayGetCount(cfServices)
        var matched: [IOHIDServiceClient] = []

        for idx in 0..<count {
            guard let ptr = CFArrayGetValueAtIndex(cfServices, idx) else { continue }
            let service = unsafeBitCast(ptr, to: IOHIDServiceClient.self)

            let conformsToMouse = IOHIDServiceClientConformsTo(
                service,
                UInt32(kHIDPage_GenericDesktop),
                UInt32(kHIDUsage_GD_Mouse)
            )
            guard conformsToMouse != 0 else { continue }

            let product = copyProperty(service: service, key: Self.keyProduct) as? String ?? ""
            if !trimmedMatch.isEmpty && !product.localizedCaseInsensitiveContains(trimmedMatch) {
                continue
            }
            matched.append(service)
        }

        return matched
    }

    private func snapshotIfNeeded(service: IOHIDServiceClient) {
        guard let regID = registryID(for: service), snapshots[regID] == nil else { return }
        snapshots[regID] = PropertySnapshot(
            accelerationType: copyProperty(service: service, key: Self.keyAccelType),
            mouseAcceleration: copyProperty(service: service, key: Self.keyMouseAccel),
            trackpadAcceleration: copyProperty(service: service, key: Self.keyTrackpadAccel),
            pointerResolution: copyProperty(service: service, key: Self.keyPointerResolution)
        )
    }

    private func restore(services: [IOHIDServiceClient]) {
        for service in services {
            guard let regID = registryID(for: service),
                  let snapshot = snapshots[regID] else { continue }

            if let val = snapshot.accelerationType as? String {
                _ = IOHIDServiceClientSetProperty(service, Self.keyAccelType, val as CFString)
            }
            if let val = snapshot.mouseAcceleration as? NSNumber {
                _ = IOHIDServiceClientSetProperty(service, Self.keyMouseAccel, val)
            }
            if let val = snapshot.trackpadAcceleration as? NSNumber {
                _ = IOHIDServiceClientSetProperty(service, Self.keyTrackpadAccel, val)
            }
            if let val = snapshot.pointerResolution as? NSNumber {
                _ = IOHIDServiceClientSetProperty(service, Self.keyPointerResolution, val)
            }
        }
    }

    private func copyProperty(service: IOHIDServiceClient, key: CFString) -> AnyObject? {
        guard let value = IOHIDServiceClientCopyProperty(service, key) else {
            return nil
        }
        return value
    }

    private func registryID(for service: IOHIDServiceClient) -> UInt64? {
        guard let raw = IOHIDServiceClientGetRegistryID(service) as? NSNumber else {
            return nil
        }
        return raw.uint64Value
    }
}

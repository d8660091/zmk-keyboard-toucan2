import Foundation

public enum CursorMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case magicTrackpad = "magicTrackpad"
    case linear = "linear"
    case systemDefault = "systemDefault"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .magicTrackpad: return "Magic Trackpad"
        case .linear: return "Linear (Raw)"
        case .systemDefault: return "macOS Default"
        }
    }
}

public enum TrackpadPreset: String, CaseIterable, Identifiable, Sendable {
    case magicTrackpad
    case snappy43mm
    case precisionCoding
    case linearRaw

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .magicTrackpad: return "Magic Trackpad"
        case .snappy43mm: return "Snappy 43mm"
        case .precisionCoding: return "Precision Coding"
        case .linearRaw: return "Linear Raw"
        }
    }
}

public struct TrackpadConfig: Codable, Equatable, Sendable {
    // Device matching & master toggle
    public var deviceNameMatch: String = "Toucan"
    public var enabled: Bool = true

    // Scroll settings
    public var scrollEnabled: Bool = true
    public var scrollSpeed: Double = 3.2
    public var scrollAcceleration: Double = 0.35
    public var inertiaEnabled: Bool = true
    public var inertiaFriction: Double = 0.952
    public var inertiaBoost: Double = 1.0
    public var minInertiaVelocity: Double = 55.0
    public var stopVelocity: Double = 8.0
    public var axisLockEnabled: Bool = true
    public var invertScrollY: Bool = false
    public var invertScrollX: Bool = false
    public var cancelInertiaOnModifier: Bool = true
    public var fallbackLiftTimeoutMs: Double = 55.0

    // Cursor settings
    public var cursorMode: CursorMode = .magicTrackpad
    public var pointerResolutionDPI: Double = 620.0
    public var trackpadAcceleration: Double = 1.35
    public var smallPadFlickBoost: Double = 0.0
    public var liftAntiJitterEnabled: Bool = true

    public init() {}

    public mutating func applyPreset(_ preset: TrackpadPreset) {
        switch preset {
        case .magicTrackpad:
            scrollEnabled = true
            scrollSpeed = 3.2
            scrollAcceleration = 0.35
            inertiaEnabled = true
            inertiaFriction = 0.952
            inertiaBoost = 1.0
            minInertiaVelocity = 55.0
            stopVelocity = 8.0
            axisLockEnabled = true
            cursorMode = .magicTrackpad
            pointerResolutionDPI = 620.0
            trackpadAcceleration = 1.35
            smallPadFlickBoost = 0.0
            liftAntiJitterEnabled = true
        case .snappy43mm:
            scrollEnabled = true
            scrollSpeed = 3.8
            scrollAcceleration = 0.55
            inertiaEnabled = true
            inertiaFriction = 0.958
            inertiaBoost = 1.15
            minInertiaVelocity = 45.0
            stopVelocity = 8.0
            axisLockEnabled = true
            cursorMode = .magicTrackpad
            pointerResolutionDPI = 540.0
            trackpadAcceleration = 1.65
            smallPadFlickBoost = 0.45
            liftAntiJitterEnabled = true
        case .precisionCoding:
            scrollEnabled = true
            scrollSpeed = 2.6
            scrollAcceleration = 0.20
            inertiaEnabled = true
            inertiaFriction = 0.935
            inertiaBoost = 0.85
            minInertiaVelocity = 70.0
            stopVelocity = 10.0
            axisLockEnabled = true
            cursorMode = .magicTrackpad
            pointerResolutionDPI = 760.0
            trackpadAcceleration = 1.05
            smallPadFlickBoost = 0.0
            liftAntiJitterEnabled = true
        case .linearRaw:
            scrollEnabled = true
            scrollSpeed = 3.0
            scrollAcceleration = 0.0
            inertiaEnabled = true
            inertiaFriction = 0.945
            inertiaBoost = 1.0
            minInertiaVelocity = 55.0
            stopVelocity = 8.0
            axisLockEnabled = false
            cursorMode = .linear
            pointerResolutionDPI = 680.0
            trackpadAcceleration = 1.0
            smallPadFlickBoost = 0.0
            liftAntiJitterEnabled = false
        }
    }
}

public enum ConfigStore {
    public static var configURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return appSupport
            .appendingPathComponent("ToucanTrackpad", isDirectory: true)
            .appendingPathComponent("config.json", isDirectory: false)
    }

    public static func load() -> TrackpadConfig {
        let url = configURL
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(TrackpadConfig.self, from: data) else {
            return TrackpadConfig()
        }
        return decoded
    }

    public static func save(_ config: TrackpadConfig) {
        let url = configURL
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(config) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

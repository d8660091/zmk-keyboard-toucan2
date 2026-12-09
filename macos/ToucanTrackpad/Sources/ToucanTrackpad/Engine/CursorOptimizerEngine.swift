import Foundation

@MainActor
public final class CursorOptimizerEngine {
    public let driverController: PointerDriverController
    private var lastMoveTime: Double = 0

    public init(driverController: PointerDriverController = PointerDriverController()) {
        self.driverController = driverController
    }

    @discardableResult
    public func applyDriverConfig(_ config: TrackpadConfig) -> String {
        driverController.apply(config: config)
    }

    public func restoreDefaults() {
        driverController.restoreAll()
    }

    public func recordRawPointerDelta(dx: Double, dy: Double, at time: Double) -> Double {
        let dt = lastMoveTime > 0 ? min(max(time - lastMoveTime, 0.004), 0.060) : 0.016
        lastMoveTime = time
        return hypot(dx, dy) / dt
    }
}

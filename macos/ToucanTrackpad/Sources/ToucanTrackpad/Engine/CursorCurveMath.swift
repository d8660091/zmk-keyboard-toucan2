import Foundation

public enum CursorCurveMath {
    /// Applies a smooth positive-only S-curve boost above `threshold` px/s,
    /// leaving low-speed micro-movements completely untouched.
    public static func applyFlickBoost(
        dx: Double,
        dy: Double,
        speed: Double,
        boostAmount: Double,
        threshold: Double = 600.0
    ) -> (dx: Double, dy: Double) {
        guard boostAmount > 0, speed > threshold else {
            return (dx, dy)
        }
        let normalized = min(max((speed - threshold) / 1800.0, 0.0), 1.0)
        let smoothstep = normalized * normalized * (3.0 - 2.0 * normalized)
        let scale = 1.0 + boostAmount * smoothstep
        return (dx * scale, dy * scale)
    }

    /// Detects tiny accidental 1-2 px cursor jitter immediately following an F24 lift-off.
    public static func shouldSuppressLiftJitter(
        dx: Double,
        dy: Double,
        timeSinceTouchUp: Double?,
        maxJitterDelta: Double = 2.0,
        windowSeconds: Double = 0.015
    ) -> Bool {
        guard let dt = timeSinceTouchUp, dt >= 0, dt <= windowSeconds else {
            return false
        }
        return hypot(dx, dy) <= maxJitterDelta
    }
}

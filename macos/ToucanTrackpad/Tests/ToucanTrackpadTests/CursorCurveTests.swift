import XCTest
@testable import ToucanTrackpad

final class CursorCurveTests: XCTestCase {
    func testFlickBoostDoesNotAlterLowMicroSpeeds() {
        let result = CursorCurveMath.applyFlickBoost(
            dx: 1.5,
            dy: -1.0,
            speed: 250.0,
            boostAmount: 0.8,
            threshold: 600.0
        )
        XCTAssertEqual(result.dx, 1.5, accuracy: 1e-6)
        XCTAssertEqual(result.dy, -1.0, accuracy: 1e-6)
    }

    func testFlickBoostSmoothlyRampsAboveThreshold() {
        let mid = CursorCurveMath.applyFlickBoost(
            dx: 10.0,
            dy: 0.0,
            speed: 1500.0,
            boostAmount: 0.8,
            threshold: 600.0
        )
        XCTAssertGreaterThan(mid.dx, 10.0)
        XCTAssertLessThan(mid.dx, 18.0)

        let high = CursorCurveMath.applyFlickBoost(
            dx: 10.0,
            dy: 0.0,
            speed: 3000.0,
            boostAmount: 0.8,
            threshold: 600.0
        )
        XCTAssertEqual(high.dx, 18.0, accuracy: 1e-6)
    }

    func testLiftOffAntiJitterSuppressesTinyDeltasWithin15ms() {
        XCTAssertTrue(
            CursorCurveMath.shouldSuppressLiftJitter(
                dx: 1.0,
                dy: -1.0,
                timeSinceTouchUp: 0.008
            )
        )

        // Larger intentional movement is not suppressed
        XCTAssertFalse(
            CursorCurveMath.shouldSuppressLiftJitter(
                dx: 6.0,
                dy: 0.0,
                timeSinceTouchUp: 0.008
            )
        )

        // Tiny movement after 15 ms window is not suppressed
        XCTAssertFalse(
            CursorCurveMath.shouldSuppressLiftJitter(
                dx: 1.0,
                dy: 0.0,
                timeSinceTouchUp: 0.025
            )
        )
    }
}

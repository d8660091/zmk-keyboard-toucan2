import SwiftUI

@main
struct ToucanTrackpadApp: App {
    @StateObject private var coordinator = TrackpadCoordinator()

    var body: some Scene {
        MenuBarExtra(
            "ToucanTrackpad",
            systemImage: coordinator.config.enabled ? "rectangle.and.hand.point.up.left.filled" : "rectangle.and.hand.point.up.left"
        ) {
            MenuBarView(coordinator: coordinator)
        }
        .menuBarExtraStyle(.window)
    }
}

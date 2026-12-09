import SwiftUI

public struct MenuBarView: View {
    @ObservedObject var coordinator: TrackpadCoordinator
    @State private var selectedTab: InspectorTab = .scroll

    private enum InspectorTab: String, CaseIterable, Identifiable {
        case scroll = "Scroll"
        case cursor = "Cursor"
        var id: String { rawValue }
    }

    public init(coordinator: TrackpadCoordinator) {
        self.coordinator = coordinator
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection

            if !coordinator.hasAccessibilityPermission || !coordinator.hasInputMonitoringPermission {
                permissionBanner
            }

            telemetryCard

            Picker("Tab", selection: $selectedTab) {
                ForEach(InspectorTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if selectedTab == .scroll {
                scrollSettingsView
            } else {
                cursorSettingsView
            }

            Divider()
            footerSection
        }
        .padding(14)
        .frame(width: 344)
    }

    // MARK: - Sections

    private var headerSection: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("ToucanTrackpad")
                    .font(.headline)
                HStack(spacing: 6) {
                    Circle()
                        .fill(coordinator.connectedDevices.isEmpty ? Color.orange : Color.green)
                        .frame(width: 7, height: 7)
                    Text(
                        coordinator.connectedDevices.isEmpty
                            ? "Searching for \(coordinator.config.deviceNameMatch)..."
                            : "\(coordinator.connectedDevices.first?.productName ?? "Toucan") connected"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
            }

            Spacer()

            Toggle("", isOn: $coordinator.config.enabled)
                .toggleStyle(.switch)
                .labelsHidden()
        }
    }

    private var permissionBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Permissions Required")
                .font(.caption.bold())
                .foregroundStyle(.orange)
            Text("Grant Accessibility & Input Monitoring so ToucanTrackpad can read F24 touch signals and emit smooth inertial scrolls.")
                .font(.caption2)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                if !coordinator.hasAccessibilityPermission {
                    Button("Accessibility") {
                        PermissionsHelper.openAccessibilitySettings()
                    }
                    .controlSize(.small)
                }
                if !coordinator.hasInputMonitoringPermission {
                    Button("Input Monitoring") {
                        PermissionsHelper.openInputMonitoringSettings()
                    }
                    .controlSize(.small)
                }
                Spacer()
                Button("Request") {
                    coordinator.requestPermissionsAndStart()
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(9)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
    }

    private var telemetryCard: some View {
        HStack(spacing: 10) {
            HStack(spacing: 5) {
                Circle()
                    .fill(coordinator.isTouching ? Color.accentColor : Color.secondary.opacity(0.35))
                    .frame(width: 8, height: 8)
                Text(coordinator.isTouching ? "Touch" : coordinator.scrollState.rawValue)
                    .font(.caption.monospacedDigit())
            }

            Spacer()

            Text(coordinator.f24SignalDetected ? "F24 Hybrid" : "Timeout Fallback")
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    (coordinator.f24SignalDetected ? Color.green : Color.secondary).opacity(0.15),
                    in: Capsule()
                )
                .foregroundStyle(coordinator.f24SignalDetected ? Color.green : Color.secondary)

            Text("\(Int(coordinator.currentScrollVelocity)) px/s")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 68, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    private var scrollSettingsView: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Toggle("Smooth Scroll Engine", isOn: $coordinator.config.scrollEnabled)
                Spacer()
                Toggle("Inertia", isOn: $coordinator.config.inertiaEnabled)
            }
            .font(.subheadline)

            sliderRow(
                title: "Scroll Speed",
                valueText: String(format: "%.1fx", coordinator.config.scrollSpeed),
                value: $coordinator.config.scrollSpeed,
                range: 0.5...5.0
            )

            sliderRow(
                title: "Scroll Accel",
                valueText: String(format: "%.2f", coordinator.config.scrollAcceleration),
                value: $coordinator.config.scrollAcceleration,
                range: 0.0...1.2
            )

            sliderRow(
                title: "Smoothing",
                valueText: "\(Int(round(coordinator.config.scrollSmoothing * 100)))%",
                value: $coordinator.config.scrollSmoothing,
                range: 0.0...1.0
            )

            sliderRow(
                title: "Inertia Friction",
                valueText: String(format: "%.3f", coordinator.config.inertiaFriction),
                value: $coordinator.config.inertiaFriction,
                range: 0.88...0.985
            )
            .disabled(!coordinator.config.inertiaEnabled)

            sliderRow(
                title: "Flick Boost",
                valueText: String(format: "%.2fx", coordinator.config.inertiaBoost),
                value: $coordinator.config.inertiaBoost,
                range: 0.5...2.0
            )
            .disabled(!coordinator.config.inertiaEnabled)

            HStack {
                Toggle("Axis Lock", isOn: $coordinator.config.axisLockEnabled)
                Spacer()
                Toggle("Stop on Cmd/Ctrl", isOn: $coordinator.config.cancelInertiaOnModifier)
            }
            .font(.caption)

            HStack {
                Toggle("Invert Y", isOn: $coordinator.config.invertScrollY)
                Spacer()
                Toggle("Invert X", isOn: $coordinator.config.invertScrollX)
            }
            .font(.caption)
        }
    }

    private var cursorSettingsView: some View {
        VStack(alignment: .leading, spacing: 9) {
            Picker("Curve", selection: $coordinator.config.cursorMode) {
                ForEach(CursorMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            Text("Driver: \(coordinator.pointerDriverStatus)")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            sliderRow(
                title: "Pointer DPI",
                valueText: "\(Int(coordinator.config.pointerResolutionDPI))",
                value: $coordinator.config.pointerResolutionDPI,
                range: 250...1200
            )
            .disabled(coordinator.config.cursorMode == .systemDefault)

            sliderRow(
                title: "Trackpad Accel",
                valueText: String(format: "%.2f", coordinator.config.trackpadAcceleration),
                value: $coordinator.config.trackpadAcceleration,
                range: 0.3...3.0
            )
            .disabled(coordinator.config.cursorMode != .magicTrackpad)

            sliderRow(
                title: "Small-Pad Flick Boost",
                valueText: String(format: "%.2f", coordinator.config.smallPadFlickBoost),
                value: $coordinator.config.smallPadFlickBoost,
                range: 0.0...1.5
            )

            Toggle("Lift-off Anti-Jitter (15 ms)", isOn: $coordinator.config.liftAntiJitterEnabled)
                .font(.caption)

            HStack {
                Text("HID Name Filter")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Toucan", text: $coordinator.config.deviceNameMatch)
                    .textFieldStyle(.roundedBorder)
                    .font(.caption)
            }
        }
    }

    private var footerSection: some View {
        HStack(spacing: 8) {
            Menu("Presets") {
                ForEach(TrackpadPreset.allCases) { preset in
                    Button(preset.displayName) {
                        coordinator.applyPreset(preset)
                    }
                }
            }
            .controlSize(.small)

            Button("Re-apply Driver") {
                coordinator.reapplyPointerDriver()
            }
            .controlSize(.small)

            Spacer()

            Button("Quit") {
                coordinator.shutdown()
                NSApplication.shared.terminate(nil)
            }
            .controlSize(.small)
        }
    }

    private func sliderRow(
        title: String,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                    .font(.caption)
                Spacer()
                Text(valueText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
                .controlSize(.small)
        }
    }
}

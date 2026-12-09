# ToucanTrackpad (macOS Hybrid Trackpad Engine)

Native Swift menu-bar utility paired with the Toucan2 ZMK firmware (`boards/shields/toucan/toucan.dtsi`) to give the 43mm Azoteq TPS43 trackpad an Apple Magic Trackpad feel on macOS:

- **0 ms Touch/Lift Inertia**: ZMK emits an `F24` HID touch-state signal (`USAGE 0x73`, ignored by macOS WindowServer) alongside `6.7×` finer scroll deltas (`&zip_scroll_scaler 1 4`). Touching the pad while coasting halts momentum instantaneously; lifting after a flick launches a VSync `CADisplayLink` exponential decay loop emitting native continuous `CGEvent` scroll phases (`Began`/`Changed`/`Ended` + `MomentumPhase`).
- **Magic Trackpad Cursor Curve**: Configures the Toucan pointer service directly in `IOHIDEventSystemClient` (`HIDTrackpadAcceleration` + `HIDPointerResolution` DPI), with optional high-speed S-curve flick boost and 15 ms lift-off anti-jitter.
- **Fallback Timeout**: Even before flashing the updated ZMK firmware, the engine gracefully falls back to a 55 ms idle-lift timeout so you can test scrolling immediately.

## Build & Run

```bash
cd macos/ToucanTrackpad
./scripts/build-app.sh
open build/ToucanTrackpad.app
```

## Permissions & Mos

1. When launched, click the menu-bar trackpad icon and grant **Accessibility** and **Input Monitoring** in System Settings -> Privacy & Security.
2. **Disable or quit Mos** (at least for the Toucan device) so Mos does not double-process or conflict with the `CGEventTap`.
3. Flash the updated ZMK firmware built from `boards/shields/toucan/toucan.dtsi` so the status badge switches from **Timeout Fallback** to **F24 Hybrid**.

## Tuning Tips

- **Magic Trackpad (default)**: Balanced speed, `0.952` friction, and native `HIDTrackpadAcceleration`.
- **Snappy 43mm**: Higher acceleration + `0.45` small-pad flick boost for crossing wide monitors in a single swipe on a 43mm surface.
- **Precision Coding**: Higher DPI (`760`) and tighter friction (`0.935`) for fine line-by-line control.
- **Linear Raw**: Zero pointer acceleration (`HIDMouseAcceleration = -1.0`) while keeping smooth inertial scrolling.

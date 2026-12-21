# MadoWari

MadoWari is a macOS 26+ menu bar app for personal window management. Users build
independent layouts for each monitor, snap windows into zones by dragging, and
resize shared zone boundaries by resizing a snapped window.

## Read first

- [README.md](README.md) for installation and ordinary use.
- [docs/HANDOFF.md](docs/HANDOFF.md) before choosing work or running a live trial.
  It records the latest verification, open issues, and next tasks.
- [docs/design.md](docs/design.md) before changing layouts, window operations,
  monitor matching, persistence, or signing. See the feature table for scope.

## Build and checks

Use SwiftPM on macOS. The project was verified with Swift 6.4.4 and Xcode 27.3.

```sh
swift run LayoutCoreChecks
swift run -c release LayoutCoreChecks
swift build -c release
swift run MadoWari --probe-displays
swift run MadoWari --probe-windows
swift run MadoWari --render-settings .build/settings-preview
```

The probes need a logged-in GUI session to see actual displays and windows.
The settings renderer is debug-only and uses mock displays.

For an explicitly authorized GUI trial, quit from the app's menu first,
then run `./scripts/build-app.sh` and `open build/MadoWari.app`.
The script normally needs exactly one valid Apple Development signing identity.
`--ad-hoc` explicitly selects ad hoc signing and may require a new AX grant.

## Source map

- `Sources/LayoutCore/` handles the layout tree, geometry, presets, and split editing.
- `Sources/MadoWariCore/` handles the config, monitor matching, draft history,
  drag and refit decisions, AX convergence, and timeout policies.
- `Sources/MadoWari/` handles AppKit events, the overlay and menu, SwiftUI settings,
  display and WindowServer discovery, Accessibility calls, and logging.
- `Sources/LayoutCoreChecks/main.swift` contains executable regression checks
  and simulated windows. Add new cases with `checks.run`.
- `scripts/` contains the bundle metadata and signing script.

## Hard rules

- Defaults and behavior must not depend on a monitor's name, vendor, or model.
  Use monitor identity only to match a connected monitor to its saved settings.
  Do not name particular monitors in code or docs.
- Use public Apple APIs only. No private APIs, `CGEventTap`, network access,
  external libraries, or window titles in files, logs, and diagnostic output.
- Keep AX window and app operations on the serial Accessibility operation queue.
  Trust checks use a separate serial queue. Never call AX on the main thread.
- Before every frame write, recheck cancellation, Accessibility permission,
  left-button release, and the operation deadline. Keep optional AX adjustments
  best effort and preserve safe matching for ambiguous windows.
- Keep the bundle ID `local.madowari.app`. The Accessibility grant depends on
  stable app identity and signing.
- Treat `build/MadoWari.app` as the user's running app. Agents may launch, stop,
  or replace it, or move the user's windows, only when explicitly asked.
- Keep personal data, raw logs, local configs, signing details, and local draft
  and review copies out of the public repository.

## Completion and Git

- Pass `LayoutCoreChecks` in debug and release and build in release without warnings.
- Check new behavior and update `docs/HANDOFF.md` with results and open issues.
- Work on a `feat/...` or `fix/...` branch. The first import is the only direct commit
  to `main`. Commits and pushes need the user's go-ahead. The user merges.

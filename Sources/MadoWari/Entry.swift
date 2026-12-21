import AppKit
import MadoWariCore

@main enum Entry {
    @MainActor static func main() {
        if let index = CommandLine.arguments.firstIndex(of: "--render-settings") {
            #if DEBUG
            guard CommandLine.arguments.indices.contains(index + 1) else {
                print("Usage: MadoWari --render-settings <directory>")
                exit(2)
            }
            do {
                try renderSettings(to: URL(fileURLWithPath: CommandLine.arguments[index + 1], isDirectory: true))
                exit(0)
            } catch {
                print("Could not render settings: \(error)")
                exit(1)
            }
            #else
            print("--render-settings requires a debug build")
            exit(2)
            #endif
        }

        if CommandLine.arguments.contains("--probe-windows") {
            exit(probeWindows())
        }

        if CommandLine.arguments.contains("--probe-displays") {
            exit(probeDisplays())
        }

        let app = NSApplication.shared
        let controller = AppController()
        app.delegate = controller
        withExtendedLifetime(controller) { app.run() }
    }

    @MainActor private static func probeDisplays() -> Int32 {
        let displays = displaysForProbe()
        print("Displays: \(displays.count) (layout frames in top-left desktop points; NSScreen frames in bottom-left AppKit points)")
        let spaces = displays.isEmpty ? "unavailable" : String(NSScreen.screensHaveSeparateSpaces)
        print("NSScreen.screensHaveSeparateSpaces=\(spaces)")
        print("CGWindowLevelKey.mainMenuWindow=\(CGWindowLevelForKey(.mainMenuWindow))")
        for display in displays {
            print(display.description)
            print(display.appKitDescription)
        }
        return displays.isEmpty ? 1 : 0
    }

    @MainActor private static func displaysForProbe() -> [Display] {
        // Do not initialize AppKit or query NSScreen in a session without a display server.
        var count: UInt32 = 0
        let status = CGGetActiveDisplayList(0, nil, &count)
        if status != .success { print("CGGetActiveDisplayList error: \(status.rawValue)") }
        guard status == .success, count > 0 else { return [] }

        if CommandLine.arguments.contains("--with-appkit") {
            let accessory = NSApplication.shared.setActivationPolicy(.accessory)
            print("NSApplication.shared initialized; accessory policy set=\(accessory)")
        }
        return Display.enumerate()
    }

    @MainActor private static func probeWindows() -> Int32 {
        let windows = WindowServer.windowInfo(excludeDesktop: false)
        let selectionWindows = WindowServer.windows()
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var ownerLabels: [pid_t: String] = [:]
        func ownerLabel(_ window: DesktopWindow, fallback: String? = nil) -> String {
            let pid = window.identity.pid
            if let label = ownerLabels[pid] { return label }
            let label = WindowServer.ownerLabel(for: pid, fallback: fallback)
            ownerLabels[pid] = label
            return label
        }

        print("Windows: \(windows.count) (front to back; frames in top-left desktop points)")
        for info in windows {
            let window = info.window
            print("window=\(window.identity.number) owner=\(ownerLabel(window, fallback: info.ownerName).debugDescription) layer=\(window.layer) alpha=\(info.alpha) frame=\(describe(window.frame))")
        }

        let displays = displaysForProbe()
        print("Zone centres: \(displays.count) displays")
        for display in displays {
            for (index, zone) in display.zones.enumerated() {
                let point = CGPoint(x: zone.rect.midX, y: zone.rect.midY)
                let result: String
                if let window = DragDecision.target(at: point, frontToBack: selectionWindows, ownPID: ownPID) {
                    result = "chosen window=\(window.identity.number) owner=\(ownerLabel(window).debugDescription)"
                } else {
                    result = "no window"
                }
                print("display=\(display.identity.name.debugDescription) zone=\(index + 1) centre=(\(point.x),\(point.y)): \(result)")
            }
        }
        return displays.isEmpty ? 1 : 0
    }
}

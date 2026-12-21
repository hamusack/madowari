import AppKit
import CoreGraphics
import Darwin
import Foundation
import MadoWariCore

enum WindowServer {
    struct WindowInfo {
        let window: DesktopWindow
        let alpha: Double
        let ownerName: String?

        var selectableWindow: DesktopWindow? { alpha > 0 ? window : nil }
    }

    static func windowInfo(excludeDesktop: Bool) -> [WindowInfo] {
        var options: CGWindowListOption = [.optionOnScreenOnly]
        if excludeDesktop { options.insert(.excludeDesktopElements) }
        let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]]
        return (list ?? []).compactMap { info in
            guard let number = info[kCGWindowNumber as String] as? UInt32,
                  let pid = info[kCGWindowOwnerPID as String] as? Int32,
                  let layer = info[kCGWindowLayer as String] as? Int,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return nil }
            let window = DesktopWindow(identity: .init(number: number, pid: pid), layer: layer, frame: frame)
            return WindowInfo(window: window, alpha: info[kCGWindowAlpha as String] as? Double ?? 1,
                              ownerName: info[kCGWindowOwnerName as String] as? String)
        }
    }

    static func windows() -> [DesktopWindow] {
        windowInfo(excludeDesktop: true).compactMap(\.selectableWindow)
    }

    static func allOnScreenWindows() -> [DesktopWindow] {
        windowInfo(excludeDesktop: true).map(\.window)
    }

    @MainActor static func menuBarFrames() -> [CGRect] {
        let menuLevel = Int(CGWindowLevelForKey(.mainMenuWindow))
        return windowInfo(excludeDesktop: false).compactMap { info in
            guard info.window.layer == menuLevel, info.alpha > 0 else { return nil }
            let owner = info.ownerName ?? ownerLabel(for: info.window.identity.pid)
            let normalized = owner.replacingOccurrences(of: " ", with: "").lowercased()
            guard normalized == "windowserver" || normalized == "com.apple.windowserver" else { return nil }
            return info.window.frame
        }
    }

    @MainActor static func ownerLabel(for pid: pid_t, fallback: String? = nil) -> String {
        let app = NSRunningApplication(processIdentifier: pid)
        if let label = app?.bundleIdentifier ?? fallback { return label }

        var name = [UInt8](repeating: 0, count: 1024)
        let length = name.withUnsafeMutableBytes { proc_name(pid, $0.baseAddress, UInt32($0.count)) }
        if length > 0 { return String(decoding: name.prefix(while: { $0 != 0 }), as: UTF8.self) }
        return app?.localizedName ?? "unknown"
    }

    static func frame(of identity: DesktopWindow.Identity) -> CGRect? {
        windows().first { $0.identity == identity && $0.layer == 0 }?.frame
    }

    static func settledFrame(of identity: DesktopWindow.Identity, releasedAt: TimeInterval,
                             cancellation: DragCancellation, ticket: UInt64,
                             then: @escaping @MainActor @Sendable (CGRect?) -> Void) {
        Task.detached(priority: .userInitiated) {
            var settlement = DropFrameSettlement(releasedAt: releasedAt)
            while cancellation.includes(ticket) {
                guard ProcessInfo.processInfo.systemUptime <= settlement.deadline else {
                    await then(nil)
                    return
                }
                let sample = frame(of: identity)
                switch settlement.observing(sample, at: ProcessInfo.processInfo.systemUptime) {
                case let .settled(frame):
                    await then(frame)
                    return
                case .expired:
                    await then(nil)
                    return
                case let .waiting(next):
                    settlement = next
                    try? await Task.sleep(for: .milliseconds(20))
                }
            }
        }
    }
}

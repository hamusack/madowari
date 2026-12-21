import AppKit
import LayoutCore

@MainActor final class ZoneOverlay: NSView {
    private var rects: [CGRect] = []
    private var selected: Int?
    private lazy var panel: NSPanel = {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = self
        return panel
    }()

    override var isFlipped: Bool { true }

    func show(_ display: Display, point: CGPoint) {
        let zones = display.zones
        rects = zones.map { $0.rect.offsetBy(dx: -display.visible.minX, dy: -display.visible.minY) }
        selected = display.zoneIndex(at: point, in: zones)
        let frame = DisplayCoordinates.appKit(fromAX: display.visible, primaryHeight: display.primaryHeight)
        if panel.frame != frame { panel.setFrame(frame, display: false) }
        needsDisplay = true
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    func hide() { panel.orderOut(nil) }

    override func draw(_ dirtyRect: NSRect) {
        for (index, rect) in rects.enumerated() {
            let fill = index == selected ? NSColor.systemBlue.withAlphaComponent(0.29) : NSColor.black.withAlphaComponent(0.12)
            let path = NSBezierPath(rect: rect.insetBy(dx: 2, dy: 2))
            fill.setFill()
            path.fill()
            NSColor.white.withAlphaComponent(0.8).setStroke()
            path.lineWidth = 2
            path.stroke()
        }
    }
}

final class AppLog: Sendable {
    let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/MadoWari")
    private let queue = DispatchQueue(label: "local.madowari.log")
    private let limit: UInt64 = 512 * 1024

    func write(_ message: String) {
        let time = Date()
        queue.async { self.append(message, at: time) }
    }

    private func append(_ message: String, at time: Date) {
        let files = FileManager.default
        let current = folder.appendingPathComponent("madowari.log")
        let previous = folder.appendingPathComponent("madowari.previous.log")
        let bytes = Data("\(time.ISO8601Format()) \(message)\n".utf8.suffix(Int(limit)))
        do {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            if files.fileExists(atPath: current.path) {
                let size = try files.attributesOfItem(atPath: current.path)[.size] as? NSNumber
                if (size?.uint64Value ?? 0) + UInt64(bytes.count) > limit {
                    if files.fileExists(atPath: previous.path) { try files.removeItem(at: previous) }
                    try files.moveItem(at: current, to: previous)
                }
            }
            if !files.fileExists(atPath: current.path) { try Data().write(to: current) }
            let handle = try FileHandle(forWritingTo: current)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: bytes)
        } catch {
            let message = Data("MadoWari: could not write log (\((error as NSError).code))\n".utf8)
            try? FileHandle.standardError.write(contentsOf: message)
        }
    }
}

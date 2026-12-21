import Foundation
import CoreGraphics
import LayoutCore

public enum DisplayLayout: String {
    case ultrawide, portrait, full

    public init(width: Int, height: Int) {
        guard width > 0, height > 0 else {
            self = .full
            return
        }
        if height > width {
            self = .portrait
        } else if width / 2 >= height {
            self = .ultrawide
        } else {
            self = .full
        }
    }

    public func layout() throws -> Layout {
        switch self {
        case .ultrawide: return try LayoutPreset.fiveZones.makeLayout()
        case .portrait: return try LayoutPreset.twoRows.makeLayout()
        case .full: return try LayoutPreset.grid(columnWidths: [1], rowCounts: [1])
        }
    }
}

public enum DisplayWorkArea {
    /// All frames use top-left desktop coordinates.
    public static func excludingMenuBar(from visible: CGRect, on display: CGRect,
                                        menuBars: [CGRect]) -> CGRect {
        let top = menuBars.filter { bar in
            abs(bar.minY - display.minY) <= 1 && bar.minX <= display.minX + 1
                && bar.maxX >= display.maxX - 1 && bar.height > 0 && bar.height < display.height
        }.map(\.maxY).max()
        guard let top, top > visible.minY, top < visible.maxY else { return visible }
        return CGRect(x: visible.minX, y: top, width: visible.width, height: visible.maxY - top)
    }
}

public struct DragMotion: Sendable {
    private let initial: CGRect
    private var resized = false
    private var moved = false

    public init(initial: CGRect) { self.initial = initial }

    public var isMove: Bool { moved && !resized }
    public var didResize: Bool { resized }

    public func observing(_ frame: CGRect) -> Self {
        var next = self
        next.resized = resized || frame.size != initial.size
        next.moved = moved || frame.origin != initial.origin
        return next
    }
}

public struct SnapSizeRecovery: Sendable {
    private let original: CGSize
    private let beforeWrite: CGSize
    private let requested: CGSize

    public init(original: CGSize, beforeWrite: CGSize, requested: CGSize) {
        self.original = original
        self.beforeWrite = beforeWrite
        self.requested = requested
    }

    public func originalSize(startingAt size: CGSize, didResize: Bool,
                             sizeWriteSucceeded: Bool, immediateRegrab: Bool) -> CGSize? {
        guard sizeWriteSucceeded, !didResize else { return nil }
        // An immediate re-grab can see an app-clamped size before AX ever reads it back.
        guard immediateRegrab || size == beforeWrite || size == requested else { return nil }
        return original
    }
}

public struct DesktopWindow: Equatable, Sendable {
    public struct Identity: Hashable, Sendable {
        public let number: UInt32
        public let pid: Int32

        public init(number: UInt32, pid: Int32) {
            self.number = number
            self.pid = pid
        }
    }

    public let identity: Identity
    public let layer: Int
    public let frame: CGRect

    public init(identity: Identity, layer: Int, frame: CGRect) {
        self.identity = identity
        self.layer = layer
        self.frame = frame
    }
}

public enum DragDecision {
    public enum Release: Equatable {
        case none
        case snap(target: CGRect, originalSize: CGSize)
        case restore(target: CGRect)
    }

    public static func target(at point: CGPoint, frontToBack: [DesktopWindow], ownPID: Int32,
                              writing: Set<DesktopWindow.Identity> = []) -> DesktopWindow? {
        guard let window = frontToBack.first(where: {
            $0.layer == 0 && $0.identity.pid != ownPID && $0.frame.contains(point)
        }), !writing.contains(window.identity) else { return nil }
        return window
    }

    public static func release(motion: DragMotion, frame: CGRect, point: CGPoint, zone: CGRect?,
                               originalSize: CGSize?, enabled: Bool, option: Bool) -> Release {
        guard enabled, !option, motion.isMove else { return .none }
        if let zone { return .snap(target: zone, originalSize: originalSize ?? frame.size) }
        guard let size = originalSize, size != frame.size,
              frame.width > 1, size.width > 1, size.height > 1 else { return .none }
        // Use the drop frame to retain the horizontal grab fraction and a top-edge offset.
        let x = ((point.x - frame.minX) / frame.width * size.width).rounded()
        let y = (point.y - frame.minY).rounded()
        return .restore(target: CGRect(x: (point.x - min(max(x, 1), size.width - 1)).rounded(),
                                       y: (point.y - min(max(y, 1), min(22, size.height - 1))).rounded(),
                                       width: size.width, height: size.height))
    }
}

public enum AXFrameMatch: Equatable {
    case missing
    case unique(Int)
    case ambiguous

    public static func resolve(_ frames: [CGRect?], current: CGRect) -> Self {
        var match: Int?
        for (index, frame) in frames.enumerated() where frame == current {
            if match != nil { return .ambiguous }
            match = index
        }
        return match.map(Self.unique) ?? .missing
    }
}

public struct DropFrameSettlement<Frame: Equatable & Sendable>: Sendable {
    public enum Progress {
        case waiting(DropFrameSettlement)
        case settled(Frame)
        case expired
    }

    public let deadline: TimeInterval
    private var previous: Frame?

    public init(releasedAt: TimeInterval) { deadline = releasedAt + 0.2 }

    public func observing(_ frame: Frame?, at time: TimeInterval) -> Progress {
        guard time <= deadline else { return .expired }
        if let frame, frame == previous { return .settled(frame) }
        var next = self
        next.previous = frame
        return .waiting(next)
    }
}

public struct DragSequence: Sendable {
    public let generation: UInt64

    public init() { generation = 0 }
    private init(generation: UInt64) { self.generation = generation }

    public func advanced() -> Self { Self(generation: generation &+ 1) }
    public func includes(_ ticket: UInt64) -> Bool { generation == ticket }
}

public struct DisplaySettle {
    private var deadline: TimeInterval = 0
    private var sleeping = false
    private var configuring = false

    public init() {}

    public enum Change: Sendable {
        case configurationBegan, configurationEnded, parameters, sleep, wake
    }

    public mutating func record(_ change: Change, at now: TimeInterval) {
        switch change {
        case .configurationBegan: configuring = true
        case .configurationEnded: configuring = false
        case .sleep: sleeping = true
        case .wake:
            sleeping = false
            configuring = false
        case .parameters: break
        }
        deadline = now + 1.5
    }

    public func isPaused(at now: TimeInterval) -> Bool {
        sleeping || configuring || now < deadline
    }
}

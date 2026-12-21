import LayoutCore

public struct LayoutDraft {
    public let saved: Layout
    private var history: LayoutHistory
    private var preview: Layout?

    public init(_ saved: Layout) {
        self.saved = saved
        history = LayoutHistory(saved)
    }

    public var current: Layout { preview ?? history.current }
    public var boundaryStart: Layout { history.current }
    public var isDirty: Bool { current != saved }
    public var canUndo: Bool { preview == nil && history.canUndo }
    public var canRedo: Bool { preview == nil && history.canRedo }

    public mutating func edit(_ layout: Layout) { history.record(layout) }
    public mutating func previewBoundary(_ layout: Layout) { preview = layout }
    public mutating func finishBoundary() {
        if let preview { history.record(preview) }
        preview = nil
    }
    public mutating func undo() { if canUndo { history.undo() } }
    public mutating func redo() { if canRedo { history.redo() } }
    public mutating func discard() { self = LayoutDraft(saved) }
}

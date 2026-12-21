import Foundation

public enum Axis: String, Codable, Sendable {
    case columns, rows

    func length(of rect: CGRect) -> CGFloat {
        self == .columns ? rect.size.width : rect.size.height
    }
}

public enum LayoutError: Error, Equatable, Sendable {
    case invalidSplit
    case duplicateZone(UUID)
    case unknownZone(UUID)
    case notAdjacentSiblings
    case invalidBoundary
    case noSplitOnAxis
    case invalidSize
    case belowMinimum(UUID)
    case invalidPreset
}

public struct Layout: Codable, Equatable, Sendable {
    public indirect enum Node: Codable, Equatable, Sendable {
        case zone(UUID)
        case split(axis: Axis, children: [Node], ratios: [Double])

        // Decode the representation first so validation traverses the tree once.
        private indirect enum Representation: Decodable {
            case zone(UUID)
            case split(axis: Axis, children: [Representation], ratios: [Double])

            var node: Node {
                switch self {
                case let .zone(id): return .zone(id)
                case let .split(axis, children, ratios):
                    return .split(axis: axis, children: children.map(\.node), ratios: ratios)
                }
            }
        }

        public init(from decoder: Decoder) throws {
            let node = try Representation(from: decoder).node
            var ids = Set<UUID>()
            try node.validate(ids: &ids)
            self = node
        }

        fileprivate func validate(ids: inout Set<UUID>) throws {
            switch self {
            case let .zone(id):
                guard ids.insert(id).inserted else { throw LayoutError.duplicateZone(id) }
            case let .split(_, children, ratios):
                guard children.count >= 2, children.count == ratios.count,
                      ratios.allSatisfy({ $0 > 0 && $0 <= 1 }),
                      abs(ratios.reduce(0, +) - 1) <= 1e-12 else {
                    throw LayoutError.invalidSplit
                }
                for child in children { try child.validate(ids: &ids) }
            }
        }
    }

    public let root: Node

    public init(root: Node) throws {
        var ids = Set<UUID>()
        try root.validate(ids: &ids)
        self.root = root
    }

    public init(zoneID: UUID = UUID()) {
        root = .zone(zoneID)
    }

    private enum CodingKeys: String, CodingKey { case root }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        root = try container.decode(Node.self, forKey: .root)
    }
}

public struct LayoutHistory: Equatable, Sendable {
    public private(set) var current: Layout
    private var past: [Layout] = []
    private var future: [Layout] = []

    public init(_ layout: Layout) { current = layout }
    public var canUndo: Bool { !past.isEmpty }
    public var canRedo: Bool { !future.isEmpty }

    public mutating func record(_ layout: Layout) {
        guard layout != current else { return }
        past.append(current)
        current = layout
        future.removeAll()
    }

    @discardableResult
    public mutating func undo() -> Bool {
        guard let previous = past.popLast() else { return false }
        future.append(current)
        current = previous
        return true
    }

    @discardableResult
    public mutating func redo() -> Bool {
        guard let next = future.popLast() else { return false }
        past.append(current)
        current = next
        return true
    }
}

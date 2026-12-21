import Foundation
import CoreGraphics

public enum ZoneSize: Sendable {
    /// 0 to 100 percent of the nearest split on the requested axis.
    case percent(Double)
    case points(CGFloat)
}

public struct LayoutEditor: Sendable {
    private enum Edge: CaseIterable {
        case left, right, top, bottom

        var axis: Axis {
            switch self {
            case .left, .right: .columns
            case .top, .bottom: .rows
            }
        }
        var isLeading: Bool { self == .left || self == .top }

        func coordinate(in frame: CGRect) -> CGFloat {
            switch self {
            case .left: frame.minX
            case .right: frame.maxX
            case .top: frame.minY
            case .bottom: frame.maxY
            }
        }
    }

    public struct Boundary: Identifiable, Sendable {
        public struct ID: Hashable, Sendable {
            public let path: [Int]
            public let index: Int
        }
        public let id: ID
        public let axis: Axis
        public let parent: CGRect
        public let position: Double
    }

    public let area: CGRect
    public let minimum: CGSize

    public init(area: CGRect, minimum: CGSize = CGSize(width: 240, height: 160)) {
        self.area = area
        self.minimum = minimum
    }

    public func split(_ layout: Layout, zone id: UUID, axis: Axis, firstRatio: Double = 0.5,
                      newZoneID: UUID = UUID()) throws -> Layout {
        let path = try zonePath(id, in: layout)
        guard firstRatio.isFinite, (0...1).contains(firstRatio) else {
            throw LayoutError.invalidSplit
        }
        let newZone = Layout.Node.zone(newZoneID)
        if let index = path.last {
            let parentPath = Array(path.dropLast())
            let (parent, _) = try node(in: layout, at: parentPath)
            if case let .split(parentAxis, siblings, shares) = parent, parentAxis == axis {
                var children = siblings
                var ratios = shares
                children.insert(newZone, at: index + 1)
                let first = shares[index] * firstRatio
                ratios.replaceSubrange(index...index, with: [first, shares[index] - first])
                return try replace(in: layout, at: parentPath,
                                   with: .split(axis: axis, children: children, ratios: ratios))
            }
        }
        return try replace(in: layout, at: path,
                           with: .split(axis: axis, children: [.zone(id), newZone],
                                        ratios: [firstRatio, 1 - firstRatio]))
    }

    /// Keeps the selected zone's ID and removes its adjacent leaf sibling.
    public func merge(_ layout: Layout, zone id: UUID, with neighbor: UUID) throws -> Layout {
        let path = try zonePath(id, in: layout)
        let other = try zonePath(neighbor, in: layout)
        let parentPath = Array(path.dropLast())
        guard let index = path.last, let adjacent = other.last,
              other.dropLast().elementsEqual(parentPath), abs(index - adjacent) == 1,
              case let .split(axis, siblings, shares) = try node(in: layout, at: parentPath).0 else {
            throw LayoutError.notAdjacentSiblings
        }
        if siblings.count == 2 {
            return try replace(in: layout, at: parentPath, with: .zone(id))
        }
        var children = siblings
        var ratios = shares
        ratios[index] += ratios[adjacent]
        children.remove(at: adjacent)
        ratios.remove(at: adjacent)
        return try replace(in: layout, at: parentPath,
                           with: .split(axis: axis, children: children, ratios: ratios))
    }

    /// The path indexes child splits from the root. The boundary follows child `index`.
    /// Position and snap tolerance are fractions of the split's full width or height.
    public func moveBoundary(_ layout: Layout, splitPath: [Int] = [], after index: Int,
                             to position: Double, snapTolerance: Double = 0.02) throws -> Layout {
        try moveBoundary(layout, splitPath: splitPath, after: index, to: position,
                         snapTolerance: snapTolerance, minimumReference: layout)
    }

    private func moveBoundary(_ layout: Layout, splitPath: [Int], after index: Int,
                              to position: Double, snapTolerance: Double, minimumReference: Layout) throws -> Layout {
        let (split, _) = try node(in: layout, at: splitPath)
        guard case let .split(_, _, ratios) = split, index >= 0, index < ratios.count - 1,
              position.isFinite, snapTolerance.isFinite, snapTolerance >= 0 else {
            throw LayoutError.invalidBoundary
        }
        let total = ratios.reduce(0, +)
        let start = ratios.prefix(index).reduce(0, +) / total
        let end = ratios.prefix(index + 2).reduce(0, +) / total
        guard (start...end).contains(position) else { throw LayoutError.invalidBoundary }
        let marks = [0.25, 1.0 / 3, 0.5, 2.0 / 3, 0.75].filter { $0 > start && $0 < end }
        if let mark = marks.min(by: { abs($0 - position) < abs($1 - position) }),
           abs(mark - position) <= snapTolerance {
            do {
                return try resizePair(in: layout, path: splitPath, index: index,
                                      firstShare: (mark - start) * total, minimumReference: minimumReference)
            } catch LayoutError.belowMinimum(_) {
                // Keep a valid drag position when the nearby snap would make a zone too small.
            }
        }
        return try resizePair(in: layout, path: splitPath, index: index,
                              firstShare: (position - start) * total, minimumReference: minimumReference)
    }

    /// Resizes against the next sibling, or the preceding sibling at the end of a split.
    /// A whole-point size targets the displayed frame on this editor's area.
    public func setSize(_ layout: Layout, zone id: UUID, axis: Axis, size: ZoneSize) throws -> Layout {
        var path = try zonePath(id, in: layout)
        while let childIndex = path.popLast() {
            let (parent, rect) = try node(in: layout, at: path)
            guard case let .split(parentAxis, children, ratios) = parent, parentAxis == axis else { continue }
            let length = axis.length(of: rect)
            let last = childIndex == ratios.count - 1
            let index = last ? childIndex - 1 : childIndex
            if case let .points(value) = size, value.isFinite, value > 0, value == value.rounded() {
                let neighbor = last ? index : index + 1
                var lengths = axis.slices(rect, ratios: ratios).map { axis.length(of: $0) }
                let pairLength = lengths[childIndex] + lengths[neighbor]
                guard length.isFinite, length > 0, value <= pairLength else {
                    throw LayoutError.invalidSize
                }
                if lengths[childIndex] == value {
                    return try replace(in: layout, at: path, with: parent)
                }
                lengths[neighbor] = pairLength - value
                lengths[childIndex] = value

                // Keep collapsed children positive while giving them less than half a point in total.
                let weights = zip(lengths, ratios).map { points, ratio in
                    points > 0 ? Double(points) : ratio * 0.25
                }
                let total = weights.reduce(0, +)
                let shares = weights.map { max($0 / total, Double.leastNonzeroMagnitude) }
                let displayed = axis.slices(rect, ratios: shares).map { axis.length(of: $0) }
                guard displayed == lengths else { throw LayoutError.invalidSize }
                return try replace(in: layout, at: path,
                                   with: .split(axis: axis, children: children, ratios: shares))
            }
            let fraction: Double
            switch size {
            case let .percent(value): fraction = value / 100
            case let .points(value): fraction = Double(value / length)
            }
            guard fraction.isFinite, (0...1).contains(fraction) else { throw LayoutError.invalidSize }
            let share = fraction * ratios.reduce(0, +)
            let pairShare = ratios[index] + ratios[index + 1]
            guard share <= pairShare + 1e-12 else { throw LayoutError.invalidSize }
            return try resizePair(in: layout, path: path, index: index,
                                  firstShare: last ? pairShare - share : share)
        }
        throw LayoutError.noSplitOnAxis
    }

    public func equalizeSiblings(_ layout: Layout, of zone: UUID) throws -> Layout {
        let path = try zonePath(zone, in: layout)
        let parentPath = Array(path.dropLast())
        guard !path.isEmpty,
              case let .split(axis, children, _) = try node(in: layout, at: parentPath).0 else {
            throw LayoutError.notAdjacentSiblings
        }
        let ratios = Array(repeating: 1.0 / Double(children.count), count: children.count)
        return try replace(in: layout, at: parentPath,
                           with: .split(axis: axis, children: children, ratios: ratios))
    }

    public func boundaries(in layout: Layout) -> [Boundary] {
        var result: [Boundary] = []
        func walk(_ node: Layout.Node, rect: CGRect, path: [Int]) {
            guard case let .split(axis, children, ratios) = node else { return }
            let total = ratios.reduce(0, +)
            var share = 0.0
            for index in ratios.indices.dropLast() {
                share += ratios[index]
                result.append(Boundary(id: .init(path: path, index: index), axis: axis,
                                       parent: rect, position: share / total))
            }
            let frames = axis.slices(rect, ratios: ratios)
            for index in children.indices {
                walk(children[index], rect: frames[index], path: path + [index])
            }
        }
        walk(layout.root, rect: area.roundedEdges, path: [])
        return result
    }

    public func adjacentZones(_ layout: Layout, to zone: UUID) -> [UUID] {
        guard let path = try? zonePath(zone, in: layout), let index = path.last,
              let (parent, _) = try? node(in: layout, at: Array(path.dropLast())),
              case let .split(_, children, _) = parent else { return [] }
        return [index - 1, index + 1].compactMap { neighbor in
            guard children.indices.contains(neighbor), case let .zone(id) = children[neighbor] else { return nil }
            return id
        }
    }

    public func moveBoundaryClamped(_ layout: Layout, boundary: Boundary, to position: Double,
                                    snapTolerance: Double = 0.02) -> Layout {
        moveBoundaryClamped(layout, boundary: boundary, to: position,
                            snapTolerance: snapTolerance, minimumReference: layout)
    }

    private func moveBoundaryClamped(_ layout: Layout, boundary: Boundary, to position: Double,
                                     snapTolerance: Double, minimumReference: Layout) -> Layout {
        guard position.isFinite,
              let (split, _) = try? node(in: layout, at: boundary.id.path),
              case let .split(_, _, ratios) = split else { return layout }
        let index = boundary.id.index
        guard index >= 0, index + 1 < ratios.count else { return layout }
        let total = ratios.reduce(0, +)
        let lower = ratios.prefix(index).reduce(0, +) / total
        let upper = ratios.prefix(index + 2).reduce(0, +) / total
        let target = min(max(position, lower), upper)
        if let moved = try? moveBoundary(layout, splitPath: boundary.id.path, after: index,
                                         to: target, snapTolerance: snapTolerance, minimumReference: minimumReference) {
            return moved
        }
        // For a fixed adjacent pair, shrinking farther in one direction cannot recover its minimum.
        var allowed = ratios.prefix(index + 1).reduce(0, +) / total
        var blocked = target
        var best = layout
        for _ in 0..<32 {
            let middle = (allowed + blocked) / 2
            if let moved = try? moveBoundary(layout, splitPath: boundary.id.path, after: index,
                                             to: middle, snapTolerance: 0, minimumReference: minimumReference) {
                allowed = middle
                best = moved
            } else {
                blocked = middle
            }
        }
        return best
    }

    public func resizeZone(_ layout: Layout, zone: UUID, from start: CGRect, to end: CGRect) -> Layout {
        guard start.hasFiniteEdges, end.hasFiniteEdges, let zonePath = try? zonePath(zone, in: layout) else {
            return layout
        }
        var adjusted = layout
        for edge in Edge.allCases where edge.coordinate(in: start) != edge.coordinate(in: end) {
            var path = zonePath
            while let child = path.popLast() {
                guard let (node, rect) = try? node(in: adjusted, at: path),
                      case let .split(axis, children, ratios) = node, axis == edge.axis else { continue }
                let index = edge.isLeading ? child - 1 : child
                guard index >= 0, index < children.count - 1 else { continue }
                let length = axis.length(of: rect)
                guard length > 0 else { break }
                let offset = axis == .columns ? rect.minX : rect.minY
                let position = Double((edge.coordinate(in: end) - offset) / length)
                let current = ratios.prefix(index + 1).reduce(0, +) / ratios.reduce(0, +)
                let boundary = Boundary(id: .init(path: path, index: index), axis: axis, parent: rect, position: current)
                adjusted = moveBoundaryClamped(adjusted, boundary: boundary, to: position,
                                               snapTolerance: 0, minimumReference: layout)
                break
            }
        }
        return adjusted
    }

    private func zonePath(_ id: UUID, in layout: Layout) throws -> [Int] {
        func find(_ node: Layout.Node) -> [Int]? {
            switch node {
            case let .zone(zoneID):
                return zoneID == id ? [] : nil
            case let .split(_, children, _):
                for (index, child) in children.enumerated() {
                    if let path = find(child) { return [index] + path }
                }
                return nil
            }
        }
        guard let path = find(layout.root) else { throw LayoutError.unknownZone(id) }
        return path
    }

    private func node(in layout: Layout, at path: [Int]) throws -> (Layout.Node, CGRect) {
        var node = layout.root
        var rect = area.roundedEdges
        for index in path {
            guard case let .split(axis, children, ratios) = node, children.indices.contains(index) else {
                throw LayoutError.invalidBoundary
            }
            rect = axis.slices(rect, ratios: ratios)[index]
            node = children[index]
        }
        return (node, rect)
    }

    private func resizePair(in layout: Layout, path: [Int], index: Int,
                            firstShare: Double, minimumReference: Layout? = nil) throws -> Layout {
        guard case let .split(axis, children, shares) = try node(in: layout, at: path).0 else {
            throw LayoutError.invalidBoundary
        }
        var ratios = shares
        let total = shares[index] + shares[index + 1]
        let first = min(max(firstShare, 0), total)
        ratios[index] = first
        ratios[index + 1] = total - first
        return try replace(in: layout, at: path,
                           with: .split(axis: axis, children: children, ratios: ratios),
                           minimumReference: minimumReference)
    }

    private func replace(in layout: Layout, at path: [Int], with replacement: Layout.Node,
                         minimumReference: Layout? = nil) throws -> Layout {
        func replaceNode(_ node: Layout.Node, path: ArraySlice<Int>) throws -> Layout.Node {
            guard let index = path.first else { return replacement }
            guard case let .split(axis, siblings, ratios) = node, siblings.indices.contains(index) else {
                throw LayoutError.invalidBoundary
            }
            var children = siblings
            children[index] = try replaceNode(children[index], path: path.dropFirst())
            return .split(axis: axis, children: children, ratios: ratios)
        }

        guard area.hasFiniteEdges,
              area.size.width >= 0, area.size.height >= 0,
              minimum.width.isFinite, minimum.height.isFinite,
              minimum.width > 0, minimum.height > 0 else { throw LayoutError.invalidSize }
        let updated = try Layout(root: replaceNode(layout.root, path: path[...]))
        let oldSizes = Dictionary(uniqueKeysWithValues: (minimumReference ?? layout).frames(in: area).map { ($0.id, $0.rect.size) })
        for zone in updated.frames(in: area) {
            let old = oldSizes[zone.id] ?? minimum
            let size = zone.rect.size
            guard size.width >= min(minimum.width, old.width),
                  size.height >= min(minimum.height, old.height) else {
                throw LayoutError.belowMinimum(zone.id)
            }
        }
        return updated
    }
}

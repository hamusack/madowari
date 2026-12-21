import Foundation
import CoreGraphics

private func rectangle(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) -> CGRect {
    CGRect(origin: CGPoint(x: x, y: y), size: CGSize(width: width, height: height))
}

private let emptyFrame = rectangle(x: 0, y: 0, width: 0, height: 0)

private func roundHalfUp(_ value: CGFloat) -> CGFloat {
    let floor = value.rounded(.down)
    return value - floor >= 0.5 ? floor + 1 : floor
}

extension Axis {
    func slice(_ rect: CGRect, from start: Double, to end: Double) -> CGRect {
        let low = self == .columns ? rect.origin.x : rect.origin.y
        let length = length(of: rect)
        func offset(_ fraction: Double) -> CGFloat {
            roundHalfUp(length * CGFloat(fraction))
        }
        let startOffset = offset(start)
        let first = low + startOffset
        let size = offset(end) - startOffset
        if self == .columns {
            return rectangle(x: first, y: rect.origin.y, width: size, height: rect.size.height)
        }
        return rectangle(x: rect.origin.x, y: first, width: rect.size.width, height: size)
    }

    func slices(_ rect: CGRect, ratios: [Double]) -> [CGRect] {
        let total = ratios.reduce(0, +)
        var cumulative = 0.0
        return ratios.map { ratio in
            let start = cumulative / total
            cumulative += ratio
            return slice(rect, from: start, to: cumulative / total)
        }
    }
}

extension CGRect {
    var hasFiniteEdges: Bool {
        origin.x.isFinite && origin.y.isFinite && size.width.isFinite && size.height.isFinite
            && (origin.x + size.width).isFinite && (origin.y + size.height).isFinite
    }

    var roundedEdges: CGRect {
        let x = roundHalfUp(origin.x)
        let y = roundHalfUp(origin.y)
        return rectangle(x: x, y: y, width: roundHalfUp(origin.x + size.width) - x,
                         height: roundHalfUp(origin.y + size.height) - y)
    }
}

public struct ZoneFrame: Equatable, Sendable {
    public let id: UUID
    public let rect: CGRect
}

extension Layout {
    /// Returns frames in tree order, rounding edges to whole points with ties toward positive infinity.
    /// An area with non-finite components or edges yields no frames.
    public func frames(in area: CGRect) -> [ZoneFrame] {
        guard area.hasFiniteEdges else { return [] }
        var result: [ZoneFrame] = []
        func visit(_ node: Node, in rect: CGRect) {
            switch node {
            case let .zone(id):
                result.append(ZoneFrame(id: id, rect: rect))
            case let .split(axis, children, ratios):
                for (child, frame) in zip(children, axis.slices(rect, ratios: ratios)) {
                    visit(child, in: frame)
                }
            }
        }
        visit(root, in: area.roundedEdges)
        return result
    }

    /// Includes left and top edges. Excludes right and bottom edges.
    public func zone(at point: CGPoint, in area: CGRect) -> UUID? {
        frames(in: area).first { zone in
            let rect = zone.rect
            return point.x >= rect.origin.x && point.x < rect.origin.x + rect.size.width
                && point.y >= rect.origin.y && point.y < rect.origin.y + rect.size.height
        }?.id
    }
}

public enum FixedPosition: Sendable {
    public enum Side: Sendable { case start, end }
    public enum Third: Sendable { case start, middle, end }

    case maximize
    case half(Axis, Side)
    case third(Axis, Third)
    case twoThirds(Axis, Side)
    case quarter(horizontal: Side, vertical: Side)

    /// An area with non-finite components or edges yields a zero rectangle.
    public func frame(in area: CGRect) -> CGRect {
        guard area.hasFiniteEdges else { return emptyFrame }
        let area = area.roundedEdges
        func half(_ axis: Axis, _ side: Side, in rect: CGRect) -> CGRect {
            side == .start ? axis.slice(rect, from: 0, to: 0.5)
                : axis.slice(rect, from: 0.5, to: 1)
        }

        let rect: CGRect
        switch self {
        case .maximize:
            rect = area
        case let .half(axis, side):
            rect = half(axis, side, in: area)
        case let .third(axis, third):
            switch third {
            case .start: rect = axis.slice(area, from: 0, to: 1.0 / 3)
            case .middle: rect = axis.slice(area, from: 1.0 / 3, to: 2.0 / 3)
            case .end: rect = axis.slice(area, from: 2.0 / 3, to: 1)
            }
        case let .twoThirds(axis, side):
            rect = side == .start ? axis.slice(area, from: 0, to: 2.0 / 3)
                : axis.slice(area, from: 1.0 / 3, to: 1)
        case let .quarter(horizontal, vertical):
            rect = half(.rows, vertical, in: half(.columns, horizontal, in: area))
        }
        return rect
    }
}

public enum DisplayCoordinates {
    /// An invalid input or a non-finite result yields a zero rectangle.
    public static func ax(fromAppKit rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        guard rect.hasFiniteEdges, primaryHeight.isFinite else { return emptyFrame }
        let converted = rectangle(x: rect.origin.x, y: primaryHeight - (rect.origin.y + rect.size.height),
                                  width: rect.size.width, height: rect.size.height)
        return converted.hasFiniteEdges ? converted : emptyFrame
    }

    public static func appKit(fromAX rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        ax(fromAppKit: rect, primaryHeight: primaryHeight)
    }
}

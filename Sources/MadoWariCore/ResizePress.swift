import CoreGraphics

public struct ResizePress: Sendable {
    public enum Kind: Sendable { case move, resize, manualResize }

    public struct Observation: Equatable, Sendable {
        public let window: DesktopWindow
        public let frame: CGRect
        public let kind: Kind
        public var boundaryFrame: CGRect? = nil
    }

    private struct Edges: OptionSet {
        let rawValue: UInt8
        static let left = Self(rawValue: 1 << 0)
        static let right = Self(rawValue: 1 << 1)
        static let top = Self(rawValue: 1 << 2)
        static let bottom = Self(rawValue: 1 << 3)
    }

    public let point: CGPoint
    public let hit: DesktopWindow?
    public let candidates: [DesktopWindow]

    public init(point: CGPoint, hit: DesktopWindow?, candidates: [DesktopWindow]) {
        self.point = point
        self.hit = hit
        self.candidates = candidates.filter { Self.isNearEdge($0.frame, at: point) }
    }

    public func travelled(to current: CGPoint) -> Bool {
        abs(current.x - point.x) >= 1 || abs(current.y - point.y) >= 1
    }

    public func isDrag(releasedAt current: CGPoint, observedTravel: Bool) -> Bool {
        // Without a dragged event, a small difference between the press and release can be jitter.
        observedTravel || max(abs(current.x - point.x), abs(current.y - point.y)) > 2
    }

    public static func isNearEdge(_ frame: CGRect, at point: CGPoint) -> Bool {
        !nearEdges(frame, at: point).isEmpty
    }

    private static func nearEdges(_ frame: CGRect, at point: CGPoint) -> Edges {
        let tolerance: CGFloat = 8
        let inX = point.x >= frame.minX - tolerance && point.x <= frame.maxX + tolerance
        let inY = point.y >= frame.minY - tolerance && point.y <= frame.maxY + tolerance
        var edges: Edges = []
        if inY && abs(point.x - frame.minX) <= tolerance { edges.insert(.left) }
        if inY && abs(point.x - frame.maxX) <= tolerance { edges.insert(.right) }
        if inX && abs(point.y - frame.minY) <= tolerance { edges.insert(.top) }
        if inX && abs(point.y - frame.maxY) <= tolerance { edges.insert(.bottom) }
        return edges
    }

    public func observation(in windows: [DesktopWindow], pointer: CGPoint, travelled: Bool,
                            lockedToHit: Bool = false) -> Observation? {
        guard travelled else { return nil }
        func current(_ window: DesktopWindow) -> CGRect? {
            windows.first { $0.identity == window.identity && $0.layer == 0 }?.frame
        }
        let hitFrame = hit.flatMap(current)
        if let hit, let hitFrame, hitFrame.size == hit.frame.size, hitFrame.origin != hit.frame.origin {
            return Observation(window: hit, frame: hitFrame, kind: .move)
        }
        if !lockedToHit {
            let dx = pointer.x - point.x
            let dy = pointer.y - point.y
            func agreement(_ offset: CGFloat, travel: CGFloat) -> CGFloat? {
                guard offset != 0 else { return nil }
                // An axis near its starting sample has no reliable direction.
                if abs(travel) <= 1 { return 0 }
                guard offset * travel > 0 else { return nil }
                // Frame updates can lead or lag the pointer. Distance only ranks candidates.
                return 1 - abs(travel - offset) / max(abs(travel), abs(offset))
            }
            func symmetricJitter(_ minOffset: CGFloat, _ maxOffset: CGFloat) -> Bool {
                max(abs(dx), abs(dy)) <= 2 && abs(minOffset) == 1 && minOffset == -maxOffset
            }
            var best: (observation: Observation, score: CGFloat)?
            var runnerUp: CGFloat?
            for candidate in candidates {
                guard let frame = current(candidate), frame.size != candidate.frame.size else { continue }
                let before = candidate.frame
                let edges = Self.nearEdges(before, at: point)
                let widthChanged = frame.width != before.width && !symmetricJitter(frame.minX - before.minX, frame.maxX - before.maxX)
                let heightChanged = frame.height != before.height && !symmetricJitter(frame.minY - before.minY, frame.maxY - before.maxY)
                let l = widthChanged && edges.contains(.left) ? agreement(frame.minX - before.minX, travel: dx) : nil
                let r = widthChanged && edges.contains(.right) ? agreement(frame.maxX - before.maxX, travel: dx) : nil
                let t = heightChanged && edges.contains(.top) ? agreement(frame.minY - before.minY, travel: dy) : nil
                let b = heightChanged && edges.contains(.bottom) ? agreement(frame.maxY - before.maxY, travel: dy) : nil
                let left = l == nil ? before.minX : frame.minX
                let right = r == nil ? before.maxX : frame.maxX
                let top = t == nil ? before.minY : frame.minY
                let bottom = b == nil ? before.maxY : frame.maxY
                let boundary = CGRect(x: left, y: top, width: right - left, height: bottom - top)
                guard right > left, bottom > top, boundary != before else { continue }
                let score = (max(l ?? 0, r ?? 0) * abs(dx) + max(t ?? 0, b ?? 0) * abs(dy))
                    / max(1, abs(dx) + abs(dy))
                let observation = Observation(window: candidate, frame: frame, kind: .resize, boundaryFrame: boundary)
                if let previous = best, previous.score >= score {
                    runnerUp = max(runnerUp ?? 0, score)
                } else {
                    runnerUp = best?.score
                    best = (observation, score)
                }
            }
            if let best {
                guard runnerUp.map({ best.score - $0 >= 0.12 }) ?? true else { return nil }
                return best.observation
            }
        }
        if let hit, let hitFrame, hitFrame.size != hit.frame.size,
           lockedToHit || !candidates.contains(where: { $0.identity == hit.identity }) {
            return Observation(window: hit, frame: hitFrame, kind: .manualResize)
        }
        return nil
    }
}

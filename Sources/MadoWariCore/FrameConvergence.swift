import CoreGraphics
import Foundation

public struct FrameConvergence {
    public enum Attribute: String, Equatable {
        case position, size
    }

    public enum Stop: String, Equatable, Sendable {
        case reached, unchanged, roundLimit, deadline, cancelled
    }

    public enum Step: Equatable {
        case write([Attribute])
        case watch
        case stop(Stop)
    }

    public static let timeLimit: TimeInterval = 1
    public static let roundLimit = 4
    public private(set) var rounds = 0
    private let target: CGRect
    private var previous: (frame: CGRect, attributes: [Attribute])?
    private var waitingForChange = false

    public init(target: CGRect) { self.target = target }

    public static func run(initial: CGRect, target: CGRect, elapsed: () -> TimeInterval,
                           cancelled: () -> Bool, sample: () throws -> CGRect,
                           write: (Attribute) throws -> Void,
                           onRound: (Int, [Attribute], CGRect?) -> Void = { _, _, _ in }) rethrows -> (CGRect, Stop) {
        var convergence = FrameConvergence(target: target)
        var actual = initial
        while true {
            switch convergence.next(frame: actual, elapsed: elapsed(), cancelled: cancelled()) {
            case let .stop(reason):
                return (actual, reason)
            case .watch:
                actual = try sample()
            case let .write(attributes):
                var attempted: [Attribute] = []
                var observed: CGRect?
                defer { onRound(convergence.rounds, attempted, observed) }
                for attribute in attributes {
                    attempted.append(attribute)
                    try write(attribute)
                }
                var settlement = FrameRoundSettlement(frame: actual, startedAt: elapsed())
                repeat {
                    actual = try sample()
                    observed = actual
                } while elapsed() < timeLimit && !settlement.isSettled(frame: actual, target: target, at: elapsed())
            }
        }
    }

    public mutating func next(frame: CGRect, elapsed: TimeInterval, cancelled: Bool = false) -> Step {
        if cancelled { return .stop(.cancelled) }
        if frame == target { return .stop(.reached) }
        if elapsed >= Self.timeLimit { return .stop(.deadline) }
        let wrongPosition = frame.origin != target.origin
        if rounds >= Self.roundLimit { return wrongPosition ? .watch : .stop(.roundLimit) }
        let lastRound = rounds == Self.roundLimit - 1
        if lastRound && !wrongPosition { return .stop(.roundLimit) }

        let unchanged = previous?.frame == frame
        var attributes: [Attribute] = []
        if unchanged {
            // A resize may have interfered with the move. Give the origin one round on its own.
            guard wrongPosition else { return .stop(.unchanged) }
            guard previous?.attributes.contains(.size) == true else {
                waitingForChange = true
                return .watch
            }
            attributes = [.position]
        } else {
            if wrongPosition { attributes.append(.position) }
            if frame.size != target.size && !lastRound && !(waitingForChange && wrongPosition) {
                attributes.append(.size)
            }
        }
        waitingForChange = false
        rounds += 1
        previous = (frame, attributes)
        return .write(attributes)
    }
}

public struct FrameRoundSettlement {
    public static let sampleInterval: TimeInterval = 0.02
    private var last: CGRect
    private let startedAt: TimeInterval
    private var changedAt: TimeInterval

    public init(frame: CGRect, startedAt: TimeInterval) {
        last = frame
        self.startedAt = startedAt
        changedAt = startedAt
    }

    public mutating func isSettled(frame: CGRect, target: CGRect, at time: TimeInterval) -> Bool {
        if frame != last {
            last = frame
            changedAt = time
        }
        // A partial frame needs extra time for the other attribute to appear.
        return time - changedAt >= 0.04 && (frame == target || time - startedAt >= 0.16)
    }
}

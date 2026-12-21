import Foundation

public struct EnhancedUIPreparationBudget {
    private let deadline: TimeInterval

    public init?(startingAt now: TimeInterval, operationDeadline: TimeInterval) {
        guard operationDeadline - now >= 0.5 else { return nil }
        deadline = now + 0.2
    }

    public func timeout(at now: TimeInterval) -> TimeInterval? {
        let remaining = deadline - now
        return remaining > 0 ? min(0.1, remaining) : nil
    }
}

public struct EnhancedUIAdjustment {
    public enum DisableAttempt {
        case accepted
        case refused(Error)
        case uncertain(Error)

        fileprivate var description: String {
            switch self {
            case .accepted: return "success"
            case let .refused(error), let .uncertain(error): return "error (\(error))"
            }
        }
    }

    public private(set) var prepared = false
    private var needsRestore = false

    public init() {}

    public mutating func prepare(budget: EnhancedUIPreparationBudget?,
                                 read: (EnhancedUIPreparationBudget) throws -> Bool?,
                                 disable: (EnhancedUIPreparationBudget) throws -> DisableAttempt,
                                 trace: (String) -> Void) {
        guard !prepared else { return }
        prepared = true
        guard let budget else {
            trace("enhancedUI skipped: less than 500 ms left for frame operation")
            return
        }
        let initial = Result { try read(budget) }
        trace("enhancedUI initial=\(Self.describe(initial))")
        guard case .success(true?) = initial else { return }

        let disabled: DisableAttempt
        do {
            disabled = try disable(budget)
        } catch {
            trace("enhancedUI disable skipped before sending: \(error)")
            return
        }
        let readBack = Result { try read(budget) }
        if case .refused = disabled, case .success(true?) = readBack {
            needsRestore = false
        } else {
            // An accepted or uncertain write can take effect after a stale read-back.
            needsRestore = true
        }
        trace("enhancedUI disable=\(disabled.description) readBack=\(Self.describe(readBack))")
    }

    public mutating func restore(using setTrue: () throws -> Void, trace: (String) -> Void) {
        guard needsRestore else { return }
        needsRestore = false
        trace("enhancedUI restore=\(Self.describeWrite(Result(catching: setTrue)))")
    }

    private static func describe(_ read: Result<Bool?, Error>) -> String {
        switch read {
        case let .success(value): return value.map(String.init) ?? "absent"
        case let .failure(error): return "unreadable (\(error))"
        }
    }

    private static func describeWrite(_ write: Result<Void, Error>) -> String {
        switch write {
        case .success: return "success"
        case let .failure(error): return "error (\(error))"
        }
    }
}

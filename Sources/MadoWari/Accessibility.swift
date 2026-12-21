import ApplicationServices
import Foundation
import MadoWariCore
import Synchronization

final class DragCancellation: Sendable {
    private let state = Mutex((sequence: DragSequence(), writing: Set<DesktopWindow.Identity>(),
                               lateFrameWaiter: Optional<DispatchSemaphore>.none))

    @discardableResult
    func advance() -> (ticket: UInt64, writing: Set<DesktopWindow.Identity>) {
        state.withLock {
            $0.sequence = $0.sequence.advanced()
            $0.lateFrameWaiter?.signal()
            $0.lateFrameWaiter = nil
            return ($0.sequence.generation, $0.writing)
        }
    }

    func includes(_ ticket: UInt64) -> Bool {
        state.withLock { $0.sequence.includes(ticket) }
    }

    var currentTicket: UInt64 { state.withLock { $0.sequence.generation } }

    func check(_ ticket: UInt64) throws {
        guard includes(ticket) else { throw CancellationError() }
    }

    func waitForLateFrame(_ ticket: UInt64, upTo interval: TimeInterval) {
        let waiter = DispatchSemaphore(value: 0)
        let registered = state.withLock {
            guard $0.sequence.includes(ticket) else { return false }
            $0.lateFrameWaiter = waiter
            return true
        }
        guard registered else { return }
        _ = waiter.wait(timeout: .now() + interval)
        state.withLock {
            if $0.lateFrameWaiter === waiter { $0.lateFrameWaiter = nil }
        }
    }

    func beginUnit(_ window: DesktopWindow.Identity, ticket: UInt64) throws {
        try beginUnits([window], ticket: ticket)
    }

    func beginUnits(_ windows: Set<DesktopWindow.Identity>, ticket: UInt64) throws {
        try state.withLock {
            guard $0.sequence.includes(ticket), $0.writing.isDisjoint(with: windows) else {
                throw CancellationError()
            }
            $0.writing.formUnion(windows)
        }
    }

    func endUnit(_ window: DesktopWindow.Identity) {
        endUnits([window])
    }

    func endUnits(_ windows: Set<DesktopWindow.Identity>) {
        state.withLock { $0.writing.subtract(windows) }
    }
}

struct AXFailure: Error, CustomStringConvertible {
    let operation: String
    let error: AXError
    var frameCall = false
    var description: String { "\(operation): AXError \(error.rawValue)" }
}

final class SizeWriteReceipt: Sendable {
    private let time = Mutex<TimeInterval?>(nil)

    var succeededAt: TimeInterval? { time.withLock { $0 } }
    func recordSuccess() { time.withLock { $0 = ProcessInfo.processInfo.systemUptime } }
}

enum MoveOutcome: Sendable {
    case finished(CGRect, FrameConvergence.Stop)
    case cancelled(CGRect?)
    case skipped(SkipReason)
}

enum SkipReason: String, Sendable {
    case windowChanged = "window server frame changed since release"
    case missingAXWindow = "no AX window matches the current window server frame"
    case ambiguousAXWindow = "multiple windows match the current window server frame"
    case ineligible = "window is full screen, minimized, or not resizable"
}

struct RefitRun: Sendable {
    var completedFrames: [CGRect] = []
    var partialFrame: CGRect?
    var interrupted = false
    var countMismatch = false
    var failed = false
    var disappeared: Set<DesktopWindow.Identity> = []
}

struct Accessibility: Sendable {
    private struct DeadlineReached: Error {}

    private struct MoveProgress {
        var actual: CGRect?
        var sentFrameWrite = false
    }

    private let queue = DispatchQueue(label: "local.madowari.accessibility", qos: .userInitiated)
    private let trustQueue = DispatchQueue(label: "local.madowari.trust", qos: .utility)

    func trust(prompt: Bool, then: @escaping @MainActor @Sendable (Bool) -> Void) {
        trustQueue.async {
            let trusted: Bool
            if prompt {
                trusted = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            } else {
                trusted = AXIsProcessTrusted()
            }
            DispatchQueue.main.async { then(trusted) }
        }
    }

    func refit(_ group: RefitGroup, cancellation: DragCancellation, ticket: UInt64,
               trace: @escaping @Sendable (String) -> Void,
               then: @escaping @MainActor @Sendable (RefitRun) -> Void) {
        queue.async {
            let result = refitOnQueue(group, cancellation: cancellation, ticket: ticket, trace: trace)
            DispatchQueue.main.async { then(result) }
        }
    }

    private struct WindowsDisappeared: Error {
        let identities: Set<DesktopWindow.Identity>
    }

    private func refitOnQueue(_ group: RefitGroup, cancellation: DragCancellation, ticket: UInt64,
                              trace: (String) -> Void) -> RefitRun {
        let system = AXUIElementCreateSystemWide()
        let app = AXUIElementCreateApplication(group.pid)
        var startedAt = ProcessInfo.processInfo.systemUptime
        var run = RefitRun()
        var observed = group.expected
        var predicted = group.expected
        var visibility = RefitVisibility(group)
        var enhancedUI = EnhancedUIAdjustment()
        defer { restoreEnhancedUI(app, adjustment: &enhancedUI, trace: trace) }

        @discardableResult
        func visibleWindows() throws -> [DesktopWindow] {
            let windows = WindowServer.allOnScreenWindows()
            let missing = visibility.missing(onScreen: windows)
            guard missing.isEmpty else { throw WindowsDisappeared(identities: missing) }
            return windows
        }

        func check() throws {
            try prepareAX(system, startedAt: startedAt, cancellation: cancellation, ticket: ticket)
            guard AXIsProcessTrusted(), !CGEventSource.buttonState(.combinedSessionState, button: .left) else {
                throw CancellationError()
            }
        }

        do {
            try check()
            guard group.matches(onScreen: try visibleWindows()) else {
                trace("skipped: on-screen group changed")
                return run
            }
            let matches = try matchingWindows(app, expected: group.expected, check: check)
            try visibleWindows()
            guard group.matches(axWindowCount: matches.count) else {
                run.countMismatch = true
                trace("skipped: ambiguous group, expected \(group.jobs.count), AX matched \(matches.count)")
                return run
            }
            let eligibility = try matches.map { try eligible($0, check: check) }
            guard group.canWrite(eligibility: eligibility) else {
                trace("skipped: an AX member is full screen, minimized, or not resizable")
                return run
            }
            guard group.matches(onScreen: try visibleWindows()) else {
                trace("skipped: on-screen group changed during AX lookup")
                return run
            }

            for window in matches {
                startedAt = ProcessInfo.processInfo.systemUptime
                observed = group.expected
                predicted = group.expected
                try visibleWindows()
                guard try frame(window, check: check) == group.expected else {
                    trace("stopped: AX member changed after preflight")
                    break
                }
                let actual: CGRect
                do {
                    try converge(window, initial: observed, target: group.target, startedAt: startedAt,
                                 cancellation: cancellation, ticket: ticket, check: check,
                                 trace: trace, observed: { observed = $0 }) { attribute in
                        try check()
                        if !enhancedUI.prepared {
                            try visibleWindows()
                            try check()
                            prepareEnhancedUI(app, adjustment: &enhancedUI, startedAt: startedAt, trace: trace)
                        }
                        try visibleWindows()
                        try check()
                        try cancellation.beginUnits(group.identities, ticket: ticket)
                        defer { cancellation.endUnits(group.identities) }
                        try write(attribute, of: window, target: group.target)
                        switch attribute {
                        case .position: predicted.origin = group.target.origin
                        case .size: predicted.size = group.target.size
                        }
                    }
                    actual = observed
                } catch is DeadlineReached {
                    actual = observed
                }
                run.completedFrames.append(actual)
                visibility.completed(frame: actual, onScreen: WindowServer.allOnScreenWindows())
                if actual.origin != group.target.origin { run.failed = true }
                let status = actual.origin == group.target.origin
                    ? (actual.size == group.target.size ? "refitted" : "refitted with app size limit")
                    : "origin not reached"
                trace("\(status) actual=\(describe(actual)) target=\(describe(group.target))")
                observed = group.expected
                predicted = group.expected
            }
        } catch let error as WindowsDisappeared {
            run.disappeared = error.identities
            run.interrupted = true
            run.partialFrame = interruptedFrame(observed: observed, predicted: predicted, expected: group.expected)
            trace("stopped: remaining windows left the current Space, dropping windows=\(error.identities.map(\.number).sorted())")
        } catch is CancellationError {
            run.interrupted = true
            run.partialFrame = interruptedFrame(observed: observed, predicted: predicted, expected: group.expected)
            trace("interrupted, remaining refits stay queued")
        } catch {
            run.failed = true
            trace("stopped: \(error)")
        }
        return run
    }

    private func interruptedFrame(observed: CGRect, predicted: CGRect, expected: CGRect) -> CGRect? {
        if observed != expected { return observed }
        return predicted == expected ? nil : predicted
    }

    func move(_ window: DesktopWindow.Identity, from current: CGRect, to target: CGRect,
              cancellation: DragCancellation, ticket: UInt64, sizeWrite: SizeWriteReceipt?,
              trace: @escaping @Sendable (String) -> Void,
              then: @escaping @MainActor @Sendable (Result<MoveOutcome, Error>) -> Void) {
        queue.async {
            let startedAt = ProcessInfo.processInfo.systemUptime
            var progress = MoveProgress()
            let result = Result {
                try apply(window, expected: current, target: target, startedAt: startedAt,
                          cancellation: cancellation, ticket: ticket, sizeWrite: sizeWrite,
                          trace: trace, progress: &progress)
            }
            let outcome: Result<MoveOutcome, Error>
            if progress.sentFrameWrite, shouldCheckLateLanding(result) {
                if case let .failure(error) = result {
                    trace("checking late frame after \(error)")
                } else {
                    trace("checking late frame after move deadline")
                }
                let landing = LateFrameLanding.poll(target: target, now: { ProcessInfo.processInfo.systemUptime },
                                                    cancelled: { !cancellation.includes(ticket) },
                                                    sample: { WindowServer.frame(of: window) },
                                                    wait: { cancellation.waitForLateFrame(ticket, upTo: $0) })
                switch landing {
                case .reached:
                    progress.actual = target
                    outcome = .success(.finished(target, .reached))
                case let .sizeLimited(frame), let .missed(frame?):
                    progress.actual = frame
                    outcome = .success(.finished(frame, .deadline))
                case let .cancelled(frame):
                    outcome = .success(.cancelled(frame ?? progress.actual))
                case .missed(nil):
                    progress.actual = nil
                    if case let .failure(error) = result, !(error is DeadlineReached) {
                        outcome = .failure(error)
                    } else {
                        outcome = .failure(AXFailure(operation: "read window server frame after move deadline",
                                                     error: .cannotComplete))
                    }
                }
            } else {
                switch result {
                case .failure(is CancellationError):
                    outcome = .success(.cancelled(progress.sentFrameWrite ? progress.actual : nil))
                case .failure(is DeadlineReached):
                    if let actual = progress.actual {
                        outcome = .success(.finished(actual, .deadline))
                    } else {
                        outcome = .failure(AXFailure(operation: "resolve window before move deadline", error: .cannotComplete))
                    }
                default: outcome = result
                }
            }
            let status: String
            switch outcome {
            case let .success(.finished(actual, reason)):
                let alignment: String
                if actual.origin != target.origin {
                    alignment = "position-mismatch"
                } else {
                    alignment = actual.size == target.size ? "exact" : "origin-aligned-size-mismatch"
                }
                status = "\(alignment) stop=\(reason.rawValue)"
            case .success(.cancelled): status = "cancelled"
            case let .success(.skipped(reason)): status = "skipped reason=\(reason.rawValue)"
            case let .failure(error): status = "error \(error)"
            }
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
            trace("final result=\(status) actual=\(progress.actual.map(describe) ?? "unavailable") elapsedMs=\(elapsed)")
            DispatchQueue.main.async { then(outcome) }
        }
    }

    private func shouldCheckLateLanding(_ result: Result<MoveOutcome, Error>) -> Bool {
        switch result {
        case .success(.finished(_, .deadline)), .failure(is DeadlineReached):
            return true
        case let .failure(error as AXFailure):
            return error.frameCall && error.error == .cannotComplete
        default:
            return false
        }
    }

    private func apply(_ window: DesktopWindow.Identity, expected: CGRect, target: CGRect, startedAt: TimeInterval,
                       cancellation: DragCancellation, ticket: UInt64, sizeWrite: SizeWriteReceipt?, trace: (String) -> Void,
                       progress: inout MoveProgress) throws -> MoveOutcome {
        // AX references stay on this queue and never cross an executor boundary.
        let system = AXUIElementCreateSystemWide()
        func check() throws {
            try prepareAX(system, startedAt: startedAt, cancellation: cancellation, ticket: ticket)
        }
        func checkWrite() throws {
            try check()
            guard AXIsProcessTrusted(), !CGEventSource.buttonState(.combinedSessionState, button: .left) else {
                throw CancellationError()
            }
        }
        try check()
        let app = AXUIElementCreateApplication(window.pid)

        let onscreen = WindowServer.windows()
        guard let current = onscreen.first(where: { $0.identity == window && $0.layer == 0 })?.frame,
              current == expected else { return .skipped(.windowChanged) }
        if onscreen.contains(where: {
            $0.identity.pid == window.pid && $0.identity != window && $0.frame == current
        }) { return .skipped(.ambiguousAXWindow) }

        try check()
        let windows = try attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        let frames = try windows.map { candidate -> CGRect? in
            do {
                return try frame(candidate, check: check)
            } catch let error as AXFailure where error.error == .noValue {
                return nil
            }
        }
        let match: AXUIElement
        switch AXFrameMatch.resolve(frames, current: current) {
        case .missing: return .skipped(.missingAXWindow)
        case .ambiguous: return .skipped(.ambiguousAXWindow)
        case let .unique(index): match = windows[index]
        }
        guard try eligible(match, check: check) else { return .skipped(.ineligible) }
        let initial = try frame(match, check: check)
        progress.actual = initial
        guard initial == current else { return .skipped(.windowChanged) }

        guard WindowServer.frame(of: window) == current else { return .skipped(.windowChanged) }
        var enhancedUI = EnhancedUIAdjustment()
        defer { restoreEnhancedUI(app, adjustment: &enhancedUI, trace: trace) }
        let (actual, reason) = try converge(match, initial: initial, target: target, startedAt: startedAt,
                                            cancellation: cancellation, ticket: ticket, check: check,
                                            trace: trace, observed: { progress.actual = $0 }) { attribute in
            if !enhancedUI.prepared {
                try checkWrite()
                prepareEnhancedUI(app, adjustment: &enhancedUI, startedAt: startedAt, trace: trace)
            }
            try checkWrite()
            try cancellation.beginUnit(window, ticket: ticket)
            defer { cancellation.endUnit(window) }
            progress.sentFrameWrite = true
            try write(attribute, of: match, target: target)
            if attribute == .size { sizeWrite?.recordSuccess() }
        }
        return .finished(actual, reason)
    }

    private func prepareAX(_ system: AXUIElement, startedAt: TimeInterval,
                           cancellation: DragCancellation, ticket: UInt64) throws {
        try cancellation.check(ticket)
        let remaining = startedAt + FrameConvergence.timeLimit - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { throw DeadlineReached() }
        try validate(AXUIElementSetMessagingTimeout(system, Float(min(0.5, remaining))), "set timeout")
    }

    private func matchingWindows(_ app: AXUIElement, expected: CGRect,
                                 check: () throws -> Void) throws -> [AXUIElement] {
        try check()
        let windows = try attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        var matches: [AXUIElement] = []
        for window in windows {
            do {
                if try frame(window, check: check) == expected,
                   !matches.contains(where: { CFEqual($0, window) }) {
                    matches.append(window)
                }
            } catch let error as AXFailure where error.error == .noValue {
                continue
            }
        }
        return matches
    }

    private func prepareEnhancedUI(_ app: AXUIElement, adjustment: inout EnhancedUIAdjustment,
                                   startedAt: TimeInterval, trace: (String) -> Void) {
        let budget = EnhancedUIPreparationBudget(startingAt: ProcessInfo.processInfo.systemUptime,
                                                  operationDeadline: startedAt + FrameConvergence.timeLimit)
        adjustment.prepare(budget: budget, read: { budget in
            try withEnhancedUITimeout(app, timeout: budget.timeout(at: ProcessInfo.processInfo.systemUptime), trace: trace) {
                try attribute(app, "AXEnhancedUserInterface") as? Bool
            }
        }, disable: { budget in
            try withEnhancedUITimeout(app, timeout: budget.timeout(at: ProcessInfo.processInfo.systemUptime), trace: trace) {
                let error = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
                let failure = AXFailure(operation: "disable enhanced UI", error: error)
                switch error {
                case .success: return .accepted
                case .notImplemented, .attributeUnsupported, .illegalArgument: return .refused(failure)
                default: return .uncertain(failure)
                }
            }
        }, trace: trace)
    }

    private func restoreEnhancedUI(_ app: AXUIElement, adjustment: inout EnhancedUIAdjustment,
                                   trace: (String) -> Void) {
        adjustment.restore(using: {
            try withEnhancedUITimeout(app, trace: trace) {
                try validate(AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue),
                             "restore enhanced UI")
            }
        }, trace: trace)
    }

    private func withEnhancedUITimeout<Value>(_ app: AXUIElement, timeout: TimeInterval? = 0.1,
                                             trace: (String) -> Void, action: () throws -> Value) throws -> Value {
        guard let timeout else { throw DeadlineReached() }
        // Only the app element gets the short timeout. Window reads and writes use the operation timeout.
        try validate(AXUIElementSetMessagingTimeout(app, Float(timeout)), "set enhanced UI timeout")
        defer {
            let error = AXUIElementSetMessagingTimeout(app, 0)
            if error != .success { trace("\(AXFailure(operation: "reset enhanced UI timeout", error: error))") }
        }
        return try action()
    }

    @discardableResult
    private func converge(_ window: AXUIElement, initial: CGRect, target: CGRect, startedAt: TimeInterval,
                          cancellation: DragCancellation, ticket: UInt64, check: () throws -> Void,
                          trace: (String) -> Void, observed: (CGRect) -> Void,
                          write: (FrameConvergence.Attribute) throws -> Void) throws -> (CGRect, FrameConvergence.Stop) {
        func elapsed() -> TimeInterval { ProcessInfo.processInfo.systemUptime - startedAt }
        let result = try FrameConvergence.run(initial: initial, target: target, elapsed: elapsed,
                                              cancelled: { !cancellation.includes(ticket) }, sample: {
            try check()
            Thread.sleep(forTimeInterval: min(FrameRoundSettlement.sampleInterval, max(0, FrameConvergence.timeLimit - elapsed())))
            let actual = try frame(window, check: check)
            observed(actual)
            return actual
        }, write: write, onRound: { round, writes, actual in
            trace("round=\(round) writes=\(writes.map(\.rawValue).joined(separator: ",")) actual=\(actual.map(describe) ?? "unavailable")")
        })
        if result.1 == .cancelled { throw CancellationError() }
        return result
    }

    private func frame(_ window: AXUIElement, check: () throws -> Void = {}) throws -> CGRect {
        try check()
        var origin = CGPoint.zero
        var size = CGSize.zero
        try read(window, kAXPositionAttribute, .cgPoint, &origin)
        try check()
        try read(window, kAXSizeAttribute, .cgSize, &size)
        return CGRect(origin: origin, size: size)
    }

    private func eligible(_ window: AXUIElement, check: () throws -> Void) throws -> Bool {
        for name in ["AXFullScreen", kAXMinimizedAttribute] {
            try check()
            do {
                if try attribute(window, name) as? Bool == true { return false }
            } catch let error as AXFailure where error.error == .notImplemented {
                continue
            }
        }
        for name in [kAXSizeAttribute, kAXPositionAttribute] {
            try check()
            var settable = DarwinBoolean(false)
            let error = AXUIElementIsAttributeSettable(window, name as CFString, &settable)
            if error == .attributeUnsupported { return false }
            try validate(error, "is settable \(name)")
            if !settable.boolValue { return false }
        }
        return true
    }

    private func write(_ attribute: FrameConvergence.Attribute, of window: AXUIElement, target: CGRect) throws {
        let name: String
        let value: AXValue?
        switch attribute {
        case .position:
            var origin = target.origin
            name = kAXPositionAttribute
            value = AXValueCreate(.cgPoint, &origin)
        case .size:
            var size = target.size
            name = kAXSizeAttribute
            value = AXValueCreate(.cgSize, &size)
        }
        guard let value else { throw AXFailure(operation: "encode \(name)", error: .illegalArgument) }
        try validate(AXUIElementSetAttributeValue(window, name as CFString, value), "set \(name)", frameCall: true)
    }

    private func attribute(_ element: AXUIElement, _ name: String, frameCall: Bool = false) throws -> CFTypeRef? {
        var result: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, name as CFString, &result)
        if error == .attributeUnsupported || error == .noValue { return nil }
        try validate(error, "read \(name)", frameCall: frameCall)
        return result
    }

    private func read(_ window: AXUIElement, _ name: String, _ type: AXValueType,
                      _ output: UnsafeMutableRawPointer) throws {
        guard let value = try attribute(window, name, frameCall: true), CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue, type, output) else {
            throw AXFailure(operation: "decode \(name)", error: .noValue)
        }
    }

    private func validate(_ error: AXError, _ operation: String, frameCall: Bool = false) throws {
        if error != .success { throw AXFailure(operation: operation, error: error, frameCall: frameCall) }
    }
}

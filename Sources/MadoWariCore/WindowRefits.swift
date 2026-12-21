import CoreGraphics
import Foundation
import LayoutCore

public struct SnappedFrame: Sendable {
    public let zone: UUID
    public let frame: CGRect
    public let originalSize: CGSize

    public init(zone: UUID, frame: CGRect, originalSize: CGSize) {
        self.zone = zone
        self.frame = frame
        self.originalSize = originalSize
    }
}

public struct WindowRefit: Equatable, Sendable {
    public let window: DesktopWindow.Identity
    public var expected: CGRect
    public let target: CGRect
    public let zone: UUID
    public let monitor: DisplayIdentity
    public let originalSize: CGSize
}

public enum SplitResize {
    public enum ReleaseAction: Equatable { case ignore, applyCarriedResize, resize, ordinary }

    public static func releaseAction(travelled: Bool, resized: Bool, carriesResize: Bool) -> ReleaseAction {
        if !travelled { return carriesResize ? .applyCarriedResize : .ignore }
        return resized ? .resize : .ordinary
    }

    public enum InterruptedRelease: Equatable {
        case carry(CGRect)
        case manual
        case unchanged
    }

    public static func interruptedRelease(start: CGRect, latest: CGRect, resized: Bool,
                                          committedZone: CGRect?, regrabbed: Bool,
                                          enabled: Bool, option: Bool) -> InterruptedRelease {
        let hasResize = resized || latest.size != start.size
        if hasResize, regrabbed, enabled, !option, let committedZone { return .carry(committedZone) }
        return hasResize || latest != start ? .manual : .unchanged
    }

    public static func snapped(window: DesktopWindow, zones: [ZoneFrame], recorded: SnappedFrame?,
                               excluded: Bool) -> SnappedFrame? {
        guard !excluded, window.layer == 0 else { return nil }
        if let recorded, recorded.frame == window.frame, zones.contains(where: { $0.id == recorded.zone }) {
            return recorded
        }
        guard let zone = zones.first(where: { $0.rect == window.frame }) else { return nil }
        return SnappedFrame(zone: zone.id, frame: window.frame, originalSize: recorded?.originalSize ?? window.frame.size)
    }

    public static func adjusted(_ layout: Layout, area: CGRect, zone: UUID, initial: CGRect, released: CGRect,
                                enabled: Bool, option: Bool) -> Layout? {
        guard enabled, !option else { return nil }
        let editor = LayoutEditor(area: area)
        let result = editor.resizeZone(layout, zone: zone, from: initial, to: released)
        return result.frames(in: area) == layout.frames(in: area) ? nil : result
    }

    public static func affected(windows: [DesktopWindow], before: [ZoneFrame], after: [ZoneFrame],
                                monitor: DisplayIdentity, recorded: [DesktopWindow.Identity: SnappedFrame],
                                excluded: Set<DesktopWindow.Identity>,
                                resizing: DesktopWindow? = nil, resized: SnappedFrame? = nil) -> [WindowRefit] {
        let previous = Dictionary(uniqueKeysWithValues: before.map { ($0.id, $0.rect) })
        let targets = Dictionary(uniqueKeysWithValues: after.filter {
            if let old = previous[$0.id] { return old != $0.rect }
            return false
        }.map { ($0.id, $0.rect) })
        return windows.compactMap { window in
            let placement: SnappedFrame?
            if window.identity == resizing?.identity {
                placement = resized
            } else {
                placement = snapped(window: window, zones: before, recorded: recorded[window.identity],
                                    excluded: excluded.contains(window.identity))
            }
            guard let placement, let target = targets[placement.zone] else { return nil }
            return WindowRefit(window: window.identity, expected: window.frame, target: target,
                               zone: placement.zone, monitor: monitor, originalSize: placement.originalSize)
        }
    }
}

public struct RefitGroup: Equatable, Sendable {
    public let jobs: [WindowRefit]
    public var pid: Int32 { jobs[0].window.pid }
    public var expected: CGRect { jobs[0].expected }
    public var target: CGRect { jobs[0].target }
    public var identities: Set<DesktopWindow.Identity> { Set(jobs.map(\.window)) }

    public func matches(onScreen: [DesktopWindow]) -> Bool {
        Set(onScreen.filter { $0.identity.pid == pid && $0.frame == expected }.map(\.identity)) == identities
    }

    public func matches(axWindowCount: Int) -> Bool { axWindowCount == jobs.count }

    public func canWrite(eligibility: [Bool]) -> Bool {
        matches(axWindowCount: eligibility.count) && eligibility.allSatisfy { $0 }
    }
}

/// AX does not expose a public WindowServer ID for each member of an identical-frame group.
/// Confirm a completed identity from published frames only between members, never mid-write.
public struct RefitVisibility {
    private var remaining: Set<DesktopWindow.Identity>
    private var unpublished: [CGRect] = []
    private let expected: CGRect

    public init(_ group: RefitGroup) {
        remaining = group.identities
        expected = group.expected
    }

    public mutating func completed(frame: CGRect, onScreen: [DesktopWindow]) {
        if frame != expected { unpublished.append(frame) }
        for result in unpublished {
            let count = unpublished.filter { $0 == result }.count
            let candidates = onScreen.filter { remaining.contains($0.identity) && $0.frame == result }
            if candidates.count <= count {
                for candidate in candidates {
                    guard let index = unpublished.firstIndex(where: { $0 == candidate.frame }) else { continue }
                    unpublished.remove(at: index)
                    remaining.remove(candidate.identity)
                }
            }
        }
    }

    public func missing(onScreen: [DesktopWindow]) -> Set<DesktopWindow.Identity> {
        remaining.subtracting(onScreen.lazy.filter { $0.layer == 0 }.map(\.identity))
    }

}

public enum RefitPublication {
    public static let interval: TimeInterval = 0.016
    public static let limit: TimeInterval = 0.2

    public static func isReady(_ group: RefitGroup, completed: [CGRect], partial: CGRect?,
                               onScreen: [DesktopWindow], elapsed: TimeInterval) -> Bool {
        if elapsed >= limit { return true }
        let identities = group.identities
        var frames = onScreen.filter { identities.contains($0.identity) }.map(\.frame)
        var expected = completed
        if let partial { expected.append(partial) }
        for frame in expected {
            guard let index = frames.firstIndex(of: frame) else { return false }
            frames.remove(at: index)
        }
        return true
    }
}

public struct RefitTimings {
    public struct Summary: Equatable {
        public let requested: Int
        public let completed: Int
        public let elapsed: TimeInterval
    }

    private struct Batch {
        let release: TimeInterval
        let requested: Int
        var pending: Set<DesktopWindow.Identity>
        var completed = 0
        var lastCompletion: TimeInterval?
    }

    private var batches: [Batch] = []
    public init() {}

    public mutating func begin(at release: TimeInterval, windows: Set<DesktopWindow.Identity>) {
        guard !windows.isEmpty else { return }
        for index in batches.indices { batches[index].pending.subtract(windows) }
        batches.append(Batch(release: release, requested: windows.count, pending: windows))
    }

    public mutating func complete(_ window: DesktopWindow.Identity, at time: TimeInterval) {
        guard let index = batches.firstIndex(where: { $0.pending.contains(window) }) else { return }
        batches[index].pending.remove(window)
        batches[index].completed += 1
        batches[index].lastCompletion = time
    }

    public mutating func settled(pending: Set<DesktopWindow.Identity>, now: TimeInterval) -> [Summary] {
        for index in batches.indices { batches[index].pending.formIntersection(pending) }
        let done = batches.filter { $0.pending.isEmpty }
        batches.removeAll { $0.pending.isEmpty }
        return done.map {
            Summary(requested: $0.requested, completed: $0.completed,
                    elapsed: max(0, ($0.lastCompletion ?? now) - $0.release))
        }
    }
}

public struct OutstandingRefits {
    private struct Visibility {
        let deadline: TimeInterval
        let completed: [CGRect]
        let partial: CGRect?
    }

    public enum Next {
        case group(RefitGroup)
        case ambiguous([WindowRefit])
    }

    public private(set) var jobs: [WindowRefit] = []
    private var visibility: [DesktopWindow.Identity: Visibility] = [:]
    public init() {}

    public mutating func enqueue(_ next: [WindowRefit]) {
        let updated = Set(next.map(\.window))
        jobs.removeAll { updated.contains($0.window) }
        for id in updated { visibility.removeValue(forKey: id) }
        jobs.append(contentsOf: next)
    }

    public mutating func remove(_ window: DesktopWindow.Identity) {
        jobs.removeAll { $0.window == window }
        visibility.removeValue(forKey: window)
    }

    public mutating func dropAll() {
        jobs.removeAll()
        visibility.removeAll()
    }

    public mutating func next(onScreen: [DesktopWindow],
                              onStale: (WindowRefit, CGRect?) -> Void = { _, _ in }) -> Next? {
        let current = Dictionary(uniqueKeysWithValues: onScreen.map { ($0.identity, $0.frame) })
        let stale = jobs.filter { current[$0.window] != $0.expected }
        for job in stale {
            onStale(job, current[job.window])
            remove(job.window)
        }
        guard let first = jobs.first else { return nil }
        let matching = jobs.filter { $0.window.pid == first.window.pid && $0.expected == first.expected }
        let group = RefitGroup(jobs: matching)
        if group.matches(onScreen: onScreen) && matching.allSatisfy({ $0.target == first.target }) {
            return .group(group)
        }
        matching.forEach { remove($0.window) }
        return .ambiguous(matching)
    }

    /// On interruption, keep windows that have not moved and re-anchor a documented partial write.
    public mutating func finish(_ group: RefitGroup, completedFrames: [CGRect], partialFrame: CGRect?,
                                interrupted: Bool, onScreen: [DesktopWindow],
                                now: TimeInterval = 0) -> [DesktopWindow.Identity: CGRect] {
        let current = Dictionary(uniqueKeysWithValues: onScreen.map { ($0.identity, $0.frame) })
        let commonResult = completedFrames.count == group.jobs.count
            && completedFrames.allSatisfy { $0 == completedFrames.first } ? completedFrames.first : nil
        var completed: [DesktopWindow.Identity: CGRect] = [:]
        for job in group.jobs {
            guard let index = jobs.firstIndex(of: job) else { continue }
            guard let actual = current[job.window] else {
                if !interrupted { remove(job.window) }
                continue
            }
            if let commonResult, actual == job.expected || actual == commonResult {
                completed[job.window] = commonResult
                remove(job.window)
            } else if completedFrames.contains(actual)
                        && (actual != job.expected || completedFrames.count == group.jobs.count) {
                completed[job.window] = actual
                remove(job.window)
            } else if interrupted {
                if actual == partialFrame { jobs[index].expected = actual }
                else if actual != job.expected { remove(job.window) }
                else if partialFrame != nil || completedFrames.contains(where: { $0 != job.expected }) {
                    // AX can report a completed write before WindowServer publishes that member's new frame.
                    if visibility[job.window] == nil {
                        visibility[job.window] = Visibility(deadline: now + 1, completed: completedFrames, partial: partialFrame)
                    }
                }
            } else {
                remove(job.window)
            }
        }
        return completed
    }

    /// Resolve late WindowServer updates before treating a different frame as a manual edit.
    public mutating func published(onScreen: [DesktopWindow], now: TimeInterval) -> [(WindowRefit, CGRect)] {
        let current = Dictionary(uniqueKeysWithValues: onScreen.map { ($0.identity, $0.frame) })
        var completed: [(WindowRefit, CGRect)] = []
        for job in jobs {
            guard let awaiting = visibility[job.window], awaiting.deadline > now,
                  let frame = current[job.window], frame != job.expected else { continue }
            if awaiting.completed.contains(frame) {
                completed.append((job, frame))
                remove(job.window)
            } else if awaiting.partial == frame, let index = jobs.firstIndex(of: job) {
                jobs[index].expected = frame
                visibility.removeValue(forKey: job.window)
            }
        }
        return completed
    }

    /// No writes were made by this attempt. Give earlier, interrupted writes time to appear.
    public mutating func deferMismatchedCount(_ group: RefitGroup, now: TimeInterval) -> Bool {
        let remaining = group.jobs.filter { jobs.contains($0) }
        guard !remaining.isEmpty,
              remaining.allSatisfy({ (visibility[$0.window]?.deadline ?? 0) > now }) else { return false }
        jobs.removeAll { remaining.contains($0) }
        jobs.append(contentsOf: remaining)
        return true
    }
}

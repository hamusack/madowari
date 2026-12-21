import CoreGraphics
import Foundation
import LayoutCore

public enum SwapOnSnap {
    public struct Zone {
        public let id: UUID
        public let monitor: DisplayIdentity
        public let frame: CGRect

        public init(id: UUID, monitor: DisplayIdentity, frame: CGRect) {
            self.id = id
            self.monitor = monitor
            self.frame = frame
        }
    }

    public enum Plan: Equatable {
        case none
        case snapOnly
        case blocked
        case displace(RefitGroup)
    }

    public enum Completion: String {
        case cancelled
        case incomplete
        case occupantsMoved
        case preflightRejected

        public var shouldSnapDragged: Bool { self != .cancelled && self != .preflightRejected }
    }

    public enum Preflight: String, Sendable {
        case approved, rejected, retrySnap
    }

    public static func preflightAllowance(remaining: TimeInterval) -> TimeInterval {
        min(0.15, max(0, remaining))
    }

    public static func preflight(expected: CGRect, current: CGRect?, eligible: Bool?) -> Preflight {
        guard current == expected else { return .rejected }
        guard let eligible else { return .retrySnap }
        return eligible ? .approved : .rejected
    }

    public static func confirmedPartial(_ group: RefitGroup, frame: CGRect?,
                                        completed: [DesktopWindow.Identity: CGRect],
                                        onScreen: [DesktopWindow]) -> (WindowRefit, CGRect)? {
        guard let frame, frame != group.expected, frame.origin == group.target.origin else { return nil }
        let observed = Set(onScreen.filter { $0.layer == 0 && $0.frame == frame }.map(\.identity))
        let jobs = group.jobs.filter { completed[$0.window] == nil && observed.contains($0.window) }
        guard jobs.count == 1, let job = jobs.first else { return nil }
        return (job, frame)
    }

    public static func plan(dragged: DesktopWindow.Identity, from source: Zone?, to destination: Zone,
                            destinationZones: [ZoneFrame], frontToBack: [DesktopWindow],
                            recorded: [DesktopWindow.Identity: SnappedFrame], manual: Set<DesktopWindow.Identity>,
                            ownPID: Int32, enabled: Bool, option: Bool) -> Plan {
        guard enabled, !option else { return .none }
        guard !manual.contains(dragged), let source,
              source.id != destination.id || source.monitor != destination.monitor else { return .snapOnly }

        func occupantPlacement(_ window: DesktopWindow) -> SnappedFrame? {
            guard window.identity != dragged, window.identity.pid != ownPID,
                  let snapped = SplitResize.snapped(window: window, zones: destinationZones,
                                                    recorded: recorded[window.identity],
                                                    excluded: manual.contains(window.identity)),
                  snapped.zone == destination.id else { return nil }
            return snapped
        }

        guard let occupant = frontToBack.first(where: { occupantPlacement($0) != nil }) else { return .snapOnly }
        let peers = frontToBack.filter {
            $0.identity != dragged && $0.identity.pid == occupant.identity.pid && $0.frame == occupant.frame
        }
        let jobs = peers.compactMap { window -> WindowRefit? in
            guard let placement = occupantPlacement(window) else { return nil }
            return WindowRefit(window: window.identity, expected: window.frame, target: source.frame,
                               zone: source.id, monitor: source.monitor, originalSize: placement.originalSize)
        }
        guard jobs.count == peers.count else { return .blocked }
        return .displace(RefitGroup(jobs: jobs))
    }

    public static func completion(moved: Int, requested: Int, canContinue: Bool,
                                  preflight: Preflight = .approved) -> Completion {
        guard canContinue else { return .cancelled }
        if preflight == .rejected { return .preflightRejected }
        return moved == requested ? .occupantsMoved : .incomplete
    }

    public static func shouldRaise(window: DesktopWindow.Identity, expected: CGRect, in zone: CGRect,
                                   excluding dragged: DesktopWindow.Identity, frontToBack: [DesktopWindow]) -> Bool {
        guard let index = frontToBack.firstIndex(where: {
            $0.identity == window && $0.layer == 0 && $0.frame == expected
        }) else { return false }
        return frontToBack[..<index].contains {
            $0.identity != dragged && $0.layer == 0 && !$0.frame.intersection(zone).isEmpty
        }
    }

    public static func shouldRaiseGroup(_ group: RefitGroup, completed: [CGRect],
                                        excluding dragged: DesktopWindow.Identity,
                                        frontToBack: [DesktopWindow]) -> Bool {
        guard completed.count == group.jobs.count, let actual = completed.first,
              actual.origin == group.target.origin, completed.allSatisfy({ $0 == actual }) else { return false }
        let members = frontToBack.filter { group.identities.contains($0.identity) && $0.layer == 0 && $0.frame == actual }
        guard members.count == group.jobs.count, let front = members.first else { return false }
        return shouldRaise(window: front.identity, expected: actual, in: group.target,
                           excluding: dragged, frontToBack: frontToBack)
    }
}

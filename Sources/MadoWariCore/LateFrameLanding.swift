import CoreGraphics
import Foundation

public enum LateFrameLanding {
    public enum Outcome: Equatable {
        case reached
        case sizeLimited(CGRect)
        case missed(CGRect?)
        case cancelled(CGRect?)
    }

    public static func poll(target: CGRect, now: () -> TimeInterval, cancelled: () -> Bool,
                            sample: () -> CGRect?, wait: (TimeInterval) -> Void) -> Outcome {
        let deadline = now() + 0.3
        var last: CGRect?
        while !cancelled() {
            guard now() < deadline else { break }
            let frame = sample()
            guard !cancelled() else { return .cancelled(last) }
            if let frame {
                if frame == target { return .reached }
                last = frame
            }
            let remaining = deadline - now()
            if remaining > 0 { wait(min(0.02, remaining)) }
        }
        if cancelled() { return .cancelled(last) }
        if let last, last.origin == target.origin { return .sizeLimited(last) }
        return .missed(last)
    }
}

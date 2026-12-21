import CoreGraphics
import Foundation

public enum MenuBarIndicator: String {
    case normal = "▦"
    case warning = "▦!"
    case paused = "▦⏸"

    public static func resolve(permission: Bool?, failed: Bool, paused: Bool) -> Self {
        if permission != true || failed { return .warning }
        return paused ? .paused : .normal
    }
}

public enum SettingsUndoDestination: Equatable {
    case text, layout, unavailable

    public static func resolve(settingsIsKey: Bool, editingText: Bool) -> Self {
        guard settingsIsKey else { return .unavailable }
        return editingText ? .text : .layout
    }
}

public enum SizeFieldSubmission: Equatable {
    case unchanged, invalid, points(CGFloat)

    public static func parse(_ text: String, displayed: String, percent: Bool,
                             axisLength: CGFloat) -> Self {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != displayed else { return .unchanged }
        guard let value = Double(trimmed) ?? (try? Double(trimmed, format: .number)),
              value.isFinite, value > 0 else { return .invalid }
        let points = (percent ? CGFloat(value) / 100 * axisLength : CGFloat(value)).rounded()
        return points.isFinite && points > 0 ? .points(points) : .invalid
    }
}

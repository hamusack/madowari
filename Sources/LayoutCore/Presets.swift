import Foundation

public enum LayoutPreset: Sendable {
    case fiveZones, twoRows, two, three, four, six, eight

    public func makeLayout() throws -> Layout {
        switch self {
        case .fiveZones: return try Self.grid(columnWidths: [0.25, 0.5, 0.25], rowCounts: [1, 2, 2])
        case .twoRows: return try Self.grid(columnWidths: [1], rowCounts: [2])
        case .two: return try Self.grid(columnWidths: [0.5, 0.5], rowCounts: [1, 1])
        case .three: return try Self.grid(columnWidths: [1.0 / 3, 1.0 / 3, 1.0 / 3], rowCounts: [1, 1, 1])
        case .four: return try Self.grid(columnWidths: [0.5, 0.5], rowCounts: [2, 2])
        case .six: return try Self.grid(columnWidths: [1.0 / 3, 1.0 / 3, 1.0 / 3], rowCounts: [2, 2, 2])
        case .eight: return try Self.grid(columnWidths: [0.25, 0.25, 0.25, 0.25], rowCounts: [2, 2, 2, 2])
        }
    }

    /// Widths are positive fractions summing to one. Each column's rows are equal.
    public static func grid(columnWidths: [Double], rowCounts: [Int]) throws -> Layout {
        guard !rowCounts.isEmpty, columnWidths.count == rowCounts.count,
              rowCounts.allSatisfy({ $0 > 0 }),
              columnWidths.allSatisfy({ $0 > 0 && $0 <= 1 }),
              abs(columnWidths.reduce(0, +) - 1) <= 1e-12 else { throw LayoutError.invalidPreset }
        let columns: [Layout.Node] = rowCounts.map { count in
            if count == 1 { return .zone(UUID()) }
            let rows = (0..<count).map { _ in Layout.Node.zone(UUID()) }
            return .split(axis: .rows, children: rows,
                          ratios: Array(repeating: 1.0 / Double(count), count: count))
        }
        if columns.count == 1 { return try Layout(root: columns[0]) }
        return try Layout(root: .split(axis: .columns, children: columns, ratios: columnWidths))
    }
}

import Foundation
import Darwin
import LayoutCore

public struct DisplayIdentity: Codable, Hashable, Sendable {
    public let uuid: String?
    public let vendor: UInt32
    public let product: UInt32
    public let serial: UInt32
    public let name: String
    public let width: Int
    public let height: Int

    public init(uuid: String?, vendor: UInt32, product: UInt32, serial: UInt32,
                name: String, width: Int, height: Int) {
        self.uuid = uuid
        self.vendor = vendor
        self.product = product
        self.serial = serial
        self.name = name
        self.width = width
        self.height = height
    }
}

public struct NamedLayout: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var layout: Layout

    public init(id: UUID = UUID(), name: String, layout: Layout) {
        self.id = id
        self.name = name
        self.layout = layout
    }
}

public struct MonitorLayouts: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var identity: DisplayIdentity
    public var layouts: [NamedLayout]
    public private(set) var activeLayoutID: UUID
    public private(set) var adjusted: Layout?

    public init(identity: DisplayIdentity, initial: NamedLayout) {
        self.id = UUID()
        self.identity = identity
        self.layouts = [initial]
        self.activeLayoutID = initial.id
    }

    public var active: NamedLayout? { layouts.first { $0.id == activeLayoutID } }
    public var effective: Layout? { adjusted ?? active?.layout }

    @discardableResult public mutating func activate(_ id: UUID) -> Bool {
        guard layouts.contains(where: { $0.id == id }) else { return false }
        if activeLayoutID != id { adjusted = nil }
        activeLayoutID = id
        return true
    }

    @discardableResult public mutating func adjust(_ layout: Layout) -> Bool {
        guard let active, Self.sameStructure(active.layout.root, layout.root) else { return false }
        adjusted = layout
        return true
    }

    public mutating func resetRatios() { adjusted = nil }

    fileprivate var isValid: Bool {
        !layouts.isEmpty && Set(layouts.map(\.id)).count == layouts.count
            && layouts.allSatisfy { !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            && active.map { base in adjusted.map { Self.sameStructure(base.layout.root, $0.root) } ?? true } == true
    }

    private static func sameStructure(_ lhs: Layout.Node, _ rhs: Layout.Node) -> Bool {
        switch (lhs, rhs) {
        case let (.zone(a), .zone(b)): return a == b
        case let (.split(axisA, childrenA, _), .split(axisB, childrenB, _)):
            return axisA == axisB && childrenA.count == childrenB.count
                && zip(childrenA, childrenB).allSatisfy { sameStructure($0, $1) }
        default: return false
        }
    }
}

public struct LayoutConfig: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public private(set) var version = Self.currentVersion
    public var monitors: [MonitorLayouts]

    public init(monitors: [MonitorLayouts] = []) { self.monitors = monitors }

    fileprivate var isValid: Bool {
        version == Self.currentVersion && Set(monitors.map(\.id)).count == monitors.count
            && monitors.allSatisfy(\.isValid)
    }
}

public enum MonitorMatching {
    private static let rules: [@Sendable (DisplayIdentity, DisplayIdentity) -> Bool] = [
        { $0.uuid != nil && $0.uuid == $1.uuid },
        { $0.serial != 0 && $0.vendor == $1.vendor && $0.product == $1.product && $0.serial == $1.serial },
        { $0.name == $1.name && $0.width == $1.width && $0.height == $1.height },
    ]

    /// Require a unique pairing among the remaining displays and records at each priority.
    public static func match(_ displays: [DisplayIdentity], to records: [MonitorLayouts]) -> [Int: UUID] {
        var result: [Int: UUID] = [:]
        var available = records
        for rule in rules {
            let unmatched = displays.indices.filter { result[$0] == nil }
            var pairs: [Int: UUID] = [:]
            for index in unmatched {
                let candidates = available.filter { rule(displays[index], $0.identity) }
                if candidates.count == 1, let record = candidates.first,
                   unmatched.filter({ rule(displays[$0], record.identity) }).count == 1 {
                    pairs[index] = record.id
                }
            }
            result.merge(pairs) { existing, _ in existing }
            let used = Set(pairs.values)
            available.removeAll { used.contains($0.id) }
        }
        return result
    }

    public static func canRegister(_ display: DisplayIdentity, among displays: [DisplayIdentity],
                                   records: [MonitorLayouts]) -> Bool {
        guard displays.filter({ $0 == display }).count == 1 else { return false }
        if let uuid = display.uuid {
            return displays.filter { $0.uuid == uuid }.count == 1 && !records.contains { $0.identity.uuid == uuid }
        }
        // Adding an indistinguishable record would only make a future lookup more ambiguous.
        return !records.contains { record in rules.contains { $0(display, record.identity) } }
    }
}

public struct LayoutConfigStore: Sendable {
    public enum Source: Equatable, Sendable {
        case primary, previous, defaults, recoveredDefaults, newerVersion
    }

    public enum StoreError: Error, Equatable, Sendable {
        case newerVersion
        case invalidConfig
    }

    public let url: URL
    public var previousURL: URL { url.deletingPathExtension().appendingPathExtension("previous.json") }

    public init(url: URL) { self.url = url }

    private enum FileState {
        case missing, invalid, newer
        case valid(LayoutConfig, Data)
    }

    private struct Header: Decodable { let version: Int }

    private func read(_ url: URL) -> FileState {
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            let version = try decoder.decode(Header.self, from: data).version
            if version > LayoutConfig.currentVersion { return .newer }
            let config = try decoder.decode(LayoutConfig.self, from: data)
            return config.isValid ? .valid(config, data) : .invalid
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .missing
        } catch {
            return .invalid
        }
    }

    public func load() -> (config: LayoutConfig, source: Source) {
        let primary = read(url)
        if case let .valid(config, _) = primary { return (config, .primary) }
        let previous = read(previousURL)
        if case .newer = primary {
            if case let .valid(config, _) = previous { return (config, .newerVersion) }
            return (LayoutConfig(), .newerVersion)
        }
        if case .newer = previous { return (LayoutConfig(), .newerVersion) }
        if case let .valid(config, _) = previous { return (config, .previous) }
        if case .missing = primary, case .missing = previous { return (LayoutConfig(), .defaults) }
        return (LayoutConfig(), .recoveredDefaults)
    }

    public func save(_ config: LayoutConfig) throws {
        guard config.isValid else { throw StoreError.invalidConfig }
        let primary = read(url)
        let previous = read(previousURL)
        if case .newer = primary { throw StoreError.newerVersion }
        if case .newer = previous { throw StoreError.newerVersion }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let staged = directory.appendingPathComponent(".config-\(UUID().uuidString).tmp")
        let backup = directory.appendingPathComponent(".config-previous-\(UUID().uuidString).tmp")
        var preserveBackup = false
        defer {
            try? FileManager.default.removeItem(at: staged)
            if !preserveBackup { try? FileManager.default.removeItem(at: backup) }
        }
        try data.write(to: staged, options: .withoutOverwriting)
        if case .invalid = primary { try preserve(url) }
        if case let .valid(_, oldData) = primary {
            if case .invalid = previous { try preserve(previousURL) }
            try oldData.write(to: backup, options: .withoutOverwriting)
            try install(staged, at: url)
            do {
                try install(backup, at: previousURL)
            } catch {
                // A failed atomic rename leaves the old primary in the staged backup.
                preserveBackup = true
                try install(backup, at: url)
                throw error
            }
        } else {
            try install(staged, at: url)
        }
    }

    private func install(_ staged: URL, at destination: URL) throws {
        try staged.withUnsafeFileSystemRepresentation { source in
            try destination.withUnsafeFileSystemRepresentation { target in
                guard let source, let target else { throw CocoaError(.fileWriteInvalidFileName) }
                guard rename(source, target) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
    }

    private func preserve(_ original: URL) throws {
        let archive = original.deletingPathExtension().appendingPathExtension("unreadable-\(UUID().uuidString).json")
        try FileManager.default.copyItem(at: original, to: archive)
    }
}

import Foundation
import CoreGraphics
import Observation
import MadoWariCore

@MainActor @Observable final class LayoutCatalog {
    struct Connected: Identifiable, Equatable {
        let id: UUID
        let name: String
        let area: CGRect
    }

    private(set) var config: LayoutConfig
    private(set) var connected: [Connected] = []
    private(set) var message: String?
    private(set) var saveError: String?
    private let store: LayoutConfigStore?

    init(store: LayoutConfigStore) {
        self.store = store
        let result = store.load()
        config = result.config
        switch result.source {
        case .primary, .defaults: message = nil
        case .previous: message = "設定を読み込めなかったため、前回の設定を使用中"
        case .recoveredDefaults: message = "設定を読み込めなかったため、初期設定を使用中"
        case .newerVersion: message = "新しいバージョンの設定ファイルを保護中"
        }
    }

    init(preview: LayoutConfig, connected: [Connected]) {
        store = nil
        config = preview
        self.connected = connected
    }

    static func live() -> LayoutCatalog {
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MadoWari", isDirectory: true)
        return LayoutCatalog(store: LayoutConfigStore(url: folder.appendingPathComponent("config.json")))
    }

    func displayIDs(for displays: [Display]) -> [Int: UUID] {
        MonitorMatching.match(displays.map(\.identity), to: config.monitors)
    }

    func configured(_ displays: [Display]) -> [Display] {
        let ids = displayIDs(for: displays)
        return displays.enumerated().map { index, raw in
            var display = raw
            if let id = ids[index], let effective = monitor(id)?.effective { display.layout = effective }
            return display
        }
    }

    func monitor(_ id: UUID) -> MonitorLayouts? { config.monitors.first { $0.id == id } }

    func reconcile(_ displays: [Display]) {
        let identities = displays.map(\.identity)
        let matches = displayIDs(for: displays)
        var next = config
        for (index, display) in displays.enumerated() {
            if let id = matches[index], let slot = next.monitors.firstIndex(where: { $0.id == id }) {
                next.monitors[slot].identity = display.identity
            } else if MonitorMatching.canRegister(display.identity, among: identities, records: next.monitors) {
                next.monitors.append(MonitorLayouts(identity: display.identity,
                                                    initial: NamedLayout(name: "標準", layout: display.layout)))
            }
        }
        if next != config {
            config = next
            persist(next)
        }
        let resolved = displayIDs(for: displays)
        connected = displays.enumerated().compactMap { index, display in
            guard let id = resolved[index] else { return nil }
            return Connected(id: id, name: display.identity.name, area: display.visible)
        }
    }

    @discardableResult func change(_ id: UUID, _ edit: (inout MonitorLayouts) -> Void) -> Bool {
        var next = config
        guard let index = next.monitors.firstIndex(where: { $0.id == id }) else { return false }
        edit(&next.monitors[index])
        if next == config { return true }
        guard persist(next) else { return false }
        config = next
        return true
    }

    @discardableResult private func persist(_ next: LayoutConfig) -> Bool {
        do {
            try store?.save(next)
            saveError = nil
            return true
        } catch LayoutConfigStore.StoreError.newerVersion {
            saveError = "新しいバージョンの設定ファイルは変更できません。"
        } catch {
            saveError = "分割設定を保存できませんでした。"
        }
        return false
    }
}

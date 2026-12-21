import AppKit
import LayoutCore
import MadoWariCore
import Observation
import SwiftUI

enum SplitTemplate: String, CaseIterable, Identifiable {
    case single, fiveZones, twoRows, portraitWide, portraitThree, two, three, four, six, eight
    var id: Self { self }

    var title: String {
        switch self {
        case .single: "全面"
        case .fiveZones: "横長・5区画（1・2・2段）"
        case .twoRows: "上下2段（均等）"
        case .portraitWide: "上下2段（60・40%）"
        case .portraitThree: "上下3段"
        case .two: "左右2列"
        case .three: "左右3列"
        case .four: "4区画（2列×2段）"
        case .six: "6区画（3列×2段）"
        case .eight: "8区画（4列×2段）"
        }
    }

    func makeLayout() throws -> LayoutCore.Layout {
        switch self {
        case .single: return LayoutCore.Layout()
        case .portraitWide:
            return try LayoutCore.Layout(root: .split(axis: .rows, children: [.zone(UUID()), .zone(UUID())],
                                           ratios: [0.6, 0.4]))
        case .portraitThree: return try LayoutPreset.grid(columnWidths: [1], rowCounts: [3])
        case .fiveZones: return try LayoutPreset.fiveZones.makeLayout()
        case .twoRows: return try LayoutPreset.twoRows.makeLayout()
        case .two: return try LayoutPreset.two.makeLayout()
        case .three: return try LayoutPreset.three.makeLayout()
        case .four: return try LayoutPreset.four.makeLayout()
        case .six: return try LayoutPreset.six.makeLayout()
        case .eight: return try LayoutPreset.eight.makeLayout()
        }
    }
}

@MainActor @Observable final class SettingsModel {
    let catalog: LayoutCatalog
    private let onSave: (UUID, MonitorLayouts, MonitorLayouts) -> Void
    private(set) var monitorID: UUID?
    private(set) var layoutID: UUID?
    private(set) var working: MonitorLayouts?
    private var saved: MonitorLayouts?
    private var lastArea = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    private(set) var draft: LayoutDraft?
    var selectedZone: UUID?
    var error: String?

    init(catalog: LayoutCatalog, onSave: @escaping (UUID, MonitorLayouts, MonitorLayouts) -> Void = { _, _, _ in }) {
        self.catalog = catalog
        self.onSave = onSave
        selectInitial()
    }

    var isDirty: Bool { working != saved || draft?.isDirty == true }
    var connected: Bool { catalog.connected.contains { $0.id == monitorID } }
    var area: CGRect {
        let size = catalog.connected.first { $0.id == monitorID }?.area.size ?? lastArea.size
        return CGRect(origin: .zero, size: size)
    }
    var editor: LayoutEditor { LayoutEditor(area: area) }
    var frames: [ZoneFrame] { draft?.current.frames(in: area) ?? [] }
    var selectedFrame: CGRect? { frames.first { $0.id == selectedZone }?.rect }
    var layoutName: String { working?.layouts.first { $0.id == layoutID }?.name ?? "" }
    var neighbors: [UUID] {
        guard let layout = draft?.current, let selectedZone else { return [] }
        return editor.adjacentZones(layout, to: selectedZone)
    }

    func selectInitial() {
        guard monitorID == nil, let first = catalog.connected.first else { return }
        load(first.id)
    }

    func refreshConnected() {
        selectInitial()
        if let area = catalog.connected.first(where: { $0.id == monitorID })?.area { lastArea = area }
    }

    func refreshSaved() {
        if !isDirty, let monitorID { load(monitorID, layout: layoutID) }
    }

    private func load(_ id: UUID, layout: UUID? = nil) {
        guard let monitor = catalog.monitor(id) else { return }
        if let area = catalog.connected.first(where: { $0.id == id })?.area { lastArea = area }
        monitorID = id
        working = monitor
        saved = monitor
        select(monitor.layouts.first { $0.id == layout } ?? monitor.active ?? monitor.layouts[0])
        error = nil
    }

    private func select(_ entry: NamedLayout) {
        layoutID = entry.id
        draft = LayoutDraft(entry.layout)
        selectedZone = entry.layout.frames(in: area).first?.id
    }

    func confirmDiscard() -> Bool {
        guard isDirty else { return true }
        let alert = NSAlert()
        alert.messageText = "保存していない変更があります"
        alert.informativeText = "変更を破棄して続けますか？"
        alert.addButton(withTitle: "編集を続ける")
        alert.addButton(withTitle: "破棄する")
        return alert.runModal() == .alertSecondButtonReturn
    }

    func chooseMonitor(_ id: UUID) {
        guard id != monitorID, confirmDiscard() else { return }
        load(id)
    }

    func chooseLayout(_ id: UUID) {
        guard let monitorID, id != layoutID, confirmDiscard() else { return }
        load(monitorID, layout: id)
    }

    func rename(_ name: String) {
        if let index = working?.layouts.firstIndex(where: { $0.id == layoutID }) {
            working?.layouts[index].name = name
        }
    }

    private func addLayout(name: String, layout: LayoutCore.Layout) {
        let used = Set(working?.layouts.map(\.name) ?? [])
        var unique = name
        var suffix = 2
        while used.contains(unique) {
            unique = "\(name) \(suffix)"
            suffix += 1
        }
        let entry = NamedLayout(name: unique, layout: layout)
        working?.layouts.append(entry)
        select(entry)
    }

    func create(_ template: SplitTemplate) {
        guard let monitorID, let layout = try? template.makeLayout() else { return }
        guard layout.frames(in: area).allSatisfy({
            $0.rect.width >= editor.minimum.width && $0.rect.height >= editor.minimum.height
        }) else {
            error = "このひな形では最小サイズに満たない区画ができるため、作成できません。"
            return
        }
        guard confirmDiscard() else { return }
        load(monitorID, layout: layoutID)
        addLayout(name: template.title, layout: layout)
    }

    func duplicate() {
        guard let monitorID, let layoutID, confirmDiscard(),
              let entry = catalog.monitor(monitorID)?.layouts.first(where: { $0.id == layoutID }) else { return }
        func copy(_ node: LayoutCore.Layout.Node) -> LayoutCore.Layout.Node {
            switch node {
            case .zone: return .zone(UUID())
            case let .split(axis, children, ratios):
                return .split(axis: axis, children: children.map(copy), ratios: ratios)
            }
        }
        load(monitorID, layout: layoutID)
        if let layout = try? LayoutCore.Layout(root: copy(entry.layout.root)) {
            addLayout(name: "\(entry.name) のコピー", layout: layout)
        }
    }

    func delete() {
        guard let monitorID, let layoutID, (working?.layouts.count ?? 0) > 1, confirmDiscard() else { return }
        load(monitorID, layout: layoutID)
        guard var next = working, next.layouts.count > 1 else { return }
        next.layouts.removeAll { $0.id == layoutID }
        let entry = next.active ?? next.layouts[0]
        next.activate(entry.id)
        working = next
        select(entry)
    }

    @discardableResult func save() -> Bool {
        guard let monitorID, let layoutID, var next = working, let draft,
              let index = next.layouts.firstIndex(where: { $0.id == layoutID }) else { return false }
        let name = next.layouts[index].name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            error = "分割の名前を入力してください。"
            return false
        }
        next.layouts[index].name = name
        next.layouts[index].layout = draft.current
        next.activate(layoutID)
        let before = catalog.monitor(monitorID)
        guard catalog.change(monitorID, { monitor in
            next.identity = monitor.identity
            next.resetRatios()
            if !draft.isDirty, monitor.activeLayoutID == next.activeLayoutID, let adjusted = monitor.adjusted {
                next.adjust(adjusted)
            }
            monitor = next
        }) else {
            error = catalog.saveError ?? "分割を保存できませんでした。"
            return false
        }
        load(monitorID, layout: layoutID)
        if let before, let after = catalog.monitor(monitorID) { onSave(monitorID, before, after) }
        return true
    }

    func discard() {
        if let monitorID { load(monitorID, layout: layoutID) }
    }

    func discardAfterConfirmation() {
        if confirmDiscard() { discard() }
    }

    func edit(_ operation: (LayoutCore.Layout) throws -> LayoutCore.Layout) {
        guard let layout = draft?.current else { return }
        do {
            draft?.edit(try operation(layout))
            error = nil
            normalizeSelection()
        } catch {
            self.error = "区画の最小サイズは幅240 pt、高さ160 ptです。現在の分割に収まる値を指定してください。"
        }
    }

    func split(_ axis: LayoutCore.Axis) {
        guard let selectedZone else { return }
        edit { try editor.split($0, zone: selectedZone, axis: axis) }
    }

    func merge(_ neighbor: UUID) {
        guard let selectedZone else { return }
        edit { try editor.merge($0, zone: selectedZone, with: neighbor) }
    }

    func equalize() {
        guard let selectedZone else { return }
        edit { try editor.equalizeSiblings($0, of: selectedZone) }
    }

    func setSize(_ axis: LayoutCore.Axis, text: String, displayed: String, percent: Bool) {
        guard let selectedZone else { return }
        let length = axis == .columns ? area.width : area.height
        switch SizeFieldSubmission.parse(text, displayed: displayed, percent: percent, axisLength: length) {
        case .unchanged: return
        case .invalid:
            error = "正の数値を入力してください。"
        case let .points(points):
            edit { try editor.setSize($0, zone: selectedZone, axis: axis, size: .points(points)) }
        }
    }

    func moveBoundary(_ id: LayoutEditor.Boundary.ID, to position: Double, snap: Bool) {
        guard let layout = draft?.boundaryStart,
              let boundary = editor.boundaries(in: layout).first(where: { $0.id == id }) else { return }
        draft?.previewBoundary(editor.moveBoundaryClamped(layout, boundary: boundary, to: position,
                                                          snapTolerance: snap ? 0.02 : 0))
        error = nil
    }

    func finishBoundary() { draft?.finishBoundary() }

    func undo() {
        draft?.undo()
        normalizeSelection()
    }

    func redo() {
        draft?.redo()
        normalizeSelection()
    }

    private func normalizeSelection() {
        if selectedFrame == nil { selectedZone = frames.first?.id }
    }
}

@MainActor private final class SettingsHostWindow: NSWindow {
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        guard super.makeFirstResponder(responder) else { return false }
        if let editor = firstResponder as? NSTextView, editor.isFieldEditor {
            editor.allowsUndo = true
        }
        return true
    }
}

@MainActor final class SettingsWindow: NSObject, NSWindowDelegate, NSMenuItemValidation {
    private let model: SettingsModel
    private var window: NSWindow?

    init(catalog: LayoutCatalog, onSave: @escaping (UUID, MonitorLayouts, MonitorLayouts) -> Void) {
        model = SettingsModel(catalog: catalog, onSave: onSave)
    }

    func show() {
        model.refreshConnected()
        model.refreshSaved()
        if window == nil {
            let window = SettingsHostWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 680),
                                            styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                            backing: .buffered, defer: false)
            window.title = "分割設定"
            window.contentMinSize = NSSize(width: 900, height: 610)
            window.contentView = NSHostingView(rootView: SettingsView(model: model))
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            self.window = window
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        closeDraft()
    }

    func closeDraft() -> Bool {
        guard model.confirmDiscard() else { return false }
        model.discard()
        return true
    }

    private var textEditor: NSTextView? {
        guard let view = window?.firstResponder as? NSTextView, view.isEditable else { return nil }
        return view
    }

    private var undoDestination: SettingsUndoDestination {
        SettingsUndoDestination.resolve(settingsIsKey: window?.isKeyWindow == true, editingText: textEditor != nil)
    }

    @objc func undo(_ sender: Any?) {
        switch undoDestination {
        case .text: textEditor?.undoManager?.undo()
        case .layout: model.undo()
        case .unavailable: break
        }
    }

    @objc func redo(_ sender: Any?) {
        switch undoDestination {
        case .text: textEditor?.undoManager?.redo()
        case .layout: model.redo()
        case .unavailable: break
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let isUndo = item.action == #selector(undo(_:))
        switch undoDestination {
        case .text:
            let manager = textEditor?.undoManager
            return (isUndo ? manager?.canUndo : manager?.canRedo) == true
        case .layout:
            let draft = model.draft
            return (isUndo ? draft?.canUndo : draft?.canRedo) == true
        case .unavailable: return false
        }
    }
}

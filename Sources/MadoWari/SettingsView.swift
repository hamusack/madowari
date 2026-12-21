import AppKit
import LayoutCore
import SwiftUI

struct SettingsView: View {
    @Bindable var model: SettingsModel
    var rendering = false
    @State private var percent = true
    @State private var width = ""
    @State private var height = ""

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 232)
            Divider()
            if model.draft != nil {
                editor
            } else {
                ContentUnavailableView("編集できる画面がありません", systemImage: "display",
                                       description: Text("モニターが接続されると、ここで分割を編集できます。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: model.catalog.connected) { _, _ in model.refreshConnected() }
        .onChange(of: model.catalog.config) { _, _ in model.refreshSaved() }
        .onChange(of: model.selectedZone, initial: true) { _, _ in updateSizeFields() }
        .onChange(of: model.selectedFrame) { _, _ in updateSizeFields() }
        .onChange(of: percent) { _, _ in updateSizeFields() }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("モニター", selection: Binding(get: { model.monitorID }, set: {
                if let id = $0 { model.chooseMonitor(id) }
            })) {
                if model.monitorID == nil { Text("未接続").tag(nil as UUID?) }
                if let id = model.monitorID, !model.connected {
                    Text("\(model.working?.identity.name ?? "")（未接続）").tag(Optional(id))
                }
                ForEach(model.catalog.connected) { display in
                    Text(display.name).tag(Optional(display.id))
                }
            }
            .accessibilityLabel("編集するモニター")

            Text("分割").font(.headline)
            if rendering {
                layoutRows
                Spacer(minLength: 0)
            } else {
                ScrollView { layoutRows }
            }

            Menu("ひな形から作成") {
                ForEach(SplitTemplate.allCases) { template in
                    Button(template.title) { model.create(template) }
                }
            }
            .disabled(model.monitorID == nil)

            HStack {
                Button("複製", action: model.duplicate)
                    .accessibilityLabel("選択した分割を複製")
                    .disabled(model.layoutID == nil)
                Button("削除", role: .destructive, action: model.delete)
                    .accessibilityLabel("選択した分割を削除")
                    .disabled((model.working?.layouts.count ?? 0) <= 1)
                    .help("モニターごとに分割を1件以上残してください。")
            }
            Button("この分割を使う") { model.save() }
                .disabled(model.layoutID == nil || model.isDirty)
        }
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var layoutRows: some View {
        let activeID = model.monitorID.flatMap { model.catalog.monitor($0)?.activeLayoutID }
        return VStack(spacing: 3) {
            ForEach(model.working?.layouts ?? []) { entry in
                Button { model.chooseLayout(entry.id) } label: {
                    HStack {
                        Text(entry.name.isEmpty ? "名称未設定" : entry.name).lineLimit(1)
                        Spacer()
                        if activeID == entry.id { Image(systemName: "checkmark").accessibilityHidden(true) }
                    }
                    .padding(.horizontal, 8).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(model.layoutID == entry.id ? Color.accentColor.opacity(0.17) : .clear,
                                in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(model.layoutID == entry.id ? .isSelected : [])
            }
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("名前").accessibilityHidden(true)
                Group {
                    if rendering {
                        previewField(model.layoutName)
                    } else {
                        TextField("分割の名前", text: Binding(get: { model.layoutName }, set: model.rename))
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("分割の名前")
                    }
                }
                .frame(maxWidth: 300)
                Spacer()
                Button { model.undo() } label: { Label("取り消し", systemImage: "arrow.uturn.backward") }
                    .disabled(model.draft?.canUndo != true)
                Button { model.redo() } label: { Label("やり直し", systemImage: "arrow.uturn.forward") }
                    .disabled(model.draft?.canRedo != true)
            }
            if !model.connected {
                Label("モニターが外れています。編集中の分割は保持されています。", systemImage: "display")
                    .foregroundStyle(.secondary)
            }
            SplitCanvas(model: model)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel("モニターの区画")
            HStack(spacing: 8) {
                Button("左右に分ける") { model.split(.columns) }.disabled(model.selectedZone == nil)
                Button("上下に分ける") { model.split(.rows) }.disabled(model.selectedZone == nil)
                Menu("隣とまとめる") {
                    ForEach(model.neighbors, id: \.self) { id in
                        if let index = model.frames.firstIndex(where: { $0.id == id }) {
                            Button("区画 \(index + 1) とまとめる") { model.merge(id) }
                        }
                    }
                }
                .disabled(model.neighbors.isEmpty)
                .help("同じ分割に属する隣の区画を選びます。")
                Button("均等にする", action: model.equalize).disabled(model.frames.count < 2)
                Spacer(minLength: 0)
            }
            if model.neighbors.isEmpty {
                Text("同じ分割から生まれた隣の区画がないため、まとめられません。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Group {
                    if rendering {
                        HStack(spacing: 0) {
                            previewField("%").background(Color.accentColor.opacity(0.16))
                            previewField("pt")
                        }
                    } else {
                        Picker("単位", selection: $percent) {
                            Text("%").tag(true)
                            Text("pt").tag(false)
                        }
                        .pickerStyle(.segmented)
                    }
                }
                .frame(width: 112)
                Text("幅").accessibilityHidden(true)
                sizeField(.columns, label: "幅", value: $width)
                Text("高さ").accessibilityHidden(true)
                sizeField(.rows, label: "高さ", value: $height)
                Text(percent ? "可視領域に対する割合。Returnで反映" : "Returnで反映")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .disabled(model.selectedZone == nil)
            Divider()
            HStack {
                if let error = model.error {
                    Text(error).font(.caption).foregroundStyle(Color.red)
                }
                Spacer(minLength: 0)
                Button("変更を破棄", action: model.discardAfterConfirmation).disabled(!model.isDirty)
                Button("保存して使う") { model.save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.isDirty)
            }
        }
        .padding(16)
    }

    // ImageRenderer cannot draw the AppKit-backed text fields.
    private func previewField(_ value: String) -> some View {
        Text(value).lineLimit(1)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 4))
            .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(Color.secondary.opacity(0.3)) }
    }

    private func sizeField(_ axis: LayoutCore.Axis, label: String, value: Binding<String>) -> some View {
        Group {
            if rendering {
                previewField(sizeText(axis))
            } else {
                TextField(label, text: value)
                    .accessibilityLabel("区画の\(label)（\(percent ? "パーセント" : "ポイント" )）")
                    .onSubmit { model.setSize(axis, text: value.wrappedValue, displayed: sizeText(axis), percent: percent) }
            }
        }
        .frame(width: 72)
    }

    private func updateSizeFields() {
        width = sizeText(.columns)
        height = sizeText(.rows)
    }

    private func sizeText(_ axis: LayoutCore.Axis) -> String {
        guard let rect = model.selectedFrame else { return "" }
        let points = axis == .columns ? rect.width : rect.height
        let length = axis == .columns ? model.area.width : model.area.height
        return percent ? Double(points / length * 100).formatted(.number.precision(.fractionLength(0...1))) : String(Int(points))
    }
}

private struct SplitCanvas: View {
    let model: SettingsModel

    var body: some View {
        GeometryReader { proxy in
            let area = model.area
            let scale = max(0.01, min((proxy.size.width - 24) / area.width, (proxy.size.height - 24) / area.height))
            ZStack(alignment: .topLeading) {
                ForEach(Array(model.frames.enumerated()), id: \.element.id) { index, zone in
                    zoneButton(zone, number: index + 1, scale: scale)
                }
                if let layout = model.draft?.current {
                    ForEach(model.editor.boundaries(in: layout)) { boundary in
                        handle(boundary, scale: scale)
                    }
                }
            }
            .frame(width: area.width * scale, height: area.height * scale)
            .coordinateSpace(.named("split-canvas"))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func zoneButton(_ zone: ZoneFrame, number: Int, scale: CGFloat) -> some View {
        let rect = zone.rect
        let selected = model.selectedZone == zone.id
        let width = Double(rect.width / model.area.width).formatted(.percent.precision(.fractionLength(0...1)))
        let height = Double(rect.height / model.area.height).formatted(.percent.precision(.fractionLength(0...1)))
        let points = "\(Int(rect.width)) × \(Int(rect.height)) pt"
        return Button { model.selectedZone = zone.id } label: {
            VStack(spacing: 2) {
                Text("\(number)").font(.headline)
                Text("\(width) × \(height)").font(.caption.monospacedDigit())
                Text(points).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.55)
            .padding(3)
            .frame(width: max(0, rect.width * scale - 2), height: max(0, rect.height * scale - 2))
            .background(selected ? Color.accentColor.opacity(0.20) : Color(nsColor: .windowBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 5))
            .overlay {
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(selected ? Color.accentColor : Color.secondary.opacity(0.35), lineWidth: selected ? 2 : 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("区画 \(number)、幅 \(width)、高さ \(height)、\(points)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .position(x: rect.midX * scale, y: rect.midY * scale)
    }

    private func handle(_ boundary: LayoutEditor.Boundary, scale: CGFloat) -> some View {
        let rect = boundary.parent
        let vertical = boundary.axis == .columns
        return Capsule()
            .fill(Color.secondary)
            .frame(width: vertical ? 4 : 22, height: vertical ? 22 : 4)
            .frame(width: vertical ? 12 : 30, height: vertical ? 30 : 12)
            .contentShape(Rectangle())
            .onHover { hovering in
                (hovering ? (vertical ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown) : NSCursor.arrow).set()
            }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("split-canvas"))
                .onChanged { value in
                    let offset = vertical ? value.location.x / scale - rect.minX : value.location.y / scale - rect.minY
                    let length = vertical ? rect.width : rect.height
                    model.moveBoundary(boundary.id, to: offset / length, snap: !NSEvent.modifierFlags.contains(.option))
                }
                .onEnded { _ in model.finishBoundary() })
            .accessibilityLabel(vertical ? "左右の境界" : "上下の境界")
            .accessibilityValue(boundary.position.formatted(.percent))
            .accessibilityAdjustableAction { direction in
                nudge(boundary, by: direction == .increment ? 0.01 : -0.01)
            }
            .focusable()
            .onKeyPress(.leftArrow) { vertical ? nudge(boundary, by: -0.01) : .ignored }
            .onKeyPress(.rightArrow) { vertical ? nudge(boundary, by: 0.01) : .ignored }
            .onKeyPress(.upArrow) { vertical ? .ignored : nudge(boundary, by: -0.01) }
            .onKeyPress(.downArrow) { vertical ? .ignored : nudge(boundary, by: 0.01) }
            .position(x: (vertical ? rect.minX + rect.width * boundary.position : rect.midX) * scale,
                      y: (vertical ? rect.midY : rect.minY + rect.height * boundary.position) * scale)
    }

    @discardableResult private func nudge(_ boundary: LayoutEditor.Boundary, by amount: Double) -> KeyPress.Result {
        model.moveBoundary(boundary.id, to: boundary.position + amount, snap: false)
        model.finishBoundary()
        return .handled
    }
}

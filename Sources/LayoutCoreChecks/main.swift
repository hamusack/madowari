import Foundation
import CoreGraphics
import LayoutCore
import MadoWariCore

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
}

func expect(_ condition: @autoclosure () throws -> Bool, _ message: String,
            line: UInt = #line) throws {
    guard try condition() else { throw CheckFailure(description: "line \(line): \(message)") }
}

func expectError(_ expected: LayoutError, _ action: () throws -> Void) throws {
    do {
        try action()
    } catch let error as LayoutError {
        try expect(error == expected, "expected \(expected), got \(error)")
        return
    }
    throw CheckFailure(description: "expected \(expected)")
}

struct Checks {
    var passed = 0
    var failed = 0

    mutating func run(_ name: String, _ action: () throws -> Void) {
        do {
            try action()
            passed += 1
            print("PASS \(name)")
        } catch {
            failed += 1
            print("FAIL \(name): \(error)")
        }
    }
}

var checks = Checks()
let wideArea = CGRect(x: 0, y: 0, width: 5120, height: 2160)
let portraitArea = CGRect(x: -1080, y: 0, width: 1080, height: 1920)

for (label, ax, appKit, primaryHeight): (String, CGRect, CGRect, CGFloat) in [
    ("Closed wide display", wideArea, wideArea, 2160),
    ("Closed portrait display", portraitArea, portraitArea.offsetBy(dx: 0, dy: 240), 2160),
    ("Open wide display", CGRect(x: -836, y: -2160, width: 5120, height: 2160),
     CGRect(x: -836, y: 982, width: 5120, height: 2160), 982),
    ("Open portrait display", CGRect(x: -1916, y: -2025, width: 1080, height: 1920),
     CGRect(x: -1916, y: 1087, width: 1080, height: 1920), 982),
] {
    checks.run("\(label) coordinates in both directions") {
        try expect(DisplayCoordinates.ax(fromAppKit: appKit, primaryHeight: primaryHeight) == ax, "AX frame")
        try expect(DisplayCoordinates.appKit(fromAX: ax, primaryHeight: primaryHeight) == appKit, "AppKit frame")
    }
}

let fiveZoneFrames = [
    CGRect(x: 0, y: 0, width: 1280, height: 2160),
    CGRect(x: 1280, y: 0, width: 2560, height: 1080),
    CGRect(x: 1280, y: 1080, width: 2560, height: 1080),
    CGRect(x: 3840, y: 0, width: 1280, height: 1080),
    CGRect(x: 3840, y: 1080, width: 1280, height: 1080),
]

checks.run("Wide display default on the full area") {
    let layout = try LayoutPreset.fiveZones.makeLayout()
    try expect(layout.frames(in: wideArea).map(\.rect) == fiveZoneFrames, "Wide display frames")
}

checks.run("Wide display default with a 25-point menu-bar inset") {
    let layout = try LayoutPreset.fiveZones.makeLayout()
    let area = CGRect(x: 0, y: 25, width: 5120, height: 2135)
    let expected = [
        CGRect(x: 0, y: 25, width: 1280, height: 2135),
        CGRect(x: 1280, y: 25, width: 2560, height: 1068),
        CGRect(x: 1280, y: 1093, width: 2560, height: 1067),
        CGRect(x: 3840, y: 25, width: 1280, height: 1068),
        CGRect(x: 3840, y: 1093, width: 1280, height: 1067),
    ]
    try expect(layout.frames(in: area).map(\.rect) == expected, "inset frames")
}

checks.run("Portrait display default at negative x") {
    let layout = try LayoutPreset.twoRows.makeLayout()
    let expected = [
        CGRect(x: -1080, y: 0, width: 1080, height: 960),
        CGRect(x: -1080, y: 960, width: 1080, height: 960),
    ]
    try expect(layout.frames(in: portraitArea).map(\.rect) == expected, "Portrait display frames")
}

checks.run("Uneven nested splits tile an odd area exactly") {
    let area = CGRect(x: -13, y: -7, width: 37, height: 25)
    let layout = try LayoutPreset.grid(columnWidths: [0.17, 0.39, 0.44], rowCounts: [3, 2, 4])
    let frames = layout.frames(in: area).map(\.rect)
    for frame in frames {
        try expect(area.contains(frame), "frame stays inside the area")
        for edge in [frame.minX, frame.maxX, frame.minY, frame.maxY] {
            try expect(edge == edge.rounded(), "edges are integers")
        }
    }
    for x in -13..<24 {
        for y in -7..<18 {
            let center = CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5)
            try expect(frames.filter { $0.contains(center) }.count == 1, "one owner at \(center)")
        }
    }
}

checks.run("Hit testing assigns shared edges to the right or lower zone") {
    let layout = try LayoutPreset.fiveZones.makeLayout()
    let zones = layout.frames(in: wideArea)
    try expect(layout.zone(at: CGPoint(x: 0, y: 0), in: wideArea) == zones[0].id, "top left")
    try expect(layout.zone(at: CGPoint(x: 1280, y: 0), in: wideArea) == zones[1].id, "column edge")
    try expect(layout.zone(at: CGPoint(x: 1280, y: 1080), in: wideArea) == zones[2].id, "intersection")
    try expect(layout.zone(at: CGPoint(x: 3840, y: 1080), in: wideArea) == zones[4].id, "second intersection")
    try expect(layout.zone(at: CGPoint(x: 5120, y: 0), in: wideArea) == nil, "right edge")
    try expect(layout.zone(at: CGPoint(x: 0, y: 2160), in: wideArea) == nil, "bottom edge")
}

checks.run("Grid preset counts and general factory validation") {
    for (preset, count): (LayoutPreset, Int) in [(.two, 2), (.three, 3), (.four, 4), (.six, 6), (.eight, 8)] {
        try expect(try preset.makeLayout().frames(in: wideArea).count == count, "expected \(count) zones")
    }
    try expectError(.invalidPreset) { _ = try LayoutPreset.grid(columnWidths: [0.5], rowCounts: [1]) }
}

checks.run("Fixed positions use the same edges as layout splits") {
    let area = CGRect(x: -9, y: -11, width: 25, height: 35)
    try expect(FixedPosition.maximize.frame(in: area) == area, "maximize")
    for axis in [Axis.columns, .rows] {
        let half = FixedPosition.half(axis, .start).frame(in: area)
        let otherHalf = FixedPosition.half(axis, .end).frame(in: area)
        let thirds: [FixedPosition.Third] = [.start, .middle, .end]
        let frames = thirds.map { FixedPosition.third(axis, $0).frame(in: area) }
        try expect(half.union(otherHalf) == area && half.intersection(otherHalf).isEmpty, "halves")
        try expect(frames[0].union(frames[1]).union(frames[2]) == area
                   && frames[0].intersection(frames[1]).isEmpty
                   && frames[1].intersection(frames[2]).isEmpty, "thirds")
        try expect(FixedPosition.twoThirds(axis, .start).frame(in: area) == frames[0].union(frames[1]), "start two thirds")
        try expect(FixedPosition.twoThirds(axis, .end).frame(in: area) == frames[1].union(frames[2]), "end two thirds")
    }
    for (preset, index): (FixedPosition, Int) in [
        (.quarter(horizontal: .start, vertical: .start), 0),
        (.quarter(horizontal: .start, vertical: .end), 1),
        (.quarter(horizontal: .end, vertical: .start), 2),
        (.quarter(horizontal: .end, vertical: .end), 3),
    ] {
        let grid = try LayoutPreset.four.makeLayout()
        try expect(preset.frame(in: area) == grid.frames(in: area)[index].rect, "quarter \(index)")
    }
}

let editArea = CGRect(x: -1200, y: 30, width: 1200, height: 800)
let editor = LayoutEditor(area: editArea)
let a = UUID()
let b = UUID()
let c = UUID()
let d = UUID()
let original = Layout(zoneID: a)

checks.run("Split at any depth and extend a matching parent axis") {
    let columns = try editor.split(original, zone: a, axis: .columns, newZoneID: b)
    let rows = try editor.split(columns, zone: b, axis: .rows, newZoneID: c)
    let deep = try editor.split(rows, zone: c, axis: .rows, newZoneID: d)
    let expected: Layout.Node = .split(axis: .columns, children: [
        .zone(a), .split(axis: .rows, children: [.zone(b), .zone(c), .zone(d)], ratios: [0.5, 0.25, 0.25]),
    ], ratios: [0.5, 0.5])
    try expect(deep.root == expected, "matching axis adds a sibling")
    try expect(deep.frames(in: editArea).map(\.id) == [a, b, c, d], "stable IDs")
    let merged = try editor.merge(deep, zone: c, with: d)
    try expect(merged == rows, "merging adjacent siblings restores their combined area")
    try expect(try editor.merge(rows, zone: b, with: c) == columns, "two-child split collapses")
    try expectError(.notAdjacentSiblings) { _ = try editor.merge(deep, zone: a, with: c) }
}

checks.run("Boundary snapping, numeric sizes and equalization") {
    let columns = try editor.split(original, zone: a, axis: .columns, newZoneID: b)
    let snapped = try editor.moveBoundary(columns, after: 0, to: 0.34)
    try expect(snapped.frames(in: editArea)[0].rect.width == 400, "snap to one third")
    let free = try editor.moveBoundary(columns, after: 0, to: 0.34, snapTolerance: 0)
    try expect(free.frames(in: editArea)[0].rect.width == 408, "free position")
    let percent = try editor.setSize(columns, zone: a, axis: .columns, size: .percent(60))
    try expect(percent.frames(in: editArea)[0].rect.width == 720, "percentage input")
    let points = try editor.setSize(percent, zone: b, axis: .columns, size: .points(550))
    try expect(points.frames(in: editArea)[1].rect.width == 550, "last sibling sized in points")
    try expect(try editor.equalizeSiblings(points, of: b) == columns, "equalize")
    let rows = try editor.split(columns, zone: b, axis: .rows, newZoneID: c)
    let moved = try editor.moveBoundary(rows, splitPath: [1], after: 0, to: 0.25)
    try expect(moved.frames(in: editArea)[1].rect.height == 200, "nested boundary")
    let wider = try editor.setSize(rows, zone: c, axis: .columns, size: .percent(60))
    try expect(wider.frames(in: editArea)[2].rect.width == 720, "size uses matching ancestor")
}

checks.run("Minimum-size errors cover nested zones; limits are injectable") {
    try expectError(.belowMinimum(a)) {
        _ = try editor.split(original, zone: a, axis: .columns, firstRatio: 0.1, newZoneID: b)
    }
    let columns = try editor.split(original, zone: a, axis: .columns, newZoneID: b)
    let nested = try editor.split(columns, zone: b, axis: .columns, newZoneID: c)
    let rows = try editor.split(nested, zone: c, axis: .rows, newZoneID: d)
    try expectError(.belowMinimum(c)) {
        _ = try editor.moveBoundary(rows, after: 1, to: 0.85)
    }
    try expectError(.belowMinimum(b)) {
        _ = try editor.setSize(columns, zone: b, axis: .columns, size: .points(239))
    }
    let strict = LayoutEditor(area: editArea, minimum: CGSize(width: 310, height: 160))
    let unsnapped = try strict.moveBoundary(columns, after: 0, to: 0.265)
    try expect(unsnapped.frames(in: editArea)[0].rect.width == 318, "invalid snap keeps valid drag")
    let smaller = LayoutEditor(area: editArea, minimum: CGSize(width: 100, height: 80))
    _ = try smaller.split(original, zone: a, axis: .columns, firstRatio: 0.1, newZoneID: b)
}

checks.run("Undo and redo preserve snapshots; new edits clear redo") {
    let columns = try editor.split(original, zone: a, axis: .columns, newZoneID: b)
    let rows = try editor.split(original, zone: a, axis: .rows, newZoneID: c)
    var history = LayoutHistory(original)
    try expect(!history.undo() && !history.redo(), "empty history")
    history.record(columns)
    try expect(history.undo() && history.current == original, "undo")
    try expect(history.redo() && history.current == columns, "redo")
    _ = history.undo()
    history.record(rows)
    try expect(!history.canRedo && history.current == rows, "new branch")
}

checks.run("Codable round trip retains IDs and ratios") {
    let layout = try LayoutPreset.fiveZones.makeLayout()
    let encoded = try JSONEncoder().encode(layout)
    try expect(try JSONDecoder().decode(Layout.self, from: encoded) == layout, "round trip")
}

checks.run("Codable rejects invalid ratios, counts and duplicate IDs") {
    struct Payload: Encodable { let root: Layout.Node }
    let children: [Layout.Node] = [.zone(a), .zone(b)]
    let encoder = JSONEncoder()
    encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
    let decoder = JSONDecoder()
    decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
    for ratios: [Double] in [[0.2, 0.2], [-0.1, 1.1], [.nan, 0.5], [.infinity, 0.5], [1]] {
        let data = try encoder.encode(Payload(root: .split(axis: .columns, children: children, ratios: ratios)))
        try expectError(.invalidSplit) { _ = try decoder.decode(Layout.self, from: data) }
    }
    let single = try encoder.encode(Payload(root: .split(axis: .rows, children: [.zone(a)], ratios: [1])))
    try expectError(.invalidSplit) { _ = try decoder.decode(Layout.self, from: single) }
    let nested: Layout.Node = .split(axis: .rows, children: children, ratios: [0.5, 0.5])
    let badTree: Layout.Node = .split(axis: .columns, children: [.zone(a), nested], ratios: [0.5, 0.5])
    let duplicate = try encoder.encode(Payload(root: badTree))
    try expectError(.duplicateZone(a)) { _ = try decoder.decode(Layout.self, from: duplicate) }
    let nodeData = try encoder.encode(badTree)
    try expectError(.duplicateZone(a)) { _ = try decoder.decode(Layout.Node.self, from: nodeData) }
}

checks.run("Point sizes and fixed positions are invariant under integer translations") {
    let layout = try Layout(root: .split(axis: .columns, children: [.zone(a), .zone(b), .zone(c)],
                                         ratios: [600.5 / 1200, 300.0 / 1200, 299.5 / 1200]))
    let local = CGRect(x: 0, y: 0, width: 1200, height: 801)
    let positions: [FixedPosition] = [.maximize, .half(.columns, .start), .half(.rows, .end),
                                      .third(.columns, .middle), .twoThirds(.rows, .end),
                                      .quarter(horizontal: .end, vertical: .start)]
    for offset in [CGPoint(x: -601, y: -401), CGPoint(x: -1801, y: -1000), CGPoint(x: 11, y: 17)] {
        let area = local.offsetBy(dx: offset.x, dy: offset.y)
        let resized = try LayoutEditor(area: area).setSize(layout, zone: b, axis: .columns, size: .points(240))
        let frames = resized.frames(in: area).map(\.rect)
        try expect(frames[1].width == 240, "middle zone must be exactly 240 points, got \(frames[1].width)")
        try expect(frames[0].minX == area.minX && frames[2].maxX == area.maxX
                   && frames[0].maxX == frames[1].minX && frames[1].maxX == frames[2].minX,
                   "translated columns tile the area")
        try expect(frames == resized.frames(in: local).map { $0.rect.offsetBy(dx: offset.x, dy: offset.y) },
                   "translated layout preserves frame sizes")
        for position in positions {
            try expect(position.frame(in: area) == position.frame(in: local).offsetBy(dx: offset.x, dy: offset.y),
                       "translated fixed position preserves frame size")
        }
    }
}

checks.run("Minimum-size rules allow repairs in either order") {
    let area = CGRect(x: 0, y: 0, width: 900, height: 600)
    let layout = try LayoutPreset.fiveZones.makeLayout()
    let zones = layout.frames(in: area)
    let editor = LayoutEditor(area: area)
    let left = zones[0].id
    let right = zones[3].id
    for (first, second) in [(left, right), (right, left)] {
        let partial = try editor.setSize(layout, zone: first, axis: .columns, size: .points(230))
        let repaired = try editor.setSize(partial, zone: first, axis: .columns, size: .points(240))
        let both = try editor.setSize(repaired, zone: second, axis: .columns, size: .points(240))
        try expect(both.frames(in: area).map { $0.rect.width } == [240, 420, 420, 240, 240],
                   "both outer columns reach 240 points")
    }
    try expectError(.belowMinimum(left)) {
        _ = try editor.setSize(layout, zone: left, axis: .columns, size: .points(224))
    }
    try expectError(.belowMinimum(d)) {
        _ = try editor.split(layout, zone: left, axis: .rows, newZoneID: d)
    }
}

checks.run("Zero shares are rejected by constructors, decoding and presets") {
    struct Payload: Encodable { let root: Layout.Node }
    let zero: Layout.Node = .split(axis: .columns, children: [.zone(a), .zone(b)], ratios: [0, 1])
    try expectError(.invalidSplit) { _ = try Layout(root: zero) }
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    let nodeData = try encoder.encode(zero)
    let layoutData = try encoder.encode(Payload(root: zero))
    try expectError(.invalidSplit) { _ = try decoder.decode(Layout.Node.self, from: nodeData) }
    try expectError(.invalidSplit) { _ = try decoder.decode(Layout.self, from: layoutData) }
    try expectError(.invalidPreset) { _ = try LayoutPreset.grid(columnWidths: [0, 1], rowCounts: [1, 1]) }
}

checks.run("Invalid geometry returns empty results without non-finite frames") {
    let layout = try LayoutPreset.two.makeLayout()
    let invalidAreas: [CGRect] = [
        CGRect(x: CGFloat.nan, y: 0, width: 1000, height: 800),
        CGRect(x: 0, y: -CGFloat.infinity, width: 1000, height: 800),
        CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 800),
        CGRect(x: 0, y: 0, width: 1000, height: CGFloat.nan),
        CGRect(x: CGFloat.greatestFiniteMagnitude, y: 0, width: CGFloat.greatestFiniteMagnitude, height: 800),
    ]
    for area in invalidAreas {
        try expect(layout.frames(in: area).isEmpty, "invalid area has no zone frames")
        try expect(layout.zone(at: .zero, in: area) == nil, "invalid area has no hit")
        try expect(FixedPosition.maximize.frame(in: area) == .zero, "invalid fixed frame is zero")
        try expect(FixedPosition.quarter(horizontal: .end, vertical: .end).frame(in: area) == .zero,
                   "invalid fixed quarter is zero")
        try expect(DisplayCoordinates.ax(fromAppKit: area, primaryHeight: 1000) == .zero, "invalid AX conversion")
        try expect(DisplayCoordinates.appKit(fromAX: area, primaryHeight: 1000) == .zero, "invalid AppKit conversion")
    }
    let empty = CGRect(x: -20, y: 40, width: 0, height: 0)
    try expect(layout.frames(in: empty).map(\.rect) == [empty, empty], "finite empty area keeps empty zones")
    try expect(layout.zone(at: empty.origin, in: empty) == nil, "empty area has no hit")
    try expect(FixedPosition.maximize.frame(in: empty) == empty, "finite empty fixed frame keeps its origin")
    try expect(DisplayCoordinates.ax(fromAppKit: empty, primaryHeight: .infinity) == .zero,
               "non-finite primary height gives a zero frame")
    let overflow = CGRect(x: 0, y: -CGFloat.greatestFiniteMagnitude, width: 1, height: 1)
    try expect(DisplayCoordinates.appKit(fromAX: overflow, primaryHeight: .greatestFiniteMagnitude) == .zero,
               "coordinate conversion cannot return an overflowing frame")
}

checks.run("Point sizing keeps the displayed boundary next to a half point") {
    let area = CGRect(x: 0, y: 0, width: 900, height: 600)
    let first = 248.5 / 900
    let middle = 300.0 / 900
    let layout = try Layout(root: .split(axis: .columns, children: [.zone(a), .zone(b), .zone(c)],
                                         ratios: [first, middle, 1 - first - middle]))
    let resized = try LayoutEditor(area: area).setSize(layout, zone: b, axis: .columns, size: .points(240))
    let widths = resized.frames(in: area).map { $0.rect.width }
    try expect(widths == [248, 240, 412], "expected [248, 240, 412], got \(widths)")
}

checks.run("Point sizing sweep preserves exact sizes, tiling and uninvolved frames") {
    let zones: [Layout.Node] = [.zone(a), .zone(b), .zone(c), .zone(d)]
    let outside = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    let origins = [CGPoint(x: -1700, y: -563), CGPoint.zero, CGPoint(x: 337, y: 129)]
    var combinations = 0
    var failures = 0
    var firstFailure = ""
    for length in [899, 900, 901, 1279, 1280, 1281, 1923] {
        for first in [0.13, 0.19, 0.23, 0.27] {
            for second in [0.21, 0.25, 0.29, 0.33] {
                // Include boundaries at or immediately adjacent to half points.
                let firstShare = ((Double(length) * first).rounded(.down) + 0.5) / Double(length)
                let ratios = [firstShare, second, 0.17, 1 - firstShare - second - 0.17]
                for origin in origins {
                    for nested in [false, true] {
                        let axis: Axis = nested ? .rows : .columns
                        let split: Layout.Node = .split(axis: axis, children: zones, ratios: ratios)
                        let root: Layout.Node = nested
                            ? .split(axis: .columns, children: [.zone(outside), split], ratios: [0.37, 0.63])
                            : split
                        let area = CGRect(origin: origin, size: CGSize(width: nested ? 1201 : length,
                                                                      height: nested ? length : 801))
                        let layout = try Layout(root: root)
                        let before = layout.frames(in: area)
                        let start = nested ? 1 : 0
                        let editor = LayoutEditor(area: area, minimum: CGSize(width: 1, height: 1))
                        for index in [0, 1, 2, 3] {
                            let neighbor = index == 3 ? 2 : index + 1
                            for target in [61, 120, 180, 239] {
                                combinations += 1
                                let description = "length \(length), ratios \(ratios), origin \(origin), nested \(nested), child \(index), target \(target)"
                                do {
                                    let after = try editor.setSize(layout, zone: before[start + index].id, axis: axis,
                                                                   size: .points(CGFloat(target))).frames(in: area)
                                    let frame = after[start + index].rect
                                    let actual = nested ? frame.height : frame.width
                                    try expect(actual == CGFloat(target), "size \(actual) for \(description)")
                                    for slot in after.indices where slot != start + index && slot != start + neighbor {
                                        try expect(after[slot] == before[slot], "uninvolved frame moved for \(description)")
                                    }
                                    let rects = after.map(\.rect)
                                    let coveredArea = rects.reduce(CGRect.null) { $0.union($1) }
                                    try expect(coveredArea == area && rects.allSatisfy { area.contains($0) },
                                               "outer edges for \(description)")
                                    for i in rects.indices {
                                        for j in rects.indices where j > i {
                                            try expect(rects[i].intersection(rects[j]).isEmpty, "overlap for \(description)")
                                        }
                                    }
                                    let sum = rects.reduce(CGFloat(0)) { $0 + $1.width * $1.height }
                                    try expect(sum == area.width * area.height, "gap for \(description)")
                                } catch {
                                    failures += 1
                                    if firstFailure.isEmpty { firstFailure = "\(error)" }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    try expect(failures == 0, "\(failures)/\(combinations) combinations failed. First: \(firstFailure)")
    print("  \(combinations) sweep combinations")
}

let defaultLayouts: [(width: Int, height: Int, preset: DisplayLayout, zones: Int)] = [
    (5120, 2160, .ultrawide, 5),
    (3440, 1440, .ultrawide, 5),
    (5120, 1440, .ultrawide, 5),
    (2880, 1440, .ultrawide, 5),
    (2879, 1440, .full, 1),
    (2560, 1440, .full, 1),
    (1920, 1080, .full, 1),
    (1080, 1920, .portrait, 2),
    (1080, 1080, .full, 1),
    (0, 0, .full, 1),
    (0, 1080, .full, 1),
    (1920, 0, .full, 1),
    (-1, 1080, .full, 1),
    (1920, -1, .full, 1),
]
for (width, height, expected, count) in defaultLayouts {
    checks.run("Default layout for \(width) × \(height)") {
        let preset = DisplayLayout(width: width, height: height)
        try expect(preset == expected, "expected \(expected), got \(preset)")
        let layout = try preset.layout()
        try expect(layout.frames(in: portraitArea).count == count, "zone count for \(preset)")
        try expect(layout.zone(at: CGPoint(x: -1080, y: 0), in: portraitArea) != nil, "visible origin")
        try expect(layout.zone(at: CGPoint(x: 0, y: 0), in: portraitArea) == nil, "outside area")
    }
}

let initialWindowFrame = CGRect(x: -980, y: 100, width: 500, height: 400)
let droppedWindowFrame = initialWindowFrame.offsetBy(dx: -20, dy: 60)
let dropPoint = CGPoint(x: -750, y: 178)

func desktopWindow(_ number: UInt32, pid: Int32 = 50, layer: Int = 0,
                   frame: CGRect = initialWindowFrame) -> DesktopWindow {
    DesktopWindow(identity: .init(number: number, pid: pid), layer: layer, frame: frame)
}

checks.run("M0 frontmost overlapping window at negative coordinates") {
    let front = desktopWindow(12, frame: initialWindowFrame.offsetBy(dx: -20, dy: 30))
    let back = desktopWindow(34, pid: 51)
    let point = CGPoint(x: -900, y: 175)
    try expect(DragDecision.target(at: point, frontToBack: [front, back], ownPID: 1) == front,
               "front window wins wherever their bounds overlap")
    try expect(DragDecision.target(at: point, frontToBack: [front, back], ownPID: 50) == back,
               "this app's own front window is skipped")
}

checks.run("M0 a full-screen layer-21 window is skipped") {
    let overlay = desktopWindow(12, layer: 21, frame: CGRect(x: 0, y: 0, width: 5120, height: 2160))
    let normal = desktopWindow(34, frame: CGRect(x: 100, y: 100, width: 800, height: 600))
    let point = CGPoint(x: 400, y: 300)
    try expect(DragDecision.target(at: point, frontToBack: [overlay, normal], ownPID: 1) == normal,
               "a full-screen overlay cannot block the normal window")
}

checks.run("M0 a front layer-3 panel is skipped") {
    let panel = desktopWindow(12, layer: 3)
    let behind = desktopWindow(34)
    let point = CGPoint(x: -900, y: 175)
    try expect(DragDecision.target(at: point, frontToBack: [panel, behind], ownPID: 1) == behind,
               "the normal window is captured through the panel")
}

checks.run("M0 dragging a floating panel over a stationary window does not snap") {
    let panel = desktopWindow(12, layer: 3)
    let behind = desktopWindow(34)
    let point = CGPoint(x: -900, y: 175)
    guard let captured = DragDecision.target(at: point, frontToBack: [panel, behind], ownPID: 1) else {
        throw CheckFailure(description: "normal window should be captured")
    }
    let after = [desktopWindow(12, layer: 3, frame: panel.frame.offsetBy(dx: 20, dy: 0)), behind]
    guard let finalFrame = after.first(where: { $0.identity == captured.identity })?.frame else {
        throw CheckFailure(description: "expected the captured window at release")
    }
    let motion = DragMotion(initial: captured.frame).observing(finalFrame)
    let release = DragDecision.release(motion: motion, frame: finalFrame, point: point, zone: behind.frame,
                                       originalSize: nil, enabled: true, option: false)
    try expect(release == .none, "only the panel moved")
}

checks.run("M0 pressing the desktop captures no normal window") {
    let desktop = desktopWindow(12, layer: -20, frame: CGRect(x: 0, y: 0, width: 5120, height: 2160))
    let point = CGPoint(x: 100, y: 100)
    try expect(DragDecision.target(at: point, frontToBack: [desktop, desktopWindow(34)], ownPID: 1) == nil,
               "desktop and off-point windows are skipped")
}

checks.run("M0 only a menu bar along the display top trims its visible work area") {
    let display = CGRect(x: -1080, y: 240, width: 1080, height: 1920)
    let menu = CGRect(x: -1080, y: 240, width: 1080, height: 30)
    let expected = CGRect(x: -1080, y: 270, width: 1080, height: 1890)
    let unrelated = CGRect(x: 0, y: 0, width: 5120, height: 30)
    try expect(DisplayWorkArea.excludingMenuBar(from: display, on: display, menuBars: [unrelated, menu]) == expected,
               "negative x and nonzero display top use the actual menu bar height")
    try expect(DisplayWorkArea.excludingMenuBar(from: expected, on: display, menuBars: [menu]) == expected,
               "an existing top inset is preserved")
    let partiallyInset = CGRect(x: -1060, y: 250, width: 1060, height: 1910)
    let trimmed = CGRect(x: -1060, y: 270, width: 1060, height: 1890)
    try expect(DisplayWorkArea.excludingMenuBar(from: partiallyInset, on: display, menuBars: [menu]) == trimmed,
               "subtract only the overlap and preserve the side inset")
    let offTop = menu.offsetBy(dx: 0, dy: 40)
    try expect(DisplayWorkArea.excludingMenuBar(from: display, on: display, menuBars: [unrelated, offTop]) == display,
               "other monitors and windows below the top do not trim the display")
}

checks.run("M0 short drag can be recognized from press and release alone") {
    let started = DragMotion(initial: initialWindowFrame)
    try expect(!started.observing(initialWindowFrame).isMove, "click with no movement")
    try expect(started.observing(droppedWindowFrame).isMove, "move at fixed size with no intermediate samples")
    let zone = CGRect(x: -1080, y: 25, width: 1080, height: 950)
    let action = DragDecision.release(motion: started.observing(droppedWindowFrame), frame: droppedWindowFrame,
                                      point: dropPoint, zone: zone, originalSize: nil, enabled: true, option: false)
    try expect(action == .snap(target: zone, originalSize: initialWindowFrame.size), "snap on short drag release")
}

checks.run("M0 resizing rejects the drag even if the position also changes") {
    let moved = DragMotion(initial: initialWindowFrame).observing(droppedWindowFrame)
    try expect(moved.observing(initialWindowFrame).isMove, "moving back does not erase earlier motion")
    let resized = moved.observing(droppedWindowFrame.insetBy(dx: 5, dy: 0))
    try expect(!resized.isMove, "changing size and position is a resize")
    try expect(!resized.observing(droppedWindowFrame).isMove, "resize followed by same size still blocked")
}

checks.run("M0 an outside drop restores the original size at the release point") {
    let motion = DragMotion(initial: initialWindowFrame).observing(droppedWindowFrame)
    let original = CGSize(width: 380, height: 280)
    let restore = DragDecision.release(motion: motion, frame: droppedWindowFrame, point: dropPoint, zone: nil,
                                       originalSize: original, enabled: true, option: false)
    let expected = CGRect(x: -940, y: 160, width: 380, height: 280)
    try expect(restore == .restore(target: expected), "retains proportional horizontal and top grab offsets")
    let zone = CGRect(x: -1080, y: 25, width: 1080, height: 950)
    let snap = DragDecision.release(motion: motion, frame: droppedWindowFrame, point: dropPoint, zone: zone,
                                    originalSize: original, enabled: true, option: false)
    try expect(snap == .snap(target: zone, originalSize: original), "re-snapping retains pre-snap size")
    let unsnapped = DragDecision.release(motion: motion, frame: droppedWindowFrame, point: dropPoint, zone: nil,
                                         originalSize: nil, enabled: true, option: false)
    try expect(unsnapped == .none, "no prior snap means no restore")
}

checks.run("M0 Option and pause suppress both snap and restore at release") {
    let motion = DragMotion(initial: initialWindowFrame).observing(droppedWindowFrame)
    let original = CGSize(width: 380, height: 280)
    for zone: CGRect? in [nil, initialWindowFrame] {
        for (enabled, option) in [(true, true), (false, false)] {
            let release = DragDecision.release(motion: motion, frame: droppedWindowFrame, point: dropPoint,
                                               zone: zone, originalSize: original, enabled: enabled, option: option)
            try expect(release == .none, "no operation when disabled")
        }
    }
}

checks.run("M0 new drag invalidates a prior release and retry ticket") {
    let first = DragSequence().advanced()
    let next = first.advanced()
    try expect(first.includes(first.generation), "active drag ticket")
    try expect(!next.includes(first.generation), "new drag cancels pending work with the first ticket")
    try expect(next.includes(next.generation), "new drag remains valid")
}

checks.run("M0 AX matching uses the current frame and rejects baseline-only candidates") {
    try expect(AXFrameMatch.resolve([initialWindowFrame], current: droppedWindowFrame) == .missing,
               "an AX window at the original frame is not a match")
    try expect(AXFrameMatch.resolve([initialWindowFrame, nil, droppedWindowFrame], current: droppedWindowFrame) == .unique(2),
               "only the current-frame candidate matches")
    try expect(AXFrameMatch.resolve([droppedWindowFrame, droppedWindowFrame], current: droppedWindowFrame) == .ambiguous,
               "two current-frame candidates are ambiguous")
}

checks.run("M0 drop settlement ignores a lagging first sample") {
    let settling = DropFrameSettlement<CGRect>(releasedAt: 0)
    guard case let .waiting(afterBaseline) = settling.observing(initialWindowFrame, at: 0),
          case let .waiting(afterMove) = afterBaseline.observing(droppedWindowFrame, at: 0.02),
          case let .settled(frame) = afterMove.observing(droppedWindowFrame, at: 0.04) else {
        throw CheckFailure(description: "expected two consecutive samples at the new frame")
    }
    try expect(frame == droppedWindowFrame, "stable release frame")
    try expect(DragMotion(initial: initialWindowFrame).observing(frame).isMove, "lagged release is a move")
}

checks.run("M0 drop settlement expires when the frames keep changing") {
    var settling = DropFrameSettlement<CGRect>(releasedAt: 0)
    for sample in 0...10 {
        let time = Double(sample) / 50
        let frame = droppedWindowFrame.offsetBy(dx: CGFloat(sample), dy: 0)
        guard case let .waiting(next) = settling.observing(frame, at: time) else {
            throw CheckFailure(description: "changing frames must not settle")
        }
        settling = next
    }
    let lastFrame = droppedWindowFrame.offsetBy(dx: 10, dy: 0)
    guard case .expired = settling.observing(lastFrame, at: 0.22) else {
        throw CheckFailure(description: "an agreeing sample past the deadline must be ignored")
    }
}

checks.run("M0 a running write unit only blocks a press on its own window") {
    let writing = desktopWindow(12)
    let other = desktopWindow(34, frame: initialWindowFrame.offsetBy(dx: 300, dy: 0))
    let windows = [writing, other]
    let samePoint = CGPoint(x: -650, y: 160)
    let otherPoint = CGPoint(x: -450, y: 160)
    let active: Set<DesktopWindow.Identity> = [writing.identity]
    try expect(DragDecision.target(at: samePoint, frontToBack: windows, ownPID: 1, writing: active) == nil,
               "press on the busy window skips the drag without reaching through")
    try expect(DragDecision.target(at: otherPoint, frontToBack: windows, ownPID: 1, writing: active) == other,
               "a different window in the same app can start a drag")
    try expect(DragDecision.target(at: samePoint, frontToBack: windows, ownPID: 1) == writing,
               "a press on the first window works once the unit is complete")
}

checks.run("M0 display settle waits for completion and the latest notification") {
    var settle = DisplaySettle()
    try expect(!settle.isPaused(at: 0), "starts ready")
    settle.record(.configurationBegan, at: 1)
    try expect(settle.isPaused(at: 4), "configuration still in progress")
    settle.record(.configurationEnded, at: 4)
    settle.record(.parameters, at: 5)
    try expect(settle.isPaused(at: 6.49), "pause extended")
    try expect(!settle.isPaused(at: 6.5), "ready 1.5 seconds after the last change")
    settle.record(.sleep, at: 8)
    try expect(settle.isPaused(at: 60), "holds during sleep")
    settle.record(.wake, at: 60)
    try expect(settle.isPaused(at: 61), "settling after wake")
    try expect(!settle.isPaused(at: 61.5), "ready after wake")
}

struct SimulatedFrameWindow {
    private struct Update {
        let attribute: FrameConvergence.Attribute
        let frame: CGRect
        let time: TimeInterval
        let shiftsOrigin: Bool
    }

    var frame: CGRect
    var positionDelay: TimeInterval = 0
    var sizeDelay: TimeInterval = 0
    var screenBottom: CGFloat? = nil
    var minimumHeight: CGFloat = 0
    var ignoresPositionDuringResize = false
    var requiresTargetSizeBeforePosition = false
    var ignoresAllWrites = false
    var heightStep: CGFloat?
    var shiftOriginOnSizeWrite: Int?
    private var sizeWrites = 0
    private var pending: [Update] = []

    init(frame: CGRect) { self.frame = frame }

    mutating func write(_ attribute: FrameConvergence.Attribute, target: CGRect, at time: TimeInterval) {
        if ignoresAllWrites { return }
        var next = frame
        let delay: TimeInterval
        switch attribute {
        case .position:
            if ignoresPositionDuringResize && pending.contains(where: { $0.attribute == .size }) { return }
            if requiresTargetSizeBeforePosition && frame.size != target.size { return }
            next.origin = target.origin
            delay = positionDelay
        case .size:
            sizeWrites += 1
            next.size = target.size
            if let screenBottom { next.size.height = min(next.height, screenBottom - frame.minY) }
            next.size.height = max(next.height, minimumHeight)
            if let heightStep, next.height < frame.height {
                next.size.height = max(next.height, frame.height - heightStep)
            }
            if sizeWrites == shiftOriginOnSizeWrite { next.origin.x += 20 }
            delay = sizeDelay
        }
        pending.append(Update(attribute: attribute, frame: next, time: time + delay,
                              shiftsOrigin: attribute == .size && sizeWrites == shiftOriginOnSizeWrite))
        advance(to: time)
    }

    mutating func advance(to time: TimeInterval) {
        for update in pending where update.time <= time {
            switch update.attribute {
            case .position: frame.origin = update.frame.origin
            case .size:
                frame.size = update.frame.size
                if update.shiftsOrigin { frame.origin = update.frame.origin }
            }
        }
        pending.removeAll { $0.time <= time }
    }
}

func simulateMove(_ initial: SimulatedFrameWindow, to target: CGRect, cancelAfter: Int? = nil)
    -> (frame: CGRect, rounds: [[FrameConvergence.Attribute]], stop: FrameConvergence.Stop, elapsed: TimeInterval) {
    var window = initial
    var elapsed: TimeInterval = 0
    var rounds: [[FrameConvergence.Attribute]] = []
    let (frame, stop) = FrameConvergence.run(initial: window.frame, target: target, elapsed: { elapsed },
                                          cancelled: { rounds.count == cancelAfter }, sample: {
        elapsed = min(FrameConvergence.timeLimit, elapsed + FrameRoundSettlement.sampleInterval)
        window.advance(to: elapsed)
        return window.frame
    }, write: { window.write($0, target: target, at: elapsed) },
       onRound: { _, attributes, _ in rounds.append(attributes) })
    return (frame, rounds, stop, elapsed)
}

let chromeDrop = CGRect(x: 1700, y: 1207, width: 2013, height: 999)
let chromeZone = CGRect(x: 1280, y: 1095, width: 2560, height: 1065)

enum SimulatedEnhancedUIError: Int, Error, CustomStringConvertible {
    case notImplemented = -25208
    case cannotComplete = -25204

    var description: String { "AXError \(rawValue)" }
}

func simulateEnhancedUISnap(read: () throws -> Bool?, disable: () throws -> Void,
                            restore: () throws -> Void, beforeWrite: () throws -> Void = {},
                            trace: (String) -> Void = { _ in }) throws -> CGRect {
    var adjustment = EnhancedUIAdjustment()
    defer { adjustment.restore(using: restore, trace: trace) }
    let budget = EnhancedUIPreparationBudget(startingAt: 0, operationDeadline: 1)
    adjustment.prepare(budget: budget, read: { _ in try read() }, disable: { _ in
        do {
            try disable()
            return .accepted
        } catch SimulatedEnhancedUIError.notImplemented {
            return .refused(SimulatedEnhancedUIError.notImplemented)
        } catch {
            return .uncertain(error)
        }
    }, trace: trace)
    try beforeWrite()
    return simulateMove(SimulatedFrameWindow(frame: chromeDrop), to: chromeZone).frame
}

checks.run("Enhanced UI: not implemented with true read-back still snaps without restore") {
    var reads = 0
    var restores = 0
    var messages: [String] = []
    let actual = try simulateEnhancedUISnap(read: { reads += 1; return true },
                                          disable: { throw SimulatedEnhancedUIError.notImplemented },
                                          restore: { restores += 1; throw SimulatedEnhancedUIError.notImplemented },
                                          trace: { messages.append($0) })
    try expect(actual == chromeZone && reads == 2 && restores == 0, "a refused optional set does not prevent frame writes")
    try expect(messages.filter { $0.contains("disable=error (AXError -25208) readBack=true") }.count == 1,
               "report the set error and read-back once")
}

checks.run("Enhanced UI: an unsuccessful disable that took effect is restored") {
    var enabled = true
    var restores = 0
    let actual = try simulateEnhancedUISnap(read: { enabled }, disable: {
        enabled = false
        throw SimulatedEnhancedUIError.notImplemented
    }, restore: { restores += 1; enabled = true })
    try expect(actual == chromeZone && restores == 1 && enabled, "false read-back requires restoration even after an error")
}

checks.run("Enhanced UI: an accepted disable is restored even with a stale true read-back") {
    var restores = 0
    let actual = try simulateEnhancedUISnap(read: { true }, disable: {}, restore: { restores += 1 })
    try expect(actual == chromeZone && restores == 1, "a successful set can take effect after the read-back")
}

checks.run("Enhanced UI: a timed-out disable is restored even with a stale true read-back") {
    var restores = 0
    let actual = try simulateEnhancedUISnap(read: { true }, disable: { throw SimulatedEnhancedUIError.cannotComplete },
                                          restore: { restores += 1 })
    try expect(actual == chromeZone && restores == 1, "a timed-out set can take effect after the read-back")
}

checks.run("Enhanced UI: restore not implemented leaves the frame result intact") {
    var enabled = true
    var messages: [String] = []
    let actual = try simulateEnhancedUISnap(read: { enabled }, disable: { enabled = false },
                                          restore: { throw SimulatedEnhancedUIError.notImplemented },
                                          trace: { messages.append($0) })
    try expect(actual == chromeZone, "restore errors do not override a successful move")
    try expect(messages.filter { $0.contains("restore=error (AXError -25208)") }.count == 1,
               "the restore error is logged once")
}

checks.run("Enhanced UI: an absent or unreadable read-back still gets restored") {
    for readBackThrows in [false, true] {
        var reads = 0
        var restores = 0
        var messages: [String] = []
        let actual = try simulateEnhancedUISnap(read: {
            reads += 1
            if reads == 1 { return true }
            if readBackThrows { throw SimulatedEnhancedUIError.cannotComplete }
            return nil
        }, disable: {}, restore: { restores += 1 }, trace: { messages.append($0) })
        let value = readBackThrows ? "unreadable (AXError -25204)" : "absent"
        try expect(actual == chromeZone && restores == 1, "inconclusive read-back does not block the move or cleanup")
        try expect(messages.contains { $0.contains("readBack=\(value)") }, "record the read-back result")
    }
}

checks.run("Enhanced UI: initially false, absent, or unreadable leaves the attribute alone") {
    let states: [Result<Bool?, Error>] = [.success(false), .success(nil), .failure(SimulatedEnhancedUIError.notImplemented)]
    for state in states {
        var reads = 0
        var sets = 0
        let actual = try simulateEnhancedUISnap(read: { reads += 1; return try state.get() },
                                              disable: { sets += 1 }, restore: { sets += 1 })
        try expect(actual == chromeZone && reads == 1 && sets == 0, "only an initial true requests a change")
    }
}

checks.run("Enhanced UI: cancellation after disable prevents the first frame write and still restores") {
    var enabled = true
    var cancelled = false
    var restores = 0
    do {
        _ = try simulateEnhancedUISnap(read: { enabled }, disable: {
            enabled = false
            cancelled = true
        }, restore: { restores += 1; enabled = true }, beforeWrite: {
            if cancelled { throw CancellationError() }
        })
        throw CheckFailure(description: "frame writes should not proceed")
    } catch is CancellationError {
        try expect(restores == 1 && enabled, "cancellation reaches the caller and runs cleanup")
    }
}

checks.run("Enhanced UI: preparation reserves frame time and shares 200 ms across calls") {
    try expect(EnhancedUIPreparationBudget(startingAt: 0.501, operationDeadline: 1) == nil,
               "skip when less than half a second remains")
    guard let budget = EnhancedUIPreparationBudget(startingAt: 0.5, operationDeadline: 1) else {
        throw CheckFailure(description: "exactly half a second remaining allows preparation")
    }
    try expect(budget.timeout(at: 0.5) == 0.1, "initial calls have at most 100 ms each")
    let remaining = budget.timeout(at: 0.65)
    try expect(remaining.map { abs($0 - 0.05) < 0.0001 } == true, "later calls use only what is left of the shared budget")
    try expect(budget.timeout(at: 0.7) == nil, "no call may start once the 200 ms budget is exhausted")

    var adjustment = EnhancedUIAdjustment()
    var calls = 0
    var messages: [String] = []
    for _ in 0..<2 {
        adjustment.prepare(budget: nil, read: { _ in calls += 1; return true },
                           disable: { _ in calls += 1; return .accepted }, trace: { messages.append($0) })
    }
    adjustment.restore(using: { calls += 1 }, trace: { messages.append($0) })
    try expect(calls == 0 && messages.count == 1 && messages[0].contains("skipped"),
               "skip all enhanced UI calls and log the skip once")
}

func simulateLateLanding(_ frames: [CGRect?], cancelAt: TimeInterval? = nil)
    -> (outcome: LateFrameLanding.Outcome, elapsed: TimeInterval, samples: Int) {
    var time: TimeInterval = 0
    var samples = 0
    let outcome = LateFrameLanding.poll(target: chromeZone, now: { time },
                                        cancelled: { cancelAt.map { time >= $0 } ?? false }, sample: {
        let frame = samples < frames.count ? frames[samples] : nil
        samples += 1
        return frame
    }, wait: { time += $0 })
    return (outcome, time, samples)
}

checks.run("Late landing: reaching the exact zone ends polling early") {
    let landing = simulateLateLanding([chromeDrop, nil, chromeZone])
    try expect(landing.outcome == .reached && landing.samples == 3 && landing.elapsed < 0.3,
               "a late exact frame is a normal success")
}

checks.run("Late landing: the right origin and a different size uses the size-limit result") {
    let larger = CGRect(origin: chromeZone.origin, size: CGSize(width: chromeZone.width, height: chromeZone.height + 100))
    let landing = simulateLateLanding([chromeDrop, larger])
    try expect(landing.outcome == .sizeLimited(larger) && landing.elapsed == 0.3,
               "give the app the full wait to reach the exact size, then use the aligned frame")
}

checks.run("Late landing: a missed target uses the last frame within 300 ms") {
    let wrong = chromeZone.offsetBy(dx: 30, dy: 40)
    let landing = simulateLateLanding([chromeDrop, wrong])
    try expect(landing.outcome == .missed(wrong) && landing.elapsed == 0.3, "record the last visible frame")
    try expect(simulateLateLanding([]).outcome == .missed(nil), "a missing window produces no success")
}

checks.run("Late landing: a new ticket cancels polling before another sample") {
    let landing = simulateLateLanding([chromeDrop, chromeZone], cancelAt: 0.01)
    try expect(landing.outcome == .cancelled(chromeDrop) && landing.samples == 1 && landing.elapsed < 0.3,
               "ignore the remaining samples when the drag is cancelled")
}

checks.run("Trial: refit corrects the origin after a 360 ms shrink") {
    var chrome = SimulatedFrameWindow(frame: CGRect(x: 1700, y: 1207, width: 3000, height: 1300))
    chrome.requiresTargetSizeBeforePosition = true
    chrome.sizeDelay = 0.36
    let move = simulateMove(chrome, to: chromeZone)
    try expect(move.frame == chromeZone && move.elapsed >= 0.36 && move.elapsed <= FrameConvergence.timeLimit,
               "the shared refit runner converges even when the origin is ignored until the shrink")
}

checks.run("Trial: a second edge resize includes the first release interrupted while settling") {
    let layout = try LayoutPreset.two.makeLayout()
    let zone = layout.frames(in: wideArea)[0]
    let firstRelease = CGRect(x: zone.rect.minX, y: zone.rect.minY, width: zone.rect.width - 90, height: zone.rect.height)
    let finalRelease = CGRect(x: zone.rect.minX, y: zone.rect.minY, width: zone.rect.width - 240, height: zone.rect.height)
    let disposition = SplitResize.interruptedRelease(start: zone.rect, latest: firstRelease, resized: true,
                                                      committedZone: zone.rect, regrabbed: true, enabled: true, option: false)
    guard case let .carry(baseline) = disposition else { throw CheckFailure(description: "expected re-grab to carry the first resize") }
    let adjusted = SplitResize.adjusted(layout, area: wideArea, zone: zone.id, initial: baseline,
                                        released: finalRelease, enabled: true, option: false)
    try expect(adjusted?.frames(in: wideArea)[0].rect == finalRelease, "the second release commits both edge changes")
    try expect(SplitResize.interruptedRelease(start: zone.rect, latest: firstRelease, resized: true,
                                               committedZone: zone.rect, regrabbed: true, enabled: true, option: true) == .manual,
               "Option release stays manual")
    try expect(SplitResize.interruptedRelease(start: zone.rect, latest: zone.rect.offsetBy(dx: 20, dy: 0), resized: false,
                                               committedZone: zone.rect, regrabbed: true, enabled: true, option: false) == .manual,
               "a hand move cannot be carried as an edge resize")
}

checks.run("M0 position-first converges where legacy size-position-size loses the move") {
    var chrome = SimulatedFrameWindow(frame: chromeDrop)
    chrome.sizeDelay = 0.06
    chrome.ignoresPositionDuringResize = true
    var legacy = chrome
    for attribute: FrameConvergence.Attribute in [.size, .position, .size] {
        legacy.write(attribute, target: chromeZone, at: 0)
    }
    legacy.advance(to: 0.2)
    try expect(legacy.frame.origin == chromeDrop.origin && legacy.frame.size == chromeZone.size,
               "old ordering reproduces the new size at the old origin")
    let move = simulateMove(chrome, to: chromeZone)
    try expect(move.frame == chromeZone && move.rounds == [[.position, .size]] && move.stop == .reached,
               "position-first reaches the zone")
}

checks.run("M0 height clamped while the origin moves is retried as size only") {
    let low = CGRect(x: 3907, y: 1328, width: 1699, height: 814)
    let target = CGRect(x: 3840, y: 1095, width: 1280, height: 1065)
    var chrome = SimulatedFrameWindow(frame: low)
    chrome.screenBottom = 2160
    chrome.positionDelay = 0.06
    var firstRound = chrome
    firstRound.write(.position, target: target, at: 0)
    firstRound.write(.size, target: target, at: 0)
    firstRound.advance(to: 0.1)
    try expect(firstRound.frame.origin == target.origin && firstRound.frame.height == 832,
               "the first resize sees the old bottom edge")
    let move = simulateMove(chrome, to: target)
    try expect(move.frame == target && move.rounds == [[.position, .size], [.size]],
               "after moving, only the clamped size needs correction")
}

checks.run("M0 minimum size stops early with the zone origin intact") {
    var chrome = SimulatedFrameWindow(frame: chromeDrop)
    chrome.minimumHeight = 1200
    let move = simulateMove(chrome, to: chromeZone)
    try expect(move.frame.origin == chromeZone.origin && move.frame.height == 1200, "aligns despite minimum")
    try expect(move.stop == .unchanged && move.rounds == [[.position, .size], [.size]],
               "stops on the first unchanged round")
}

checks.run("M0 settling waits for delayed AX writes") {
    var chrome = SimulatedFrameWindow(frame: chromeDrop)
    chrome.positionDelay = 0.06
    chrome.sizeDelay = 0.14
    let move = simulateMove(chrome, to: chromeZone)
    try expect(move.frame == chromeZone && move.rounds == [[.position, .size]] && move.stop == .reached,
               "delayed state is observed before a second write")
    try expect(move.elapsed >= 0.18, "waits for the last change to become quiet")
}

checks.run("M0 watches for a shrink applied after 360 ms and then retries the origin") {
    let drop = CGRect(x: 1700, y: 1207, width: 3000, height: 1300)
    var chrome = SimulatedFrameWindow(frame: drop)
    chrome.requiresTargetSizeBeforePosition = true
    chrome.sizeDelay = 0.36
    let move = simulateMove(chrome, to: chromeZone)
    try expect(move.frame == chromeZone && move.stop == .reached && move.elapsed >= 0.36,
               "the position can succeed only after the delayed shrink")
}

checks.run("M0 reserves the last write for position even when size still differs") {
    let large = CGRect(origin: chromeZone.origin, size: CGSize(width: chromeZone.width, height: 1230))
    var chrome = SimulatedFrameWindow(frame: large)
    chrome.heightStep = 30
    chrome.shiftOriginOnSizeWrite = 4
    let move = simulateMove(chrome, to: chromeZone)
    try expect(move.frame.origin == chromeZone.origin && move.rounds == [[.size], [.size], [.size]],
               "a fourth size write would shift the origin with no remaining correction")
    chrome.shiftOriginOnSizeWrite = 3
    let needsCorrection = simulateMove(chrome, to: chromeZone)
    try expect(needsCorrection.frame.origin == chromeZone.origin && needsCorrection.rounds.last == [.position],
               "the reserved write corrects an origin shifted by the third size write")
}

checks.run("M0 a committed resize preserves pre-snap size across cancellation before read-back") {
    var chrome = SimulatedFrameWindow(frame: chromeDrop)
    chrome.sizeDelay = 0.06
    let lastReadBack = chrome.frame
    chrome.write(.size, target: chromeZone, at: 0)
    let sizeWriteSucceeded = true
    // The next press cancels AX sampling. The window server sees the delayed change on the re-grab.
    chrome.advance(to: 0.08)
    try expect(lastReadBack.size != chrome.frame.size && chrome.frame.size == chromeZone.size,
               "the second press sees a size that AX did not read back")

    let originalSize = CGSize(width: 1900, height: 900)
    let recovery = SnapSizeRecovery(original: originalSize, beforeWrite: lastReadBack.size, requested: chromeZone.size)
    let regrab = chrome.frame
    let drop = regrab.offsetBy(dx: -25, dy: -10)
    let motion = DragMotion(initial: regrab).observing(drop)
    let retained = recovery.originalSize(startingAt: regrab.size, didResize: motion.didResize,
                                         sizeWriteSucceeded: sizeWriteSucceeded, immediateRegrab: true)
    let inZone = DragDecision.release(motion: motion, frame: drop, point: drop.origin, zone: chromeZone,
                                      originalSize: retained, enabled: true, option: false)
    try expect(inZone == .snap(target: chromeZone, originalSize: originalSize), "the next snap inherits the original")
    let outside = DragDecision.release(motion: motion, frame: drop, point: drop.origin, zone: nil,
                                       originalSize: retained, enabled: true, option: false)
    guard case let .restore(frame) = outside else { throw CheckFailure(description: "expected an outside restore") }
    try expect(frame.size == originalSize, "an outside drop restores the pre-snap size")

    let resized = motion.observing(drop.insetBy(dx: 10, dy: 0)).observing(drop)
    try expect(recovery.originalSize(startingAt: regrab.size, didResize: resized.didResize,
                                     sizeWriteSucceeded: sizeWriteSucceeded, immediateRegrab: true) == nil,
               "a manual resize invalidates recovery even if the size later returns")
    try expect(recovery.originalSize(startingAt: regrab.size, didResize: false, sizeWriteSucceeded: false,
                                     immediateRegrab: true) == nil, "an unacknowledged write cannot preserve a placement")
    let clampedSize = CGSize(width: 2400, height: 1065)
    try expect(recovery.originalSize(startingAt: clampedSize, didResize: false, sizeWriteSucceeded: true,
                                     immediateRegrab: true) == originalSize, "an immediate re-grab may see a clamped write")
    try expect(recovery.originalSize(startingAt: clampedSize, didResize: false, sizeWriteSucceeded: true,
                                     immediateRegrab: false) == nil, "an unrelated later size cannot keep a stale record")
}

checks.run("M0 a frame already at target issues no writes") {
    let move = simulateMove(SimulatedFrameWindow(frame: chromeZone), to: chromeZone)
    try expect(move.rounds.isEmpty && move.stop == .reached, "nothing to write")
}

checks.run("M0 cancellation between rounds stops before the next write") {
    var chrome = SimulatedFrameWindow(frame: chromeDrop)
    chrome.minimumHeight = 1200
    let move = simulateMove(chrome, to: chromeZone, cancelAfter: 1)
    try expect(move.rounds == [[.position, .size]] && move.stop == .cancelled, "stops after the first round")
}

checks.run("M0 a window ignoring writes waits out the budget without repeating writes") {
    var chrome = SimulatedFrameWindow(frame: chromeDrop)
    chrome.ignoresAllWrites = true
    let move = simulateMove(chrome, to: chromeZone)
    try expect(move.rounds == [[.position, .size], [.position]] && move.stop == .deadline,
               "one origin-only attempt, followed by observation until the deadline")
    try expect(move.elapsed == FrameConvergence.timeLimit, "bounded time even without a response")
}

checks.run("M0 changing frames respect the round and time budgets") {
    var convergence = FrameConvergence(target: chromeZone)
    for index in 0..<FrameConvergence.roundLimit {
        let frame = chromeDrop.offsetBy(dx: CGFloat(index), dy: 0)
        let attributes: [FrameConvergence.Attribute] = index == 3 ? [.position] : [.position, .size]
        try expect(convergence.next(frame: frame, elapsed: Double(index) * 0.15) == .write(attributes),
                   "the last round prioritizes the missing origin")
    }
    try expect(convergence.next(frame: chromeDrop, elapsed: 0.8) == .watch, "only four write rounds")
    var expired = FrameConvergence(target: chromeZone)
    try expect(expired.next(frame: chromeDrop, elapsed: 1) == .stop(.deadline), "no writes at the time limit")
}

func configMonitor(uuid: String? = "screen-1", name: String = "Wide display",
                   vendor: UInt32 = 1, serial: UInt32 = 42) throws -> MonitorLayouts {
    let identity = DisplayIdentity(uuid: uuid, vendor: vendor, product: 2, serial: serial,
                                   name: name, width: 5120, height: 2160)
    return MonitorLayouts(identity: identity, initial: NamedLayout(name: "標準", layout: try LayoutPreset.fiveZones.makeLayout()))
}

func withConfigStore(_ work: (LayoutConfigStore) throws -> Void) throws {
    let folder = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        .appendingPathComponent(".build/layout-check-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try work(LayoutConfigStore(url: folder.appendingPathComponent("config.json")))
}

checks.run("Stage A config round trip preserves stable zone IDs and adjusted ratios") {
    try withConfigStore { store in
        var monitor = try configMonitor()
        guard let original = monitor.active?.layout else { throw CheckFailure(description: "missing active layout") }
        let adjusted = try LayoutEditor(area: wideArea).moveBoundary(original, after: 0, to: 0.28, snapTolerance: 0)
        try expect(monitor.adjust(adjusted), "the same zones can have adjusted ratios")
        let config = LayoutConfig(monitors: [monitor])
        try store.save(config)
        let loaded = store.load()
        try expect(loaded.source == .primary && loaded.config == config, "round trip including the adjustment")
        let after = loaded.config.monitors[0].effective
        try expect(after?.frames(in: wideArea).map(\.id) == original.frames(in: wideArea).map(\.id), "stable zone IDs")
        monitor.resetRatios()
        try expect(monitor.effective == original, "reset uses the saved base")
        let unrelated = try LayoutPreset.fiveZones.makeLayout()
        try expect(!monitor.adjust(unrelated), "unrelated zone IDs cannot overwrite the adjustment")
        let second = NamedLayout(name: "全面", layout: Layout())
        monitor.layouts.append(second)
        try expect(monitor.adjust(adjusted), "reapply the adjustment")
        try expect(monitor.activate(second.id) && monitor.effective == second.layout && monitor.adjusted == nil,
                   "an adjustment cannot follow a different active layout")
    }
}

checks.run("Stage A recovery uses previous settings and saves an unreadable primary separately") {
    try withConfigStore { store in
        var monitor = try configMonitor()
        let original = LayoutConfig(monitors: [monitor])
        try store.save(original)
        monitor.layouts[0].name = "別の分割"
        let replacement = LayoutConfig(monitors: [monitor])
        try store.save(replacement)
        let damaged = Data("{ broken".utf8)
        try damaged.write(to: store.url)
        let loaded = store.load()
        try expect(loaded.source == .previous && loaded.config == original, "falls back to the previous version")
        try store.save(replacement)
        let names = try FileManager.default.contentsOfDirectory(at: store.url.deletingLastPathComponent(),
                                                                 includingPropertiesForKeys: nil)
        guard let archive = names.first(where: { $0.lastPathComponent.hasPrefix("config.unreadable-") }) else {
            throw CheckFailure(description: "missing unreadable copy")
        }
        try expect(try Data(contentsOf: archive) == damaged, "retains the damaged bytes")
        try damaged.write(to: store.url)
        try damaged.write(to: store.previousURL)
        try expect(store.load().source == .recoveredDefaults, "reported defaults when both files are damaged")
    }
}

checks.run("Stage A newer settings remain byte-for-byte unchanged") {
    try withConfigStore { store in
        let data = Data("{\"version\":99,\"future\":true}".utf8)
        try data.write(to: store.url)
        try expect(store.load().source == .newerVersion, "reports a read-only newer version")
        do {
            try store.save(LayoutConfig())
            throw CheckFailure(description: "overwrote newer settings")
        } catch LayoutConfigStore.StoreError.newerVersion {
            try expect(try Data(contentsOf: store.url) == data, "newer settings are unchanged")
        }
    }
}

checks.run("Stage A monitor matching observes UUID, hardware, unique name and ambiguity") {
    let first = try configMonitor()
    let twin = try configMonitor(uuid: "screen-2", name: "Second display")
    try expect(MonitorMatching.match([first.identity, twin.identity], to: [twin, first]) == [0: first.id, 1: twin.id],
               "UUIDs beat duplicate hardware serials")
    let changedUUID = try configMonitor(uuid: "reconnected")
    try expect(MonitorMatching.match([changedUUID.identity], to: [first]) == [0: first.id], "unique hardware fallback")
    let nameOnly = try configMonitor(uuid: nil, name: "Second display", vendor: 9, serial: 0)
    try expect(MonitorMatching.match([nameOnly.identity], to: [first, twin]) == [0: twin.id], "unique name and resolution")
    let sameName = try configMonitor(uuid: "screen-3", name: "Second display")
    try expect(MonitorMatching.match([nameOnly.identity], to: [twin, sameName]).isEmpty, "does not select an ambiguous record")
    try expect(MonitorMatching.match([twin.identity, nameOnly.identity], to: [twin, sameName])
               == [0: twin.id, 1: sameName.id], "an exact UUID claims its own record before fallback")
    try expect(MonitorMatching.match([nameOnly.identity, nameOnly.identity], to: [twin]).isEmpty,
               "two indistinguishable connected screens do not share a record")
}

checks.run("Stage A boundary dragging clamps both directions at the minimum size") {
    let layout = try LayoutPreset.two.makeLayout()
    let editor = LayoutEditor(area: CGRect(x: 0, y: 0, width: 1000, height: 500))
    guard let boundary = editor.boundaries(in: layout).first else {
        throw CheckFailure(description: "missing boundary")
    }
    let left = editor.moveBoundaryClamped(layout, boundary: boundary, to: -1)
    let right = editor.moveBoundaryClamped(layout, boundary: boundary, to: 2)
    try expect(left.frames(in: editor.area).map { $0.rect.width } == [240, 760], "clamps to the left minimum")
    try expect(right.frames(in: editor.area).map { $0.rect.width } == [760, 240], "clamps to the right minimum")
    let rows = try LayoutPreset.twoRows.makeLayout()
    guard let divider = editor.boundaries(in: rows).first else { throw CheckFailure(description: "missing row boundary") }
    let top = editor.moveBoundaryClamped(rows, boundary: divider, to: 0)
    try expect(top.frames(in: editor.area).map { $0.rect.height } == [160, 340], "clamps to the vertical minimum")
}

checks.run("Stage A draft undo treats a whole boundary drag as one operation") {
    let original = try LayoutPreset.two.makeLayout()
    let editor = LayoutEditor(area: wideArea)
    var draft = LayoutDraft(original)
    let first = try editor.moveBoundary(original, after: 0, to: 0.42, snapTolerance: 0)
    let last = try editor.moveBoundary(original, after: 0, to: 0.37, snapTolerance: 0)
    draft.previewBoundary(first)
    draft.previewBoundary(last)
    try expect(draft.current == last && draft.saved == original && !draft.canUndo, "only preview changes during a drag")
    draft.finishBoundary()
    draft.undo()
    try expect(draft.current == original && !draft.canUndo && draft.canRedo, "a single undo reverts both previews")
    draft.redo()
    try expect(draft.current == last && draft.isDirty, "redo restores final frame")
    draft.discard()
    try expect(draft.current == original && !draft.isDirty && !draft.canUndo, "discard restores the saved value")
}

func changedZones(_ before: Layout, _ after: Layout, area: CGRect) -> [Int] {
    let original = before.frames(in: area)
    let changed = Dictionary(uniqueKeysWithValues: after.frames(in: area).map { ($0.id, $0.rect) })
    return original.indices.filter { original[$0].rect != changed[original[$0].id] }.map { $0 + 1 }
}

checks.run("Stage B wide display middle column left edge changes zones 1, 2 and 3 only") {
    let layout = try LayoutPreset.fiveZones.makeLayout()
    let window = layout.frames(in: wideArea)[1]
    let released = CGRect(x: 1463, y: window.rect.minY, width: window.rect.maxX - 1463, height: window.rect.height)
    let next = LayoutEditor(area: wideArea).resizeZone(layout, zone: window.id, from: window.rect, to: released)
    try expect(changedZones(layout, next, area: wideArea) == [1, 2, 3], "only the shared column boundary moves")
    try expect(next.frames(in: wideArea)[1].rect.minX == 1463, "integer edge lands exactly at 1463")
}

checks.run("Stage B wide display row boundary affects only zones 2 and 3, and a corner can move two boundaries") {
    let layout = try LayoutPreset.fiveZones.makeLayout()
    let window = layout.frames(in: wideArea)[1]
    let editor = LayoutEditor(area: wideArea)
    var released = window.rect
    released.size.height = 913
    let row = editor.resizeZone(layout, zone: window.id, from: window.rect, to: released)
    try expect(changedZones(layout, row, area: wideArea) == [2, 3], "middle column rows only")
    try expect(row.frames(in: wideArea)[1].rect.maxY == window.rect.minY + 913, "integer row edge")
    released.origin.x += 231
    released.size.width -= 231
    let corner = editor.resizeZone(layout, zone: window.id, from: window.rect, to: released)
    try expect(changedZones(layout, corner, area: wideArea) == [1, 2, 3], "corner updates both splits")
    try expect(corner.frames(in: wideArea)[1].rect == released, "both corner coordinates are reproduced exactly")
}

checks.run("Stage B an outer edge has no split and Option and pause bypass the resize") {
    let layout = try LayoutPreset.fiveZones.makeLayout()
    let zones = layout.frames(in: wideArea)
    let outer = zones[0]
    let extended = CGRect(x: -50, y: outer.rect.minY, width: outer.rect.width + 50, height: outer.rect.height)
    try expect(SplitResize.adjusted(layout, area: wideArea, zone: outer.id, initial: outer.rect, released: extended,
                                   enabled: true, option: false) == nil, "no boundary past display border")
    let inner = zones[1]
    var smaller = inner.rect
    smaller.size.height -= 101
    for (enabled, option) in [(true, true), (false, false)] {
        try expect(SplitResize.adjusted(layout, area: wideArea, zone: inner.id, initial: inner.rect, released: smaller,
                                       enabled: enabled, option: option) == nil, "bypasses split resize")
    }
}

checks.run("Stage B boundary clamping protects both sides and existing undersized zones") {
    let area = CGRect(x: 0, y: 0, width: 1000, height: 400)
    let layout = try LayoutPreset.two.makeLayout()
    let editor = LayoutEditor(area: area)
    let zone = layout.frames(in: area)[0]
    for (attempt, expected) in [(20.0, 240.0), (980.0, 760.0)] {
        let release = CGRect(x: 0, y: 0, width: attempt, height: 400)
        let next = editor.resizeZone(layout, zone: zone.id, from: zone.rect, to: release)
        try expect(next.frames(in: area)[0].rect.width == expected, "clamps to nearest edge on either side")
    }
    let squeezed = try LayoutPreset.grid(columnWidths: [0.1, 0.9], rowCounts: [1, 1])
    let narrow = squeezed.frames(in: area)[0]
    let next = editor.resizeZone(squeezed, zone: narrow.id, from: narrow.rect,
                                 to: CGRect(x: 0, y: 0, width: 50, height: 400))
    try expect(next.frames(in: area)[0].rect.width == 100, "does not shrink an already undersized zone")
    let three = try LayoutPreset.grid(columnWidths: [0.4, 0.15, 0.45], rowCounts: [1, 1, 1])
    let middle = three.frames(in: area)[1]
    let shifted = CGRect(x: 330, y: 0, width: 160, height: 400)
    let moved = editor.resizeZone(three, zone: middle.id, from: middle.rect, to: shifted)
    try expect(moved.frames(in: area)[1].rect == shifted, "both edges use the minimum from the start of the gesture")
}

checks.run("Stage B an outer edge of a nested split resolves to the nearest owning ancestor") {
    let area = CGRect(x: -33, y: 0, width: 1601, height: 500)
    let layout = try Layout(root: .split(axis: .columns, children: [
        .zone(UUID()),
        .split(axis: .columns, children: [.zone(UUID()), .zone(UUID())], ratios: [0.37, 0.63]),
    ], ratios: [0.5, 0.5]))
    let zones = layout.frames(in: area)
    let inner = zones[1]
    let editor = LayoutEditor(area: area)
    var inside = inner.rect
    inside.size.width += 41
    let local = editor.resizeZone(layout, zone: inner.id, from: inner.rect, to: inside)
    try expect(changedZones(layout, local, area: area) == [2, 3], "internal edge stays in the inner split")
    try expect(local.frames(in: area)[1].rect.maxX == inside.maxX, "nested rounded edge is exact")
    var leading = inner.rect
    leading.origin.x -= 31
    leading.size.width += 31
    let ancestor = editor.resizeZone(layout, zone: inner.id, from: inner.rect, to: leading)
    try expect(ancestor.frames(in: area)[0].rect.maxX == leading.minX, "child outer edge belongs to the ancestor")
}

checks.run("Stage B portrait monitor resizes only its horizontal divider") {
    let area = CGRect(x: -1080, y: 30, width: 1080, height: 1890)
    let layout = try LayoutPreset.twoRows.makeLayout()
    let top = layout.frames(in: area)[0]
    var release = top.rect
    release.origin.x -= 44
    release.size.width += 44
    release.size.height = 1111
    let adjusted = LayoutEditor(area: area).resizeZone(layout, zone: top.id, from: top.rect, to: release)
    try expect(adjusted.frames(in: area)[0].rect == CGRect(x: -1080, y: 30, width: 1080, height: 1111),
               "ignores the outer side, reproduces the integer vertical edge")
}

checks.run("Stage B recognizes restart windows, excludes manual moves and refits only changed zones") {
    let layout = try LayoutPreset.fiveZones.makeLayout()
    let zones = layout.frames(in: wideArea)
    let top = zones[1]
    let bottom = zones[2]
    var resized = top.rect
    resized.size.height -= 150
    let adjusted = LayoutEditor(area: wideArea).resizeZone(layout, zone: top.id, from: top.rect, to: resized)
    let restart = desktopWindow(10, frame: bottom.rect)
    let source = desktopWindow(11, frame: top.rect)
    let moved = desktopWindow(12, frame: top.rect.offsetBy(dx: 4, dy: 6))
    let knownManual = desktopWindow(13, frame: bottom.rect)
    let unaffected = desktopWindow(14, frame: zones[3].rect)
    let original = CGSize(width: 900, height: 700)
    let record = SnappedFrame(zone: top.id, frame: top.rect, originalSize: original)
    let monitor = try configMonitor().identity
    let jobs = SplitResize.affected(windows: [restart, desktopWindow(11, frame: resized), moved, knownManual, unaffected],
                                   before: zones, after: adjusted.frames(in: wideArea), monitor: monitor,
                                   recorded: [moved.identity: record], excluded: [knownManual.identity],
                                   resizing: source, resized: record)
    try expect(jobs.map(\.window) == [restart.identity, source.identity], "restart peer and resized window only")
    try expect(jobs[1].expected == resized && jobs[1].originalSize == original, "keep the first pre-snap size")
    try expect(SplitResize.snapped(window: moved, zones: zones, recorded: record, excluded: false) == nil,
               "record with a mismatching frame cannot claim a hand-moved window")
}

checks.run("Stage B identical frames are safe only for the whole group and a common target") {
    let monitor = try configMonitor()
    guard let layout = monitor.effective else { throw CheckFailure(description: "missing layout") }
    let zones = layout.frames(in: wideArea)
    let top = zones[1]
    var release = top.rect
    release.size.height -= 111
    let after = LayoutEditor(area: wideArea).resizeZone(layout, zone: top.id, from: top.rect, to: release)
    let a = desktopWindow(20, frame: top.rect)
    let b = desktopWindow(21, frame: top.rect)
    let otherApp = desktopWindow(22, pid: 51, frame: top.rect)
    let jobs = SplitResize.affected(windows: [a, b], before: zones, after: after.frames(in: wideArea),
                                   monitor: monitor.identity, recorded: [:], excluded: [])
    var queue = OutstandingRefits()
    queue.enqueue(jobs)
    guard case let .group(group) = queue.next(onScreen: [a, b, otherApp]) else {
        throw CheckFailure(description: "expected whole group")
    }
    try expect(group.identities == [a.identity, b.identity] && group.matches(axWindowCount: 2)
               && !group.matches(axWindowCount: 1) && !group.matches(axWindowCount: 3), "exact AX count for the process")
    queue.dropAll()
    queue.enqueue(Array(jobs.prefix(1)))
    guard case .ambiguous = queue.next(onScreen: [a, b]) else {
        throw CheckFailure(description: "must skip incomplete same-frame group")
    }
    let alternate = LayoutEditor(area: wideArea).resizeZone(layout, zone: top.id, from: top.rect,
                                                         to: release.insetBy(dx: 0, dy: 30))
    queue.enqueue([jobs[0]] + SplitResize.affected(windows: [b], before: zones, after: alternate.frames(in: wideArea),
                                                  monitor: monitor.identity, recorded: [:], excluded: []))
    guard case .ambiguous = queue.next(onScreen: [a, b]) else {
        throw CheckFailure(description: "must skip a group with different targets")
    }
}

checks.run("Stage B interruption retains untouched and partially refitted windows, not hand-moved windows") {
    let monitor = try configMonitor()
    guard let layout = monitor.effective else { throw CheckFailure(description: "missing layout") }
    let zones = layout.frames(in: wideArea)
    let top = zones[1]
    var release = top.rect
    release.size.height -= 113
    let after = LayoutEditor(area: wideArea).resizeZone(layout, zone: top.id, from: top.rect, to: release)
    let windows = (30...33).map { desktopWindow(UInt32($0), frame: top.rect) }
    let jobs = SplitResize.affected(windows: windows, before: zones, after: after.frames(in: wideArea),
                                   monitor: monitor.identity, recorded: [:], excluded: [])
    var queue = OutstandingRefits()
    queue.enqueue(jobs)
    guard case let .group(group) = queue.next(onScreen: windows) else {
        throw CheckFailure(description: "expected initial group")
    }
    let partial = top.rect.offsetBy(dx: 0, dy: 5)
    let observed = [desktopWindow(30, frame: release), desktopWindow(31, frame: partial),
                    windows[2], desktopWindow(33, frame: top.rect.offsetBy(dx: 15, dy: 15))]
    let done = queue.finish(group, completedFrames: [release], partialFrame: partial, interrupted: true, onScreen: observed)
    try expect(done == [windows[0].identity: release], "completed window is retained at the new frame")
    try expect(queue.jobs.map(\.window) == [windows[1].identity, windows[2].identity],
               "interruption keeps only the windows that can resume safely")
    guard case let .group(next) = queue.next(onScreen: observed) else {
        throw CheckFailure(description: "expected follow-up group")
    }
    try expect(next.expected == partial && next.identities == [windows[1].identity], "resumes from the observed partial frame")
    queue.dropAll()
    try expect(queue.next(onScreen: observed) == nil, "pause and display changes can discard the queue")

    queue.enqueue(jobs)
    _ = queue.finish(group, completedFrames: [release], partialFrame: partial,
                     interrupted: true, onScreen: windows, now: 2)
    try expect(queue.deferMismatchedCount(group, now: 2.2), "wait for an interrupted AX write still missing from WindowServer")
    let published = queue.published(onScreen: observed, now: 2.4)
    try expect(published.map { $0.0.window } == [windows[0].identity],
               "a late publication updates the completed window's placement")
    guard case let .group(resumed) = queue.next(onScreen: observed) else {
        throw CheckFailure(description: "expected late partial member to resume")
    }
    try expect(resumed.expected == partial, "late partial frame becomes the new expected frame")
    try expect(!queue.deferMismatchedCount(group, now: 3.1), "a persistent ambiguous count is not retried indefinitely")
}

checks.run("Trial: one ineligible AX window prevents all writes to its identical-frame group") {
    let layout = try LayoutPreset.two.makeLayout()
    let zones = layout.frames(in: wideArea)
    let zone = zones[0]
    let adjusted = LayoutEditor(area: wideArea).resizeZone(layout, zone: zone.id, from: zone.rect,
                                                        to: zone.rect.insetBy(dx: 100, dy: 0))
    let windows = [desktopWindow(71, frame: zone.rect), desktopWindow(72, frame: zone.rect)]
    let jobs = SplitResize.affected(windows: windows, before: zones, after: adjusted.frames(in: wideArea),
                                   monitor: try configMonitor().identity, recorded: [:], excluded: [])
    var queue = OutstandingRefits()
    queue.enqueue(jobs)
    guard case let .group(group) = queue.next(onScreen: windows) else {
        throw CheckFailure(description: "expected a shared-frame group")
    }
    try expect(group.canWrite(eligibility: [true, true]), "every member is eligible")
    try expect(!group.canWrite(eligibility: [true, false]) && !group.canWrite(eligibility: [false, true]),
               "an ineligible member blocks the group in either order")
    try expect(!group.canWrite(eligibility: [true]), "matching the full group is required")
}

checks.run("Trial: a refit window disappearing after the position write receives no size write") {
    let layout = try LayoutPreset.two.makeLayout()
    let zones = layout.frames(in: wideArea)
    let zone = zones[1]
    let released = CGRect(x: zone.rect.minX + 100, y: zone.rect.minY,
                          width: zone.rect.width - 100, height: zone.rect.height)
    let adjusted = LayoutEditor(area: wideArea).resizeZone(layout, zone: zone.id, from: zone.rect, to: released)
    let window = desktopWindow(73, frame: zone.rect)
    let survivor = desktopWindow(74, frame: zone.rect)
    let jobs = SplitResize.affected(windows: [window, survivor], before: zones, after: adjusted.frames(in: wideArea),
                                   monitor: try configMonitor().identity, recorded: [:], excluded: [])
    var queue = OutstandingRefits()
    queue.enqueue(jobs)
    guard case let .group(group) = queue.next(onScreen: [window, survivor]) else {
        throw CheckFailure(description: "expected a shared-frame group")
    }
    let visibility = RefitVisibility(group)
    var onScreen = [window, survivor]
    var written: [FrameConvergence.Attribute] = []
    var missing: Set<DesktopWindow.Identity> = []
    do {
        _ = try FrameConvergence.run(initial: window.frame, target: group.target, elapsed: { 0 },
                                     cancelled: { false }, sample: { throw CheckFailure(description: "unexpected AX read") },
                                     write: { attribute in
            missing = visibility.missing(onScreen: onScreen)
            guard missing.isEmpty else { throw CancellationError() }
            written.append(attribute)
            onScreen.removeAll { $0.identity == window.identity }
        })
        throw CheckFailure(description: "expected to stop before the size write")
    } catch is CancellationError {
        try expect(written == [.position] && missing == [window.identity], "the disappearing window receives only the first write")
        for identity in missing { queue.remove(identity) }
        _ = queue.finish(group, completedFrames: [], partialFrame: nil, interrupted: true, onScreen: onScreen)
        try expect(queue.jobs.map(\.window) == [survivor.identity], "only the still-visible job can continue")
    }

    var afterCompletion = RefitVisibility(group)
    afterCompletion.completed(frame: group.target,
                              onScreen: [desktopWindow(73, frame: group.target), survivor])
    try expect(afterCompletion.missing(onScreen: [survivor]).isEmpty, "a member already refitted may leave the screen")
}

checks.run("Stage B resetting adjusted ratios refits the affected surviving zone IDs") {
    var monitor = try configMonitor()
    guard let base = monitor.effective else { throw CheckFailure(description: "missing base layout") }
    let top = base.frames(in: wideArea)[1]
    var shifted = top.rect
    shifted.size.height -= 135
    let adjusted = LayoutEditor(area: wideArea).resizeZone(base, zone: top.id, from: top.rect, to: shifted)
    try expect(monitor.adjust(adjusted), "persists the adjusted structure")
    let before = adjusted.frames(in: wideArea)
    monitor.resetRatios()
    guard let after = monitor.effective?.frames(in: wideArea) else { throw CheckFailure(description: "missing reset layout") }
    let windows = before.enumerated().map { desktopWindow(UInt32($0.offset + 40), frame: $0.element.rect) }
    let jobs = SplitResize.affected(windows: windows, before: before, after: after,
                                   monitor: monitor.identity, recorded: [:], excluded: [])
    try expect(jobs.map(\.zone) == [before[1].id, before[2].id], "only zones with different frames refit")
    try expect(jobs.map(\.target) == [after[1].rect, after[2].rect], "refits to the saved ratio")
}

checks.run("Stage A undo routing keeps typing and layout history separate") {
    try expect(SettingsUndoDestination.resolve(settingsIsKey: true, editingText: true) == .text,
               "an active settings text field gets typing undo")
    try expect(SettingsUndoDestination.resolve(settingsIsKey: true, editingText: false) == .layout,
               "the layout history gets undo with no active editor")
    try expect(SettingsUndoDestination.resolve(settingsIsKey: false, editingText: true) == .unavailable,
               "a different window cannot undo the layout")
}

checks.run("Stage A submitting the displayed rounded percentage leaves all 1281 points intact") {
    let area = CGRect(x: 0, y: 0, width: 5120, height: 2160)
    let first = 1281.0 / 5120
    let layout = try LayoutPreset.grid(columnWidths: [first, 1 - first], rowCounts: [1, 1])
    let zone = layout.frames(in: area)[0]
    try expect(zone.rect.width == 1281, "fixture uses a width whose displayed percentage is rounded")
    try expect(SizeFieldSubmission.parse("25", displayed: "25", percent: true, axisLength: area.width) == .unchanged,
               "Return with unchanged text must not produce a 1280 pt edit")
    try expect(SizeFieldSubmission.parse(" 25 ", displayed: "25", percent: true, axisLength: area.width) == .unchanged,
               "surrounding whitespace is not a geometry edit")
    try expect(SizeFieldSubmission.parse("26", displayed: "25", percent: true, axisLength: area.width) == .points(1331),
               "an edited percentage is still applied")
    try expect(SizeFieldSubmission.parse("1281", displayed: "1281", percent: false, axisLength: area.width) == .unchanged,
               "unchanged point input also does nothing")
}

checks.run("Stage A failed config installation leaves the primary and previous bytes unchanged") {
    try withConfigStore { store in
        var monitor = try configMonitor()
        try store.save(LayoutConfig(monitors: [monitor]))
        monitor.layouts[0].name = "現在"
        try store.save(LayoutConfig(monitors: [monitor]))
        let before = try Data(contentsOf: store.url)
        let previous = try Data(contentsOf: store.previousURL)
        monitor.layouts[0].name = "保存失敗"
        let next = LayoutConfig(monitors: [monitor])

        // An immutable destination still allows the temporary write but prohibits the rename.
        for locked in [store.url, store.previousURL] {
            let files = FileManager.default
            try files.setAttributes([.immutable: true], ofItemAtPath: locked.path)
            defer { try? files.setAttributes([.immutable: false], ofItemAtPath: locked.path) }
            var failed = false
            do { try store.save(next) } catch is POSIXError { failed = true }
            try expect(failed, "expected installation to fail with \(locked.lastPathComponent) locked")
            try expect(try Data(contentsOf: store.url) == before, "original primary survives")
            try expect(try Data(contentsOf: store.previousURL) == previous, "original previous version survives")
        }
    }
}

checks.run("The menu icon warns for pending permission or a real failure and shows pause separately") {
    try expect(MenuBarIndicator.resolve(permission: nil, failed: false, paused: false) == .warning,
               "permission check pending")
    try expect(MenuBarIndicator.resolve(permission: false, failed: false, paused: false) == .warning,
               "permission missing")
    try expect(MenuBarIndicator.resolve(permission: true, failed: true, paused: false) == .warning,
               "operation failed")
    try expect(MenuBarIndicator.resolve(permission: true, failed: false, paused: true) == .paused,
               "user pause has its own indicator")
    try expect(MenuBarIndicator.resolve(permission: false, failed: false, paused: true) == .warning,
               "missing permission takes precedence over pause")
    try expect(MenuBarIndicator.resolve(permission: true, failed: false, paused: false) == .normal,
               "an authorized app without failures or user pause")
}

checks.run("Refit publication finishes immediately only when the expected frames are visible") {
    guard let layout = try configMonitor().effective else { throw CheckFailure(description: "missing layout") }
    let zone = layout.frames(in: wideArea)[1]
    var target = zone.rect
    target.size.height -= 105
    let next = LayoutEditor(area: wideArea).resizeZone(layout, zone: zone.id, from: zone.rect, to: target)
    let first = desktopWindow(72, frame: zone.rect)
    let second = desktopWindow(73, frame: zone.rect)
    let monitor = try configMonitor().identity
    var queue = OutstandingRefits()
    queue.enqueue(SplitResize.affected(windows: [first, second], before: layout.frames(in: wideArea),
                                       after: next.frames(in: wideArea), monitor: monitor, recorded: [:], excluded: []))
    guard case let .group(group) = queue.next(onScreen: [first, second]) else {
        throw CheckFailure(description: "missing publication test group")
    }
    let doneFirst = desktopWindow(72, frame: target)
    let doneSecond = desktopWindow(73, frame: target)
    try expect(!RefitPublication.isReady(group, completed: [target, target], partial: nil,
                                         onScreen: [doneFirst, second], elapsed: 0.016),
               "one visible frame cannot satisfy two identical AX results")
    try expect(RefitPublication.isReady(group, completed: [target, target], partial: nil,
                                        onScreen: [doneFirst, doneSecond], elapsed: 0),
               "no delay when both frames are visible")
    let limited = target.insetBy(dx: 0, dy: -15)
    try expect(RefitPublication.isReady(group, completed: [target, limited], partial: nil,
                                        onScreen: [doneFirst, desktopWindow(73, frame: limited)], elapsed: 0.016),
               "a size-limited window publishes its actual frame rather than the exact target")
    try expect(!RefitPublication.isReady(group, completed: [target], partial: limited,
                                         onScreen: [doneFirst, second], elapsed: 0.19),
               "waits for a known partial write too")
    try expect(RefitPublication.isReady(group, completed: [target], partial: limited,
                                        onScreen: [doneFirst, second], elapsed: 0.2),
               "publication polling is bounded")
}

checks.run("Refit timing spans the release through the last observed window") {
    let first = desktopWindow(80).identity
    let second = desktopWindow(81).identity
    var timings = RefitTimings()
    timings.begin(at: 10, windows: [first, second])
    timings.complete(first, at: 10.25)
    try expect(timings.settled(pending: [second], now: 10.5).isEmpty, "no timing until the batch is done")
    timings.complete(second, at: 10.75)
    let done = timings.settled(pending: [], now: 11)
    try expect(done.count == 1 && done.first?.completed == 2 && done.first?.requested == 2 && done.first?.elapsed == 0.75,
               "uses the last refit time, not the later accounting poll")
    try expect(timings.settled(pending: [], now: 12).isEmpty, "reports once")
}

struct SwapFixture {
    let source: SwapOnSnap.Zone
    let destination: SwapOnSnap.Zone
    let dragged: DesktopWindow.Identity

    init(separateMonitors: Bool = false) {
        let monitor = DisplayIdentity(uuid: "test-display", vendor: 0, product: 0, serial: 0,
                                      name: "Test", width: 1600, height: 900)
        let other = DisplayIdentity(uuid: "test-other", vendor: 0, product: 0, serial: 0,
                                    name: "Other test", width: 800, height: 900)
        source = SwapOnSnap.Zone(id: UUID(), monitor: monitor, frame: CGRect(x: 0, y: 0, width: 800, height: 900))
        destination = SwapOnSnap.Zone(id: UUID(), monitor: separateMonitors ? other : monitor,
                                      frame: CGRect(x: separateMonitors ? -800 : 800, y: 0, width: 800, height: 900))
        dragged = desktopWindow(100, pid: 55).identity
    }

    func plan(_ windows: [DesktopWindow], recorded: [DesktopWindow.Identity: SnappedFrame] = [:],
              manual: Set<DesktopWindow.Identity> = [], previouslySnapped: Bool = true, sameZone: Bool = false,
              isReturn: Bool = false, enabled: Bool = true, option: Bool = false) -> SwapOnSnap.Plan {
        let from = isReturn ? destination : source
        let to = sameZone || isReturn ? source : destination
        let zones = [source, destination].filter { $0.monitor == to.monitor }.flatMap {
            Layout(zoneID: $0.id).frames(in: $0.frame)
        }
        return SwapOnSnap.plan(dragged: dragged, from: previouslySnapped ? from : nil, to: to,
                               destinationZones: zones, frontToBack: windows, recorded: recorded, manual: manual,
                               ownPID: 99, enabled: enabled, option: option)
    }
}

func occupantGroup(_ plan: SwapOnSnap.Plan) throws -> RefitGroup {
    guard case let .displace(group) = plan else { throw CheckFailure(description: "expected a swap occupant group") }
    return group
}

checks.run("Swap moves the occupant to the dragged window's source zone") {
    let fixture = SwapFixture()
    let occupant = desktopWindow(101, frame: fixture.destination.frame)
    let group = try occupantGroup(fixture.plan([occupant]))
    try expect(group.identities == [occupant.identity] && group.expected == fixture.destination.frame
               && group.target == fixture.source.frame && group.jobs[0].zone == fixture.source.id,
               "move the occupant first and record its new zone")
}

checks.run("Swap targets the source monitor across displays") {
    let fixture = SwapFixture(separateMonitors: true)
    let occupant = desktopWindow(101, frame: fixture.destination.frame)
    let group = try occupantGroup(fixture.plan([occupant]))
    try expect(group.jobs[0].monitor == fixture.source.monitor && group.jobs[0].monitor != fixture.destination.monitor
               && group.target == fixture.source.frame, "destination occupant is recorded on the source display")
}

checks.run("Swap separates same-app windows before snapping the dragged one") {
    let fixture = SwapFixture()
    let occupant = desktopWindow(101, pid: fixture.dragged.pid, frame: fixture.destination.frame)
    let drag = DesktopWindow(identity: fixture.dragged, layer: 0, frame: occupant.frame.offsetBy(dx: -20, dy: 0))
    let group = try occupantGroup(fixture.plan([drag, occupant]))
    try expect(group.matches(onScreen: [drag, occupant]), "the occupant can be matched alone at the start")
    let coincident = DesktopWindow(identity: fixture.dragged, layer: 0, frame: occupant.frame)
    try expect(try occupantGroup(fixture.plan([coincident, occupant])).identities == [occupant.identity],
               "the dragged window is never submitted as an occupant")
    try expect(!group.matches(onScreen: [coincident, occupant]) && group.matches(onScreen: [occupant]),
               "a coincident dragged window must be verified and excluded from both matching inputs")
}

checks.run("Swap moves a whole indistinguishable group only when all peers qualify") {
    let fixture = SwapFixture()
    let top = desktopWindow(101, frame: fixture.destination.frame)
    let peer = desktopWindow(102, frame: top.frame)
    let group = try occupantGroup(fixture.plan([top, peer]))
    try expect(group.identities == [top.identity, peer.identity] && group.matches(onScreen: [top, peer])
               && !group.canWrite(eligibility: [true, false]) && group.canWrite(eligibility: [true, true]),
               "require the exact group and eligibility for every member")
    try expect(fixture.plan([top, peer], manual: [peer.identity]) == .blocked,
               "one unsafe peer blocks moving the whole group")
}

checks.run("Swap takes only the frontmost snapped normal window in a stack") {
    let fixture = SwapFixture()
    let area = fixture.destination.frame
    let overlay = desktopWindow(101, pid: 70, layer: 2, frame: area)
    let own = desktopWindow(102, pid: 99, frame: area)
    let manual = desktopWindow(103, pid: 71, frame: area)
    let front = desktopWindow(104, pid: 72, frame: area)
    let back = desktopWindow(105, pid: 73, frame: area)
    let group = try occupantGroup(fixture.plan([overlay, own, manual, front, back], manual: [manual.identity]))
    try expect(group.identities == [front.identity], "leave the lower occupant from another app in place")
}

checks.run("Swap recognizes a size-limited occupant and preserves its original size") {
    let fixture = SwapFixture()
    let area = fixture.destination.frame
    let larger = CGRect(origin: area.origin, size: CGSize(width: area.width + 50, height: area.height))
    let occupant = desktopWindow(101, frame: larger)
    let oldSize = CGSize(width: 613, height: 724)
    let record = SnappedFrame(zone: fixture.destination.id, frame: larger, originalSize: oldSize)
    try expect(fixture.plan([occupant]) == .snapOnly, "a different frame without a current record does not count")
    let group = try occupantGroup(fixture.plan([occupant], recorded: [occupant.identity: record]))
    try expect(group.expected == larger && group.jobs[0].originalSize == oldSize,
               "use the recorded frame and retain the pre-snap size")
}

checks.run("Swap leaves occupants in place for free and manually placed dragged windows") {
    let fixture = SwapFixture()
    let occupant = desktopWindow(101, frame: fixture.destination.frame)
    try expect(fixture.plan([occupant], previouslySnapped: false) == .snapOnly
               && fixture.plan([occupant], manual: [fixture.dragged]) == .snapOnly,
               "only a known snapped source can initiate a swap")
}

checks.run("Swap keeps the existing behavior when dropped back into the same zone") {
    let fixture = SwapFixture()
    try expect(fixture.plan([desktopWindow(101, frame: fixture.source.frame)], sameZone: true) == .snapOnly,
               "do not displace occupants of the same zone")
}

checks.run("Swap stays disabled with Option or when snapping is off") {
    let fixture = SwapFixture()
    let occupant = desktopWindow(101, frame: fixture.destination.frame)
    try expect(fixture.plan([occupant], option: true) == .none && fixture.plan([occupant], enabled: false) == .none,
               "neither window moves while snapping is disabled")
}

checks.run("A failed occupant move still permits the dragged window to snap") {
    let completion = SwapOnSnap.completion(moved: 0, requested: 1, canContinue: true)
    try expect(completion == .incomplete && completion.shouldSnapDragged, "do not make the snap depend on the occupant result")
}

checks.run("A superseded swap ticket cancels the dragged snap even after an occupant move") {
    let sequence = DragSequence()
    let ticket = sequence.generation
    let completion = SwapOnSnap.completion(moved: 1, requested: 1, canContinue: sequence.advanced().includes(ticket))
    try expect(completion == .cancelled && !completion.shouldSnapDragged, "do not enqueue another write after cancellation")
}

checks.run("A return drag swaps the same occupant back to its former zone") {
    let fixture = SwapFixture(separateMonitors: true)
    let occupant = desktopWindow(101, frame: fixture.destination.frame)
    let first = try occupantGroup(fixture.plan([occupant]))
    let moved = desktopWindow(101, frame: first.target)
    let record = SnappedFrame(zone: first.jobs[0].zone, frame: first.target, originalSize: first.jobs[0].originalSize)
    let back = try occupantGroup(fixture.plan([moved], recorded: [moved.identity: record], isReturn: true))
    try expect(back.identities == first.identities && back.target == fixture.destination.frame
               && back.jobs[0].originalSize == first.jobs[0].originalSize, "reverse the placements without changing original size")
}

checks.run("Swap raises only when another normal window covers the landed occupant") {
    let fixture = SwapFixture()
    let zone = fixture.source.frame
    let landed = desktopWindow(101, frame: zone)
    let dragged = DesktopWindow(identity: fixture.dragged, layer: 0, frame: zone)
    let panel = desktopWindow(102, layer: 2, frame: zone)
    let overlapping = desktopWindow(103, frame: zone.offsetBy(dx: 20, dy: 10))
    try expect(!SwapOnSnap.shouldRaise(window: landed.identity, expected: zone, in: zone, excluding: fixture.dragged,
                                      frontToBack: [dragged, panel, landed, overlapping]), "ignore the dragged window and panel")
    try expect(SwapOnSnap.shouldRaise(window: landed.identity, expected: zone, in: zone, excluding: fixture.dragged,
                                     frontToBack: [dragged, overlapping, landed]), "raise only a covered occupant")
}

checks.run("Stale refits report the expected and observed frame without rescheduling") {
    let fixture = SwapFixture()
    let occupant = desktopWindow(101, frame: fixture.destination.frame)
    let group = try occupantGroup(fixture.plan([occupant]))
    var queue = OutstandingRefits()
    let observed = occupant.frame.offsetBy(dx: 0, dy: 1)
    for frame in [observed, nil] as [CGRect?] {
        queue.enqueue(group.jobs)
        var reports: [(CGRect, CGRect?)] = []
        let next = queue.next(onScreen: frame.map { [desktopWindow(101, frame: $0)] } ?? []) { job, actual in
            reports.append((job.expected, actual))
        }
        try expect(next == nil && queue.jobs.isEmpty && reports.count == 1, "still drop the stale job exactly once")
        try expect(reports[0].0 == occupant.frame && reports[0].1 == frame, "report the stale input, including disappearance")
    }
}

let edgeFixture = CGRect(x: 200, y: 300, width: 500, height: 400)
let edgeWindow = desktopWindow(170, frame: edgeFixture)

checks.run("Resize chooses the changing edge from outside all four sides") {
    let f = edgeFixture
    let cases: [(CGPoint, CGRect, CGRect)] = [
        (CGPoint(x: 197, y: 500), CGRect(x: 175, y: 300, width: 525, height: 400), f.offsetBy(dx: -500, dy: 0)),
        (CGPoint(x: 703, y: 500), CGRect(x: 200, y: 300, width: 525, height: 400), f.offsetBy(dx: 500, dy: 0)),
        (CGPoint(x: 450, y: 297), CGRect(x: 200, y: 275, width: 500, height: 425), f.offsetBy(dx: 0, dy: -400)),
        (CGPoint(x: 450, y: 703), CGRect(x: 200, y: 300, width: 500, height: 425), f.offsetBy(dx: 0, dy: 400)),
    ]
    for (point, frame, adjacent) in cases {
        let neighbor = desktopWindow(171, frame: adjacent)
        let press = ResizePress(point: point, hit: neighbor, candidates: [neighbor, edgeWindow])
        let resized = desktopWindow(170, frame: frame)
        let result = press.observation(in: [neighbor, resized], pointer: CGPoint(x: point.x + (frame.minX + frame.maxX - f.minX - f.maxX), y: point.y + (frame.minY + frame.maxY - f.minY - f.maxY)), travelled: true)
        try expect(result?.window == edgeWindow && result?.kind == .resize && result?.boundaryFrame == frame,
                   "the unchanged neighbor can never win over the resized window")
    }
}

checks.run("Resize works from outside with an empty adjacent zone") {
    let press = ResizePress(point: CGPoint(x: 703, y: 500), hit: nil, candidates: [edgeWindow])
    let resized = desktopWindow(170, frame: CGRect(x: 200, y: 300, width: 508, height: 400))
    try expect(press.observation(in: [resized], pointer: CGPoint(x: 711, y: 500), travelled: true)?.window == edgeWindow,
               "an outside press does not need any hit window")
}

checks.run("Resize at an outside corner observes both pressed edges") {
    let press = ResizePress(point: CGPoint(x: 703, y: 703), hit: nil, candidates: [edgeWindow])
    let expanded = CGRect(x: 200, y: 300, width: 530, height: 430)
    let result = press.observation(in: [desktopWindow(170, frame: expanded)], pointer: CGPoint(x: 733, y: 733), travelled: true)
    try expect(result?.kind == .resize && result?.boundaryFrame == expanded, "allow both axes at the corner")
}

checks.run("Resize ignores unchanged neighbors and unpressed edges") {
    let neighbor = desktopWindow(171, frame: edgeFixture.offsetBy(dx: 500, dy: 0))
    let press = ResizePress(point: CGPoint(x: 703, y: 500), hit: neighbor, candidates: [neighbor, edgeWindow])
    try expect(press.observation(in: [neighbor, edgeWindow], pointer: CGPoint(x: 713, y: 500), travelled: true) == nil, "proximity alone cannot adjust zones")
    let otherEdge = desktopWindow(170, frame: CGRect(x: 190, y: 300, width: 510, height: 400))
    try expect(press.observation(in: [neighbor, otherEdge], pointer: CGPoint(x: 713, y: 500), travelled: true) == nil, "the left edge was not pressed")
}

checks.run("An ordinary move keeps the hit window as the snap and swap source") {
    let neighbor = desktopWindow(171, frame: edgeFixture.offsetBy(dx: 500, dy: 0))
    let press = ResizePress(point: CGPoint(x: 703, y: 500), hit: neighbor, candidates: [edgeWindow, neighbor])
    let moved = desktopWindow(171, frame: neighbor.frame.offsetBy(dx: 60, dy: 20))
    let resized = desktopWindow(170, frame: CGRect(x: 200, y: 300, width: 508, height: 400))
    let observation = press.observation(in: [moved, resized], pointer: CGPoint(x: 763, y: 520), travelled: true)
    try expect(observation?.kind == .move && observation?.window == neighbor, "only the moved hit window owns the snap")
    try expect(press.observation(in: [neighbor, resized], pointer: CGPoint(x: 711, y: 500), travelled: true, lockedToHit: true) == nil,
               "edge candidates stay discarded after a move is observed")
}

checks.run("Resize observes a changing window across stacked frames") {
    let front = desktopWindow(171, frame: edgeFixture)
    let press = ResizePress(point: CGPoint(x: 700, y: 500), hit: front, candidates: [front, edgeWindow])
    let resized = desktopWindow(170, frame: CGRect(x: 200, y: 300, width: 520, height: 400))
    try expect(press.observation(in: [front, resized], pointer: CGPoint(x: 720, y: 500), travelled: true)?.window == edgeWindow,
               "a visually higher window is irrelevant if its frame stays still")
}

checks.run("A click with transient top and bottom changes has no drag intent") {
    let point = CGPoint(x: 450, y: 300)
    let press = ResizePress(point: point, hit: edgeWindow, candidates: [edgeWindow])
    let jitter = desktopWindow(170, frame: edgeFixture.insetBy(dx: 0, dy: -1))
    try expect(!press.travelled(to: point) && press.observation(in: [jitter], pointer: point, travelled: false) == nil,
               "a 2 pt transient frame change on a click cannot resize or make a window manual")
}

checks.run("Resize accepts a real one-point drag and ignores incidental changes on another axis") {
    let point = CGPoint(x: 699, y: 500)
    let press = ResizePress(point: point, hit: edgeWindow, candidates: [edgeWindow])
    let resized = desktopWindow(170, frame: CGRect(x: 200, y: 299, width: 501, height: 402))
    let travelled = press.travelled(to: CGPoint(x: 700, y: 500))
    let result = press.observation(in: [resized], pointer: CGPoint(x: 700, y: 500), travelled: travelled)
    try expect(result?.kind == .resize && result?.boundaryFrame == CGRect(x: 200, y: 300, width: 501, height: 400),
               "pointer travel allows a one-point change on the pressed edge only")
}

checks.run("Option prevents a recognized outside-edge resize from changing a zone") {
    let layout = try LayoutPreset.two.makeLayout()
    let area = CGRect(x: 200, y: 300, width: 1000, height: 400)
    let zone = layout.frames(in: area)[0]
    let press = ResizePress(point: CGPoint(x: 703, y: 500), hit: nil, candidates: [edgeWindow])
    let resized = desktopWindow(170, frame: CGRect(x: 200, y: 300, width: 510, height: 400))
    guard let frame = press.observation(in: [resized], pointer: CGPoint(x: 713, y: 500), travelled: true)?.boundaryFrame else {
        throw CheckFailure(description: "expected a resize observation")
    }
    try expect(SplitResize.adjusted(layout, area: area, zone: zone.id, initial: edgeFixture, released: frame,
                                    enabled: true, option: false) != nil, "the gesture can change this boundary")
    try expect(SplitResize.adjusted(layout, area: area, zone: zone.id, initial: edgeFixture, released: frame,
                                    enabled: true, option: true) == nil, "Option keeps the layout intact")
}

checks.run("A disappearing resize candidate cannot win settlement") {
    let press = ResizePress(point: CGPoint(x: 703, y: 500), hit: nil, candidates: [edgeWindow])
    let resized = desktopWindow(170, frame: CGRect(x: 200, y: 300, width: 510, height: 400))
    let first = press.observation(in: [resized], pointer: CGPoint(x: 713, y: 500), travelled: true)
    let settlement = DropFrameSettlement<ResizePress.Observation>(releasedAt: 0)
    guard case let .waiting(pending) = settlement.observing(first, at: 0.02),
          case .waiting = pending.observing(press.observation(in: [], pointer: CGPoint(x: 713, y: 500), travelled: true), at: 0.04) else {
        throw CheckFailure(description: "a lost candidate must not settle using its last known frame")
    }
}

checks.run("An outside-edge re-grab can carry an earlier real resize") {
    let first = ResizePress(point: CGPoint(x: 703, y: 500), hit: nil, candidates: [edgeWindow])
    let intermediate = desktopWindow(170, frame: CGRect(x: 200, y: 300, width: 520, height: 400))
    guard let observed = first.observation(in: [intermediate], pointer: CGPoint(x: 723, y: 500), travelled: true) else {
        throw CheckFailure(description: "expected a real resize at re-grab")
    }
    let next = ResizePress(point: CGPoint(x: 723, y: 500), hit: nil, candidates: [intermediate])
    let carried = SplitResize.interruptedRelease(start: edgeFixture, latest: observed.frame,
                                                  resized: observed.kind == .resize, committedZone: edgeFixture,
                                                  regrabbed: next.candidates.contains { $0.identity == observed.window.identity },
                                                  enabled: true, option: false)
    try expect(carried == .carry(edgeFixture), "retain the committed boundary even when the next press hits no window")
}

checks.run("Swap preflights dragged eligibility before displacement and can retry a transient lookup") {
    let frame = edgeFixture
    let rejected = SwapOnSnap.preflight(expected: frame, current: frame, eligible: false)
    try expect(rejected == .rejected && !SwapOnSnap.completion(moved: 0, requested: 1, canContinue: true,
                                                              preflight: rejected).shouldSnapDragged,
               "an ineligible dragged window cannot start either write")
    try expect(SwapOnSnap.preflight(expected: frame, current: frame.offsetBy(dx: 1, dy: 0), eligible: true) == .rejected,
               "a changed WindowServer frame cannot authorize displacement")
    let transient = SwapOnSnap.preflight(expected: frame, current: frame, eligible: nil)
    try expect(transient == .retrySnap && SwapOnSnap.completion(moved: 0, requested: 1, canContinue: true,
                                                               preflight: transient).shouldSnapDragged,
               "an unavailable AX preflight can fall back to the ordinary snap without displacement")
}

checks.run("Cancelled displacement reconciles an acknowledged position write by window identity") {
    let fixture = SwapFixture(separateMonitors: true)
    let occupant = desktopWindow(101, frame: fixture.destination.frame.insetBy(dx: -30, dy: 0))
    let originalSize = CGSize(width: 610, height: 720)
    let record = SnappedFrame(zone: fixture.destination.id, frame: occupant.frame, originalSize: originalSize)
    let group = try occupantGroup(fixture.plan([occupant], recorded: [occupant.identity: record]))
    let partial = CGRect(origin: group.target.origin, size: occupant.frame.size)
    let stranger = desktopWindow(102, frame: partial)
    try expect(SwapOnSnap.confirmedPartial(group, frame: partial, completed: [:], onScreen: [stranger]) == nil,
               "the predicted frame is insufficient without the occupant ID")
    let moved = desktopWindow(101, frame: partial)
    let confirmed = SwapOnSnap.confirmedPartial(group, frame: partial, completed: [:], onScreen: [moved, stranger])
    try expect(confirmed?.0.window == occupant.identity && confirmed?.0.zone == fixture.source.id
               && confirmed?.0.monitor == fixture.source.monitor && confirmed?.0.originalSize == originalSize
               && confirmed?.1 == partial, "retain the source zone and original size despite the missing AX read-back")
    let zone = Layout(zoneID: fixture.source.id).frames(in: group.target)
    let movedRecord = SnappedFrame(zone: fixture.source.id, frame: partial, originalSize: originalSize)
    try expect(SplitResize.snapped(window: moved, zones: zone, recorded: movedRecord, excluded: false)?.originalSize
               == originalSize, "the partial frame can be recognized on the next drag")
}

checks.run("Resize ranks simultaneous stacked changes by pointer motion and rejects ties") {
    let front = desktopWindow(171, frame: edgeFixture)
    let press = ResizePress(point: CGPoint(x: 700, y: 500), hit: front, candidates: [front, edgeWindow])
    let pointer = CGPoint(x: 733, y: 500)
    let transient = desktopWindow(171, frame: CGRect(x: 200, y: 300, width: 501, height: 400))
    let stepped = desktopWindow(170, frame: CGRect(x: 200, y: 300, width: 528, height: 400))
    try expect(press.observation(in: [transient, stepped], pointer: pointer, travelled: true)?.window == edgeWindow,
               "a 1 pt change in front loses to a stepped resize close to the actual travel")
    let alsoStepped = desktopWindow(171, frame: CGRect(x: 200, y: 300, width: 529, height: 400))
    try expect(press.observation(in: [alsoStepped, stepped], pointer: pointer, travelled: true) == nil,
               "two similarly plausible edges cannot change the layout")
    try expect(press.observation(in: [stepped], pointer: CGPoint(x: 680, y: 500), travelled: true) == nil,
               "an edge moving against the pointer does not qualify")
}

checks.run("A click on re-grab applies the preceding real resize only") {
    try expect(SplitResize.releaseAction(travelled: false, resized: false, carriesResize: true) == .applyCarriedResize,
               "keep the first gesture even when the second is just a click")
    try expect(SplitResize.releaseAction(travelled: false, resized: true, carriesResize: false) == .ignore,
               "a standalone click cannot turn a transient frame into a resize")
}

checks.run("A move after a resize re-grab stays eligible for normal snap and size restore") {
    try expect(SplitResize.releaseAction(travelled: true, resized: false, carriesResize: true) == .ordinary,
               "the carried resize must not intercept a normal move")
    let current = edgeFixture.offsetBy(dx: 60, dy: 40)
    let motion = DragMotion(initial: edgeFixture).observing(current)
    let originalSize = CGSize(width: 320, height: 270)
    let point = CGPoint(x: current.midX, y: current.minY + 10)
    try expect(DragDecision.release(motion: motion, frame: current, point: point, zone: edgeFixture,
                                   originalSize: originalSize, enabled: true, option: false)
               == .snap(target: edgeFixture, originalSize: originalSize), "keep the pre-snap size for the next zone")
    guard case let .restore(target) = DragDecision.release(motion: motion, frame: current, point: point, zone: nil,
                                                           originalSize: originalSize, enabled: true, option: false) else {
        throw CheckFailure(description: "an ordinary move out of all zones should restore")
    }
    try expect(target.size == originalSize, "restore the original size after re-grab")
}

checks.run("A fully verified displaced group may raise one member over a covering window") {
    let fixture = SwapFixture()
    let first = desktopWindow(101, frame: fixture.destination.frame)
    let second = desktopWindow(102, frame: fixture.destination.frame)
    let group = try occupantGroup(fixture.plan([first, second]))
    let cover = desktopWindow(103, pid: 61, frame: group.target)
    let landed = [desktopWindow(101, frame: group.target), desktopWindow(102, frame: group.target)]
    try expect(SwapOnSnap.shouldRaiseGroup(group, completed: [group.target, group.target], excluding: fixture.dragged,
                                          frontToBack: [cover] + landed), "a fully observed group can raise a verified member")
    try expect(!SwapOnSnap.shouldRaiseGroup(group, completed: [group.target, group.target], excluding: fixture.dragged,
                                           frontToBack: [cover, landed[0]]), "do not raise if a member is missing")
    try expect(!SwapOnSnap.shouldRaiseGroup(group, completed: [group.target, group.target], excluding: fixture.dragged,
                                           frontToBack: landed + [cover]), "no raise is needed when the group is already visible")
}

checks.run("Resize accepts one edge that is ahead of the pointer sample") {
    let press = ResizePress(point: CGPoint(x: 700, y: 500), hit: edgeWindow, candidates: [edgeWindow])
    let frame = CGRect(x: 200, y: 300, width: 525, height: 400)
    let observed = press.observation(in: [desktopWindow(170, frame: frame)],
                                     pointer: CGPoint(x: 708, y: 500), travelled: true)
    try expect(observed?.boundaryFrame == frame, "a 25 pt edge leads an 8 pt pointer sample")
}

checks.run("A corner keeps both edges when one axis lags or has zero or opposite 1 pt travel") {
    let press = ResizePress(point: CGPoint(x: 700, y: 700), hit: edgeWindow, candidates: [edgeWindow])
    let frame = CGRect(x: 200, y: 300, width: 525, height: 430)
    let resized = desktopWindow(170, frame: frame)
    for y in [708, 700, 699] {
        let observed = press.observation(in: [resized], pointer: CGPoint(x: 708, y: y), travelled: true)
        try expect(observed?.boundaryFrame == frame, "keep both edges even when pointer y=\(y)")
    }
}

checks.run("Stacked resize still chooses the trailing pointer's real window over 1 pt jitter") {
    let front = desktopWindow(171, frame: edgeFixture)
    let press = ResizePress(point: CGPoint(x: 700, y: 500), hit: front, candidates: [front, edgeWindow])
    let jitter = desktopWindow(171, frame: CGRect(x: 200, y: 300, width: 501, height: 400))
    let resized = desktopWindow(170, frame: CGRect(x: 200, y: 300, width: 525, height: 400))
    let chosen = press.observation(in: [jitter, resized], pointer: CGPoint(x: 708, y: 500), travelled: true)
    try expect(chosen?.window == edgeWindow, "the 1 pt foreground change does not beat the real resize")
}

checks.run("A real resize returning to the press point differs from a click with jitter") {
    let point = CGPoint(x: 450, y: 300)
    let press = ResizePress(point: point, hit: edgeWindow, candidates: [edgeWindow])
    let resized = desktopWindow(170, frame: CGRect(x: 200, y: 275, width: 500, height: 425))
    let jitter = desktopWindow(170, frame: edgeFixture.insetBy(dx: 0, dy: -1))
    let returned = press.isDrag(releasedAt: point, observedTravel: true)
    try expect(press.observation(in: [resized], pointer: point, travelled: returned)?.kind == .resize,
               "real observed travel can return to the press point")
    try expect(press.observation(in: [edgeWindow], pointer: point, travelled: returned) == nil,
               "returning both pointer and frame to the start remains a no-op")
    try expect(!press.isDrag(releasedAt: point, observedTravel: false), "no travel still means no drag")
    for offset in [1, 2] {
        let noisyRelease = CGPoint(x: 450, y: 300 - offset)
        try expect(!press.isDrag(releasedAt: noisyRelease, observedTravel: false), "release jitter does not establish a drag")
        try expect(press.observation(in: [jitter], pointer: noisyRelease, travelled: true) == nil,
                   "symmetric frame jitter is also ignored if a dragged event was delivered")
    }
}

checks.run("Swap preflight is capped at 150 ms and cannot extend the operation deadline") {
    try expect(SwapOnSnap.preflightAllowance(remaining: 1) == 0.15, "a fresh swap has a short independent allowance")
    try expect(SwapOnSnap.preflightAllowance(remaining: 0.08) == 0.08, "the main deadline still limits the allowance")
    try expect(SwapOnSnap.preflightAllowance(remaining: -0.01) == 0, "nothing remains after the deadline")
    try expect(SwapOnSnap.completion(moved: 0, requested: 1, canContinue: true, preflight: .retrySnap).shouldSnapDragged,
               "expiration falls back to snapping the dragged window only")
}

print("\(checks.passed) passed, \(checks.failed) failed")
exit(checks.failed == 0 ? 0 : 1)

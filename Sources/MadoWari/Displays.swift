import AppKit
import LayoutCore
import MadoWariCore

extension DisplayIdentity {
    var description: String {
        "name=\(name.debugDescription) uuid=\(uuid ?? "unavailable") vendor=\(vendor) product=\(product) serial=\(serial) pixels=\(width)x\(height)"
    }
}

struct Display {
    let identity: DisplayIdentity
    let frame: CGRect
    let visible: CGRect
    let appKitFrame: CGRect
    let appKitVisibleFrame: CGRect
    let safeAreaInsets: NSEdgeInsets
    let primaryHeight: CGFloat
    let preset: DisplayLayout
    var layout: Layout
    @MainActor private static var defaults: [DisplayIdentity: Layout] = [:]

    var zones: [ZoneFrame] { layout.frames(in: visible) }

    func zoneIndex(at point: CGPoint, in zones: [ZoneFrame]) -> Int? {
        guard let id = layout.zone(at: point, in: visible) else { return nil }
        return zones.firstIndex { $0.id == id }
    }

    var description: String {
        let header = "\(identity.description) frame=\(describe(frame)) visible=\(describe(visible)) layout=\(preset.rawValue)"
        let lines = zones.enumerated().map { "  zone \($0.offset + 1): \(describe($0.element.rect))" }
        return ([header] + lines).joined(separator: "\n")
    }

    var appKitDescription: String {
        let insets = safeAreaInsets
        return "  NSScreen.frame=\(describe(appKitFrame)) NSScreen.visibleFrame=\(describe(appKitVisibleFrame)) safeAreaInsets=(top:\(insets.top), left:\(insets.left), bottom:\(insets.bottom), right:\(insets.right))"
    }

    @MainActor static func enumerate() -> [Display] {
        let screens = NSScreen.screens
        guard let primary = screens.first else { return [] }
        let height = primary.frame.height
        let menuBars = WindowServer.menuBarFrames()
        return screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            let id = number.uint32Value
            let mode = CGDisplayCopyDisplayMode(id)
            let width = mode?.pixelWidth ?? CGDisplayPixelsWide(id)
            let pixelHeight = mode?.pixelHeight ?? CGDisplayPixelsHigh(id)
            let uuid = CGDisplayCreateUUIDFromDisplayID(id).map {
                CFUUIDCreateString(nil, $0.takeRetainedValue()) as String
            }
            let identity = DisplayIdentity(uuid: uuid, vendor: CGDisplayVendorNumber(id),
                                           product: CGDisplayModelNumber(id), serial: CGDisplaySerialNumber(id),
                                           name: screen.localizedName, width: width, height: pixelHeight)
            let appKitFrame = screen.frame
            let appKitVisibleFrame = screen.visibleFrame
            let frame = DisplayCoordinates.ax(fromAppKit: appKitFrame, primaryHeight: height)
            let rawVisible = DisplayCoordinates.ax(fromAppKit: appKitVisibleFrame, primaryHeight: height)
            let visible = DisplayWorkArea.excludingMenuBar(from: rawVisible, on: frame, menuBars: menuBars)
            // Use the desktop orientation even when a rotated display reports an unrotated mode.
            let preset = DisplayLayout(name: identity.name, width: Int(frame.width), height: Int(frame.height))
            guard let layout = defaults[identity] ?? (try? preset.layout()) else { return nil }
            defaults[identity] = layout
            return Display(identity: identity, frame: frame, visible: visible, appKitFrame: appKitFrame,
                           appKitVisibleFrame: appKitVisibleFrame, safeAreaInsets: screen.safeAreaInsets, primaryHeight: height,
                           preset: preset, layout: layout)
        }
    }
}

func describe(_ rect: CGRect) -> String {
    "(\(rect.minX),\(rect.minY) \(rect.width)x\(rect.height))"
}

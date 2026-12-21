#if DEBUG
import Foundation
import ImageIO
import LayoutCore
import MadoWariCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor func renderSettings(to directory: URL) throws {
    enum RenderError: Error {
        case imageUnavailable(String)
    }

    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let fixtures: [(String, String, CGRect, LayoutPreset)] = [
        ("wide", "横長（見本）", CGRect(x: 0, y: 30, width: 5120, height: 2130), .fiveZones),
        ("portrait", "縦向き（見本）", CGRect(x: 0, y: 30, width: 1080, height: 1890), .twoRows),
    ]
    for (file, title, area, preset) in fixtures {
        let identity = DisplayIdentity(uuid: nil, vendor: 0, product: 0, serial: 0, name: title,
                                       width: Int(area.width), height: Int(area.height))
        let monitor = MonitorLayouts(identity: identity, initial: NamedLayout(name: "標準", layout: try preset.makeLayout()))
        let catalog = LayoutCatalog(preview: LayoutConfig(monitors: [monitor]),
                                    connected: [.init(id: monitor.id, name: title, area: area)])
        let model = SettingsModel(catalog: catalog)
        for (suffix, style): (String, ColorScheme) in [("light", .light), ("dark", .dark)] {
            let name = "\(file)-\(suffix).png"
            let output = directory.appendingPathComponent(name)
            let renderer = ImageRenderer(content: SettingsView(model: model, rendering: true)
                .frame(width: 1080, height: 680)
                .environment(\.colorScheme, style))
            guard let image = renderer.cgImage,
                  let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                throw RenderError.imageUnavailable(name)
            }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { throw RenderError.imageUnavailable(name) }
            print(output.path)
        }
    }
}
#endif

import AppKit

@MainActor enum MainMenu {
    static func install(settings: SettingsWindow) {
        let main = NSMenu()

        func submenu(_ title: String) -> NSMenu {
            let entry = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            entry.submenu = menu
            main.addItem(entry)
            return menu
        }

        let app = submenu("MadoWari")
        app.addItem(withTitle: "MadoWari を終了", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let edit = submenu("編集")
        let undo = edit.addItem(withTitle: "取り消し", action: #selector(SettingsWindow.undo(_:)), keyEquivalent: "z")
        undo.target = settings
        let redo = edit.addItem(withTitle: "やり直し", action: #selector(SettingsWindow.redo(_:)), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        redo.target = settings
        edit.addItem(.separator())
        edit.addItem(withTitle: "カット", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "コピー", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "ペースト", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "すべてを選択", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let window = submenu("ウインドウ")
        window.addItem(withTitle: "閉じる", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: "しまう", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        NSApp.mainMenu = main
        NSApp.windowsMenu = window
    }
}

import AppKit

/// HIG fix 1: the main menu. Haris stays an accessory app (owner choice A), so macOS
/// never shows this menu; it is installed only so AppKit can route the standard
/// shortcuts while the window is open: editing keys reach the focused field, ⌘W and
/// ⌘M reach the window, ⌘, opens Settings and ⌘Q quits.
final class MainMenu: NSObject, NSMenuItemValidation {
    let menu = NSMenu(title: "Main Menu")
    private let openSettings: () -> Void
    private let showAbout: () -> Void
    private var stopped = false

    init(openSettings: @escaping () -> Void, showAbout: @escaping () -> Void) {
        self.openSettings = openSettings
        self.showAbout = showAbout
        super.init()
        add("Haris", [
            item("About Haris", #selector(aboutHaris), "", target: self), .separator(),
            item("Settings…", #selector(settings), ",", target: self), .separator(),
            item("Quit Haris", #selector(NSApplication.terminate(_:)), "q")])
        add("File", [item("Close", #selector(NSWindow.performClose(_:)), "w")])
        add("Edit", [
            item("Undo", Selector(("undo:")), "z"), item("Redo", Selector(("redo:")), "z", [.command, .shift]), .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"), item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"), item("Select All", #selector(NSResponder.selectAll(_:)), "a")])
        add("Window", [item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")])
    }

    /// Haris is quitting: About and Settings… open nothing from now on.
    func stop() { stopped = true }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { !stopped }

    private func add(_ title: String, _ items: [NSMenuItem]) {
        let submenu = NSMenu(title: title)
        items.forEach(submenu.addItem)
        let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        top.submenu = submenu
        menu.addItem(top)
    }
    /// A nil target sends the action to whatever has focus.
    private func item(_ title: String, _ action: Selector, _ key: String, _ modifiers: NSEvent.ModifierFlags = .command,
                      target: AnyObject? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = target
        return item
    }
    @objc private func aboutHaris() { guard !stopped else { return }; showAbout() }
    @objc private func settings() { guard !stopped else { return }; openSettings() }
}

/// HIG fix 1: the standard About panel, with the name, the version (once, without a
/// repeated build number) and the copyright from Info.plist.
enum AboutHaris {
    static func show() {
        show(info: Bundle.main.infoDictionary ?? [:]) { options in
            NSApp.activate(ignoringOtherApps: true)
            NSApp.orderFrontStandardAboutPanel(options: options)
        }
    }
    static func show(info: [String: Any], present: ([NSApplication.AboutPanelOptionKey: Any]) -> Void) {
        var options: [NSApplication.AboutPanelOptionKey: Any] = [.applicationName: info["CFBundleName"] as? String ?? "Haris", .version: ""]
        if let version = info["CFBundleShortVersionString"] as? String { options[.applicationVersion] = version }
        if let copyright = info["NSHumanReadableCopyright"] as? String {
            options[NSApplication.AboutPanelOptionKey(rawValue: "Copyright")] = copyright
        }
        present(options)
    }
}

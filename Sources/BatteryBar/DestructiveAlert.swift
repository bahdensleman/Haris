import AppKit

/// A confirmation before something hard to undo: moving to the Trash,
/// clearing Reports. Per the HIG there is no default
/// button, so people read before acting: the action leads in the destructive
/// style and Return does nothing; Cancel answers Esc.
enum DestructiveAlert {
    static func make(_ message: String, informative: String = "", action: String) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = informative
        let go = alert.addButton(withTitle: action)
        go.hasDestructiveAction = true
        go.keyEquivalent = ""
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        return alert
    }

    /// The button that goes ahead.
    static func actionButton(_ alert: NSAlert) -> NSButton { alert.buttons[0] }

    /// Asks before an action; `action` names the button that goes ahead.
    static func ask(_ question: String, action: String = "Delete") -> Bool {
        confirmed(make(question, action: action).runModal())
    }

    /// True when the person chose the action.
    static func confirmed(_ response: NSApplication.ModalResponse) -> Bool { response == .alertFirstButtonReturn }
}

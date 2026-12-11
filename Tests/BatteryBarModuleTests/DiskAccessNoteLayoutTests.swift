import XCTest
import AppKit
@testable import BatteryBar

/// Issue #391: the Disk page's Full Disk Access note is as tall as its text and
/// button, never collapsed under the controls and never stretched over the page.
/// The real page is laid out offscreen in a window that is never shown, at the
/// sizes the main window allows (page = window content minus the 184-pt sidebar).
final class DiskAccessNoteLayoutTests: XCTestCase {
    /// The longest notes the controller writes (DiskController.accessNote()).
    static let plainNote = "Protected folders aren't measured without Full Disk Access. Automatic updates skip them without asking."
    static let carriedNote = "12 protected folders weren't measured. Automatic updates skip them without asking."
    /// Window content 940×620 … 1280×860, less the sidebar.
    static let sizes: [NSSize] = [NSSize(width: 756, height: 620), NSSize(width: 1096, height: 860),
                                  NSSize(width: 756, height: 860), NSSize(width: 1096, height: 620)]

    private final class Page {
        let window: NSWindow
        let view = DiskView()
        init(_ size: NSSize) {
            _ = NSApplication.shared
            window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let host = NSView(frame: NSRect(origin: .zero, size: size))
            window.contentView = host
            view.translatesAutoresizingMaskIntoConstraints = false
            host.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: host.trailingAnchor),
                view.topAnchor.constraint(equalTo: host.topAnchor),
                view.bottomAnchor.constraint(equalTo: host.bottomAnchor)
            ])
            view.render(DiskPageModel(scopes: ["Home", "Startup Disk"], chosen: 0, scanning: false, canRescan: false,
                                      canAct: false, canTrash: false, showLargest: false, status: "Not scanned yet.",
                                      result: nil, volumeNote: nil, columns: [], largest: [], largestSelected: nil,
                                      selection: ""))
            layout()
        }
        func layout() { window.contentView?.layoutSubtreeIfNeeded() }
        func show(_ text: String?) { view.showAccessNote(text); layout() }

        func all(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(all) }
        func find<T: NSView>(_ id: String, as type: T.Type = T.self) throws -> T {
            try XCTUnwrap(all(view).first { $0.accessibilityIdentifier() == id } as? T, "No \(id)")
        }
        /// A subview's frame in the page's (flipped) coordinates.
        func frame(_ subview: NSView) -> NSRect { subview.convert(subview.bounds, to: view) }
    }

    /// The height the note needs: its tallest item (the text wrapped at its own
    /// width, the button or the symbol) plus the 8-pt top and bottom insets.
    private func neededHeight(_ p: Page, note: NSView) throws -> CGFloat {
        let text = try p.find("disk.access.text", as: NSTextField.self)
        let allow = try p.find("disk.access.allow", as: NSButton.self)
        // If the text was squeezed to nothing, measure it at the width the row leaves it.
        let width = text.frame.width > 50 ? text.frame.width : max(100, note.frame.width - 24 - 20 - 20 - allow.fittingSize.width)
        let textHeight = try XCTUnwrap(text.cell).cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 10_000)).height
        let warning = (p.all(note).compactMap { $0 as? NSImageView }.first?.fittingSize.height) ?? 0
        return max(textHeight, allow.fittingSize.height, warning) + 16
    }

    /// Criteria 1–3 for one shown note.
    private func assertNoteFits(_ p: Page, _ label: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let note = try p.find("disk.access.note", as: NSView.self)
        let text = try p.find("disk.access.text", as: NSTextField.self)
        let allow = try p.find("disk.access.allow", as: NSButton.self)
        let status = try p.find("disk.status", as: NSTextField.self)
        let controls: [NSView] = [try p.find("disk.scope", as: NSPopUpButton.self), try p.find("disk.scan", as: NSButton.self),
                                  try p.find("disk.rescan", as: NSButton.self), try p.find("disk.mode", as: NSSegmentedControl.self)]
        XCTAssertFalse(note.isHiddenOrHasHiddenAncestor, "\(label): the note shows", file: file, line: line)

        // 1. As tall as its content, and the text and button lie inside it.
        let noteFrame = p.frame(note)
        let needed = try neededHeight(p, note: note)
        XCTAssertGreaterThan(noteFrame.height, 20, "\(label): the note isn't collapsed (\(noteFrame))", file: file, line: line)
        XCTAssertEqual(noteFrame.height, needed, accuracy: 2,
                       "\(label): the note is as tall as its text and button (needs \(needed), is \(noteFrame.height))",
                       file: file, line: line)
        let textFrame = p.frame(text)
        let allowFrame = p.frame(allow)
        XCTAssertGreaterThan(textFrame.height, 0, "\(label): the text has height", file: file, line: line)
        XCTAssertTrue(noteFrame.insetBy(dx: -0.5, dy: -0.5).contains(textFrame),
                      "\(label): the text \(textFrame) lies inside the note \(noteFrame)", file: file, line: line)
        XCTAssertTrue(noteFrame.insetBy(dx: -0.5, dy: -0.5).contains(allowFrame),
                      "\(label): Allow access \(allowFrame) lies inside the note \(noteFrame)", file: file, line: line)
        XCTAssertEqual(allowFrame.height, allow.fittingSize.height, accuracy: 1,
                       "\(label): Allow access keeps its own height, neither squeezed nor stretched", file: file, line: line)
        XCTAssertEqual(allowFrame.midY, noteFrame.midY, accuracy: 1.5,
                       "\(label): Allow access is centred in the note", file: file, line: line)
        let wrapped = try XCTUnwrap(text.cell).cellSize(forBounds: NSRect(x: 0, y: 0, width: textFrame.width, height: 10_000)).height
        XCTAssertGreaterThanOrEqual(textFrame.height, wrapped - 1, "\(label): the text isn't cut off", file: file, line: line)

        // 2. Below the controls row and above the status line, clear of every control.
        for control in controls {
            let controlFrame = p.frame(control)
            XCTAssertFalse(noteFrame.intersects(controlFrame),
                           "\(label): the note \(noteFrame) overlaps \(control.accessibilityIdentifier()) \(controlFrame)",
                           file: file, line: line)
            XCTAssertFalse(textFrame.intersects(controlFrame),
                           "\(label): the note text \(textFrame) overlaps \(control.accessibilityIdentifier()) \(controlFrame)",
                           file: file, line: line)
            XCTAssertFalse(allowFrame.intersects(controlFrame),
                           "\(label): Allow access overlaps \(control.accessibilityIdentifier())", file: file, line: line)
            XCTAssertGreaterThanOrEqual(noteFrame.minY, controlFrame.maxY - 0.5,
                                        "\(label): the note sits below the controls", file: file, line: line)
        }
        let statusFrame = p.frame(status)
        XCTAssertFalse(noteFrame.intersects(statusFrame), "\(label): the note overlaps the status line", file: file, line: line)
        XCTAssertLessThanOrEqual(noteFrame.maxY, statusFrame.minY + 0.5,
                                 "\(label): the status line sits below the note", file: file, line: line)
    }

    // MARK: - 1–3. Shown, at every window size, with both texts

    func testNoteFitsItsContentAtEveryWindowSize() throws {
        for size in Self.sizes {
            for text in [Self.plainNote, Self.carriedNote] {
                let p = Page(size)
                p.show(text)
                try assertNoteFits(p, "\(Int(size.width))×\(Int(size.height)) “\(text.prefix(12))…”")
            }
        }
    }

    /// 3. A tall page gives the extra height to the browser, not to the note.
    func testNoteDoesNotStretchOnATallPage() throws {
        let short = Page(NSSize(width: 1096, height: 620))
        short.show(Self.plainNote)
        let tall = Page(NSSize(width: 1096, height: 860))
        tall.show(Self.plainNote)
        let shortNote = short.frame(try short.find("disk.access.note", as: NSView.self))
        let tallNote = tall.frame(try tall.find("disk.access.note", as: NSView.self))
        let needed = try neededHeight(tall, note: try tall.find("disk.access.note", as: NSView.self))
        XCTAssertEqual(tallNote.height, needed, accuracy: 2, "The note keeps its own height on a tall page (\(tallNote))")
        XCTAssertEqual(tallNote.height, shortNote.height, accuracy: 2, "The window's height doesn't change the note")
        let browser = { (p: Page) in p.frame(try p.find("disk.card.browser", as: NSView.self)).height }
        XCTAssertGreaterThan(try browser(tall), try browser(short) + 200, "The browser takes the extra height")
    }

    /// The text takes the row's spare width; Allow access keeps to the trailing edge, 12 pt in.
    func testTextFillsTheRowAndTheButtonKeepsToTheTrailingEdge() throws {
        for size in Self.sizes {
            let p = Page(size)
            p.show(Self.plainNote)
            let label = "\(Int(size.width))×\(Int(size.height))"
            let note = p.frame(try p.find("disk.access.note", as: NSView.self))
            let text = p.frame(try p.find("disk.access.text", as: NSTextField.self))
            let allow = p.frame(try p.find("disk.access.allow", as: NSButton.self))
            XCTAssertEqual(note.maxX - allow.maxX, 12, accuracy: 1, "\(label): Allow access sits 12 pt from the trailing edge")
            // The row's 10-pt gap lies between alignment rects, so the frames may sit a little closer.
            XCTAssertGreaterThanOrEqual(allow.minX - text.maxX, 0, "\(label): the text stops before the button")
            XCTAssertLessThanOrEqual(allow.minX - text.maxX, 10.5, "\(label): the text runs up to the button (\(text), \(allow))")
        }
    }

    // MARK: - 4. Hidden takes no space

    func testHiddenNoteTakesNoSpace() throws {
        for size in Self.sizes {
            let baseline = Page(size)
            let toggled = Page(size)
            toggled.show(Self.plainNote)
            toggled.show(nil)
            let note = try toggled.find("disk.access.note", as: NSView.self)
            XCTAssertTrue(note.isHidden, "Hidden once access is on")
            let expected = baseline.frame(try baseline.find("disk.status", as: NSTextField.self)).minY
            let actual = toggled.frame(try toggled.find("disk.status", as: NSTextField.self)).minY
            XCTAssertEqual(actual, expected, accuracy: 0.5,
                           "\(Int(size.width))×\(Int(size.height)): the status line sits where it does without a note")
            let controlsBottom = baseline.frame(try baseline.find("disk.scope", as: NSPopUpButton.self)).maxY
            XCTAssertLessThan(expected - controlsBottom, 20, "Baseline: the status line follows the controls closely")
        }
    }

    // MARK: - 5. Show, hide, show again

    func testShowHideShowKeepsTheNoteFitted() throws {
        for size in [Self.sizes[0], Self.sizes[1]] {
            let p = Page(size)
            p.show(Self.plainNote)
            try assertNoteFits(p, "\(Int(size.width))×\(Int(size.height)) first show")
            p.show(nil)
            p.show(Self.carriedNote)
            try assertNoteFits(p, "\(Int(size.width))×\(Int(size.height)) shown again")
        }
    }
}

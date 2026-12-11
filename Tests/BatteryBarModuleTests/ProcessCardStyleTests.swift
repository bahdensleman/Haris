import AppKit
import XCTest
import BatteryBarCore
@testable import BatteryBar

// Owner-approved Phase 1.3 restyle. Offscreen synthetic views only.
final class ProcessCardStyleTests: XCTestCase {
    private let names = ["Synthetic Worker", "عامل 🧪 処理", "Third", "Fourth", "Fifth"]
    private func fixture(width: CGFloat, height: CGFloat, expanded: Bool) -> OverviewView {
        let view = OverviewView()
        view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let records = names.enumerated().map {
            ProcessRecord(rawExecutableName: $0.element, cpuPercent: FiniteNumber(Double(50 - $0.offset * 10))!,
                          rssBytes: UInt64(5 - $0.offset) << 30)!
        }
        let processes = ProcessDetail(records: records, memoryRecords: records)!
        let memory = MemoryDetail(total: 8 << 30, app: 4 << 30, wired: 0, compressed: 0, cached: 0,
                                  used: 4 << 30, swap: MemorySwap(used: 1 << 30, total: 8 << 30), pressureLevel: 1, freePercent: nil)!
        view.setCPUProcesses(processes)
        view.setMemoryDetails(memory, processes: processes)
        if expanded {
            for kind in ["cpu", "memory"] {
                if let card = ovFind(view, "overview.card.\(kind)"),
                   let button = ovAll(card).compactMap({ $0 as? NSButton }).first(where: { $0.title == "Show all 5" }),
                   let target = button.target as? NSObject, let action = button.action {
                    _ = target.perform(action, with: button)
                } else { XCTFail("Synthetic fixture must expose both disclosures") }
            }
        }
        view.layoutSubtreeIfNeeded()
        return view
    }
    private func fields(_ card: NSView) -> [NSTextField] {
        ovAll(card).compactMap { $0 as? NSTextField }.filter(ovShown)
    }
    private func rowFields(_ card: NSView) -> [(NSTextField, NSTextField)] {
        fields(card).filter { names.contains($0.stringValue) }.compactMap { name in
            guard let parent = name.superview,
                  let value = fields(parent).first(where: { $0 !== name }) else { return nil }
            return (name, value)
        }
    }
    private func textStart(_ field: NSTextField, in card: NSView) throws -> CGFloat {
        let cell = try XCTUnwrap(field.cell)
        let area = NSRect(x: 0, y: 0, width: 10_000, height: 10_000)
        let textWidth = field.attributedStringValue.boundingRect(with: area.size,
            options: [.usesLineFragmentOrigin, .usesFontLeading]).width
        let inset = cell is OverviewLabelCell ? 0 : max(0, cell.cellSize(forBounds: area).width - textWidth) / 2
        return field.convert(NSPoint(x: cell.titleRect(forBounds: field.bounds).minX + inset, y: 0), to: card).x
    }

    func testSectionsRowsSeparatorsAndFootersAlignWithHeaderEdges() throws {
        for (width, height) in [(756, 620), (1800, 1200)] as [(CGFloat, CGFloat)] {
            for expanded in [false, true] {
                let view = fixture(width: width, height: height, expanded: expanded)
                for kind in ["cpu", "memory"] {
                    let tag = "\(width)x\(height) \(kind) expanded=\(expanded)"
                    let card = try XCTUnwrap(ovFind(view, "overview.card.\(kind)"), tag)
                    let header = try XCTUnwrap(ovFind(card, "overview.title.\(kind)") as? NSTextField, tag)
                    let left = try textStart(header, in: card)
                    let right = card.bounds.width - left
                    let title = fields(card).first { $0.stringValue == "Top processes · \(kind == "cpu" ? "CPU" : "RSS")" }
                    XCTAssertNotNil(title, "\(tag): section label exists")
                    if let title { XCTAssertEqual(try textStart(title, in: card), left, accuracy: 0.5, "\(tag): section label left edge") }
                    let rows = rowFields(card)
                    XCTAssertEqual(rows.count, expanded ? 5 : 3, tag)
                    for (name, value) in rows {
                        XCTAssertEqual(try textStart(name, in: card), left, accuracy: 0.5, "\(tag): row name left edge")
                        XCTAssertEqual(ovTopFrame(value, in: card).maxX, right, accuracy: 0.5, "\(tag): value right edge")
                    }
                    let infoID = kind == "cpu" ? "overview.cpu.info" : "overview.memory.rssInfo"
                    let info = ovFind(card, infoID)
                    XCTAssertNotNil(info, "\(tag): info icon exists")
                    if let info {
                        XCTAssertEqual(ovTopFrame(info, in: card).maxX, right, accuracy: 0.5, "\(tag): info right edge")
                        if let title {
                            XCTAssertEqual(ovTopFrame(info, in: card).midY, ovTopFrame(title, in: card).midY, accuracy: 0.5, "\(tag): info shares label line")
                            XCTAssertLessThanOrEqual(ovTopFrame(title, in: card).maxX, ovTopFrame(info, in: card).minX, "\(tag): info follows label without collision")
                        }
                    }
                    for index in 0...1 {
                        guard let separator = ovFind(card, "overview.\(kind).separator.\(index)") else {
                            XCTFail("\(tag): separator \(index) must exist"); continue
                        }
                        let frame = ovTopFrame(separator, in: card)
                        XCTAssertEqual(frame.minX, left, accuracy: 0.5, "\(tag): separator left edge")
                        XCTAssertEqual(frame.maxX, right, accuracy: 0.5, "\(tag): separator right edge")
                    }
                    let footer = try XCTUnwrap(ovAll(card).compactMap { $0 as? NSButton }.first {
                        ovShown($0) && $0.title == (expanded ? "Show fewer" : "Show all 5")
                    }, tag)
                    XCTAssertEqual(ovTopFrame(footer, in: card).minX, left, accuracy: 0.5, "\(tag): disclosure left edge")
                    XCTAssertFalse(footer.isBordered, "\(tag): disclosure is a link")
                    if kind == "memory" {
                        let open = try XCTUnwrap(ovFind(card, "overview.memory.openActivityMonitor"), tag)
                        let openFrame = ovTopFrame(open, in: card), footerFrame = ovTopFrame(footer, in: card)
                        XCTAssertEqual(openFrame.maxX, right, accuracy: 0.5, "\(tag): Activity Monitor right edge")
                        XCTAssertLessThanOrEqual(footerFrame.maxX, openFrame.minX, "\(tag): footer links do not collide")
                        XCTAssertEqual(openFrame.midY, footerFrame.midY, accuracy: 0.5, "\(tag): footer links share one line")
                        let used = ovFind(card, "overview.memory.used") as? NSTextField
                        XCTAssertNotNil(used, "Used value exists")
                        let swap = try XCTUnwrap(ovFind(card, "overview.memory.swap"), tag)
                        if let used { XCTAssertEqual(try textStart(used, in: card), left, accuracy: 0.5, "\(tag): Used left edge") }
                        XCTAssertEqual(ovTopFrame(swap, in: card).maxX, right, accuracy: 0.5, "\(tag): Swap right edge")
                        for label in ["Used", "Swap"] {
                            let heading = fields(card).first { $0.stringValue == label }
                            XCTAssertNotNil(heading, "\(tag): \(label) heading exists")
                            if let heading {
                                if label == "Used" { XCTAssertEqual(try textStart(heading, in: card), left, accuracy: 0.5) }
                                else { XCTAssertEqual(ovTopFrame(heading, in: card).maxX, right, accuracy: 0.5) }
                            }
                        }
                    } else {
                        let gpu = try XCTUnwrap(ovFind(card, "overview.secondary.cpu"), tag)
                        // The synthetic default is unavailable but preserves the GPU anchor.
                        XCTAssertEqual(ovTopFrame(gpu, in: card).maxX, right, accuracy: 0.5, "CPU value column preserves header alignment")
                    }
                }
            }
        }
    }

    func testBothSeparatorsAreVisibleThinAndSeparateListFromFooter() throws {
        for (width, height) in [(756, 620), (856, 640), (1200, 800), (1800, 1200)] as [(CGFloat, CGFloat)] {
            for expanded in [false, true] {
                let view = fixture(width: width, height: height, expanded: expanded)
                for kind in ["cpu", "memory"] {
                    let card = try XCTUnwrap(ovFind(view, "overview.card.\(kind)"))
                    let rows = rowFields(card)
                    let footer = try XCTUnwrap(ovAll(card).compactMap { $0 as? NSButton }.first {
                        ovShown($0) && ["Show all 5", "Show fewer"].contains($0.title)
                    })
                    for index in 0...1 {
                        let id = "overview.\(kind).separator.\(index)"
                        guard let separator = ovFind(card, id) else { XCTFail("Missing visible separator \(id) at \(width)x\(height)"); continue }
                        XCTAssertTrue(ovShown(separator), id)
                        let frame = ovTopFrame(separator, in: card)
                        XCTAssertGreaterThan(frame.width, 0, id)
                        XCTAssertGreaterThan(frame.height, 0, id)
                        XCTAssertLessThanOrEqual(frame.height, 1, "\(id): thin rule")
                        XCTAssertTrue(card.bounds.contains(frame), id)
                        if index == 0 {
                            for (name, _) in rows { XCTAssertLessThanOrEqual(frame.maxY, ovTopFrame(name, in: card).minY, "Separator above process list") }
                        } else {
                            for (_, value) in rows { XCTAssertLessThanOrEqual(ovTopFrame(value, in: card).maxY, frame.minY, "Footer separator follows rows") }
                            XCTAssertLessThanOrEqual(frame.maxY, ovTopFrame(footer, in: card).minY, "Separator above footer")
                        }
                    }
                }
            }
        }
    }

    func testProcessTypographyUsesRegularSemanticLabelsAndMonospacedDigitsInBothAppearances() throws {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let view = fixture(width: 756, height: 620, expanded: true)
            view.appearance = NSAppearance(named: appearance)
            for kind in ["cpu", "memory"] {
                let card = try XCTUnwrap(ovFind(view, "overview.card.\(kind)"))
                let title = fields(card).first { $0.stringValue == "Top processes · \(kind == "cpu" ? "CPU" : "RSS")" }
                XCTAssertNotNil(title, "\(kind): small secondary section label")
                if let title, let font = title.font {
                    XCTAssertEqual(title.textColor, .secondaryLabelColor)
                    XCTAssertEqual(font, NSFont.systemFont(ofSize: font.pointSize, weight: .regular), "Section label is regular, not bold")
                    XCTAssertLessThanOrEqual(font.pointSize, 11, "Section label is small")
                }
                let rows = rowFields(card)
                XCTAssertEqual(rows.count, 5)
                for (name, value) in rows {
                    let nameFont = try XCTUnwrap(name.font), valueFont = try XCTUnwrap(value.font)
                    XCTAssertEqual(name.textColor, .labelColor)
                    XCTAssertEqual(nameFont, NSFont.systemFont(ofSize: nameFont.pointSize, weight: .regular))
                    XCTAssertEqual(name.lineBreakMode, .byTruncatingTail, "Long process names truncate at tail")
                    XCTAssertEqual(value.textColor, .secondaryLabelColor)
                    XCTAssertEqual(valueFont, NSFont.monospacedDigitSystemFont(ofSize: valueFont.pointSize, weight: .regular), "\(kind): numeric values use regular monospaced digits")
                }
            }
        }
    }
    private func polishMemory(level: Int32? = 1, swap: UInt64? = 1 << 30, used: UInt64 = 4 << 30) -> MemoryDetail {
        MemoryDetail(total: 8 << 30, app: used, wired: 0, compressed: 0, cached: 0, used: used,
                     swap: swap.flatMap { MemorySwap(used: $0, total: 8 << 30) }, pressureLevel: level, freePercent: nil)!
    }

    private func expand(_ kind: String, in view: NSView) throws {
        let card = try XCTUnwrap(ovFind(view, "overview.card.\(kind)"))
        let button = try XCTUnwrap(ovAll(card).compactMap { $0 as? NSButton }.first {
            ovShown($0) && $0.title == "Show all 5"
        })
        let target = try XCTUnwrap(button.target as? NSObject), action = try XCTUnwrap(button.action)
        _ = target.perform(action, with: button)
    }

    func testProcessCardsLeaveTwelvePointsBelowLastVisibleContentInEveryState() throws {
        let memoryStates: [(String, MemoryDetail?)] = [
            ("normal", polishMemory()), ("warning", polishMemory(level: 2)),
            ("critical", polishMemory(level: 4)), ("missing pressure and swap", polishMemory(level: nil, swap: nil)),
            ("unknown 3", polishMemory(level: 3)), ("unknown 7", polishMemory(level: 7)),
            ("zero used and swap", polishMemory(swap: 0, used: 0)), ("missing detail", nil)]
        let modes: [(cpuCount: Int, memoryCount: Int, cpuExpanded: Bool, memoryExpanded: Bool)] = [
            (0, 0, false, false), (1, 1, false, false), (3, 3, false, false),
            (5, 5, false, false), (5, 5, true, false), (5, 5, false, true), (5, 5, true, true),
            (5, 0, true, false), (0, 5, false, true)]
        let records = names.enumerated().map {
            ProcessRecord(rawExecutableName: $0.element, cpuPercent: FiniteNumber(Double(50 - $0.offset * 10))!,
                          rssBytes: UInt64(5 - $0.offset) << 30)!
        }
        for (width, height) in [(756, 620), (856, 640), (1200, 800), (1400, 900), (1800, 1200)] as [(CGFloat, CGFloat)] {
            for (state, memory) in memoryStates {
                for failed in [false, true] {
                    for mode in modes {
                        let view = fixture(width: width, height: height, expanded: false)
                        let processes = ProcessDetail(records: Array(records.prefix(mode.cpuCount)),
                                                      memoryRecords: Array(records.prefix(mode.memoryCount)))!
                        view.setCPUProcesses(processes)
                        view.setMemoryDetails(memory, processes: processes)
                        view.showActivityMonitorFailure(failed)
                        if mode.cpuExpanded { try expand("cpu", in: view) }
                        if mode.memoryExpanded { try expand("memory", in: view) }
                        view.layoutSubtreeIfNeeded()
                        let tag = "\(Int(width))x\(Int(height)) \(state) failure=\(failed) CPU=\(mode.cpuCount)/\(mode.cpuExpanded) Memory=\(mode.memoryCount)/\(mode.memoryExpanded)"
                        for kind in ["cpu", "memory"] {
                            let card = try XCTUnwrap(ovFind(view, "overview.card.\(kind)"), tag)
                            let content = ovAll(card).filter {
                                ovShown($0) && ($0 is NSControl || $0.accessibilityIdentifier().hasPrefix("overview.\(kind).separator."))
                            }
                            let last = try XCTUnwrap(content.max {
                                ovTopFrame($0, in: card).maxY < ovTopFrame($1, in: card).maxY
                            }, "\(tag): visible \(kind) content")
                            let bottomInset = card.bounds.maxY - ovTopFrame(last, in: card).maxY
                            let lastName = (last as? NSTextField)?.stringValue ?? (last as? NSButton)?.title ?? last.accessibilityIdentifier()
                            XCTAssertGreaterThanOrEqual(bottomInset, 12,
                                "\(tag): \(kind) needs at least 12 pt below last visible element [\(lastName)]")
                        }
                    }
                }
            }
        }
    }

    func testUsedAndSwapValuesHaveStrongerHierarchyThanTheirLabels() throws {
        let states: [(String, MemoryDetail?)] = [("available", polishMemory()),
            ("zero", polishMemory(swap: 0, used: 0)), ("missing swap", polishMemory(swap: nil)), ("missing detail", nil)]
        for (width, height) in [(756, 620), (1400, 900), (1800, 1200)] as [(CGFloat, CGFloat)] {
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                for (state, memory) in states {
                    let view = fixture(width: width, height: height, expanded: false)
                    view.appearance = NSAppearance(named: appearance)
                    view.setMemoryDetails(memory, processes: nil)
                    view.layoutSubtreeIfNeeded()
                    let card = try XCTUnwrap(ovFind(view, "overview.card.memory"))
                    for (title, id) in [("Used", "overview.memory.used"), ("Swap", "overview.memory.swap")] {
                        let tag = "\(Int(width))x\(Int(height)) \(appearance) \(state) \(title)"
                        let label = try XCTUnwrap(fields(card).first { $0.stringValue == title }, tag)
                        let value = try XCTUnwrap(ovFind(card, id) as? NSTextField, tag)
                        let labelFont = try XCTUnwrap(label.font, tag), valueFont = try XCTUnwrap(value.font, tag)
                        XCTAssertTrue(ovShown(value), tag)
                        XCTAssertGreaterThanOrEqual(valueFont.pointSize, labelFont.pointSize + 2, "\(tag): value is at least 2 pt larger than label")
                        let header = try XCTUnwrap(ovFind(card, "overview.title.memory") as? NSTextField, tag)
                        let contentWidth = card.bounds.width - 2 * (try textStart(header, in: card))
                        XCTAssertGreaterThanOrEqual(valueFont.pointSize, contentWidth >= 220 ? 13 : 12,
                                                   "\(tag): pair-value minimum also applies to zero and unavailable readings")
                        let allowedWeights = [NSFont.Weight.medium, .semibold].map {
                            NSFontManager.shared.weight(of: .systemFont(ofSize: valueFont.pointSize, weight: $0))
                        }
                        XCTAssertTrue(allowedWeights.contains(NSFontManager.shared.weight(of: valueFont)), "\(tag): value uses medium or semibold weight")
                        XCTAssertEqual(value.textColor, .labelColor, "\(tag): value uses primary colour")
                        XCTAssertEqual(label.textColor, .secondaryLabelColor, "\(tag): label remains secondary")
                    }
                }
            }
        }
    }

    func testProcessAndSummaryTypeRespondToContentWidthDuringResize() throws {
        // The 1082/1083 widths straddle a 220 pt content width. Resize the same
        // view through wide-short and tall sizes, then back to compact, so type
        // cannot remain stuck at one size. Short windows may retain compact type.
        for expanded in [false, true] {
            let view = fixture(width: 756, height: 620, expanded: expanded)
            for (width, height) in [(756, 620), (1400, 900), (1083, 620), (1200, 620), (1800, 620),
                                    (1800, 1200), (1082, 800), (1083, 800), (756, 620)] {
                view.frame = NSRect(x: 0, y: 0, width: width, height: height)
                view.layoutSubtreeIfNeeded()
                for kind in ["cpu", "memory"] {
                    let card = try XCTUnwrap(ovFind(view, "overview.card.\(kind)"))
                    let header = try XCTUnwrap(ovFind(card, "overview.title.\(kind)") as? NSTextField)
                    let contentWidth = card.bounds.width - 2 * (try textStart(header, in: card))
                    let large = contentWidth >= 220 && height > 620
                    let tag = "\(width)x\(height) \(kind) content=\(contentWidth) expanded=\(expanded)"
                    let rows = rowFields(card)
                    XCTAssertEqual(rows.count, expanded ? 5 : 3, tag)
                    for (name, value) in rows {
                        for field in [name, value] {
                            let font = try XCTUnwrap(field.font, tag)
                            XCTAssertGreaterThanOrEqual(font.pointSize, large ? 12 : 11, "\(tag): row type meets responsive minimum")
                        }
                    }
                    let title = try XCTUnwrap(fields(card).first { $0.stringValue == "Top processes · \(kind == "cpu" ? "CPU" : "RSS")" }, tag)
                    let titleFont = try XCTUnwrap(title.font, tag)
                    if large { XCTAssertGreaterThanOrEqual(titleFont.pointSize, 11, "\(tag): section label grows on large cards") }
                    else { XCTAssertGreaterThanOrEqual(titleFont.pointSize, 10, "\(tag): compact section label retains its readable minimum") }
                    if kind == "memory" {
                        for id in ["overview.memory.used", "overview.memory.swap"] {
                            let value = try XCTUnwrap(ovFind(card, id) as? NSTextField, tag)
                            XCTAssertGreaterThanOrEqual(try XCTUnwrap(value.font).pointSize, large ? 13 : 12,
                                                       "\(tag): \(id) meets responsive pair-value minimum")
                        }
                    }
                }
            }
        }
    }

}

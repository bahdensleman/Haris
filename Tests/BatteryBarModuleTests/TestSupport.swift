import AppKit
import XCTest
import Foundation
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// Shared synthetic rich source for module tests. It records every start and
/// never reads hardware; each test file adds its own result builders.
final class FakeSource: DetailedMonitoringSource {
    let source: SourceID
    var family: String {
        switch source {
        case .processDetail: return SourceID.cpuFast.rawValue
        case .networkDetail: return SourceID.networkFast.rawValue
        case .diskCapacity: return SourceID.diskFast.rawValue
        case .batteryHealth: return SourceID.batteryCharge.rawValue
        default: return source.rawValue
        }
    }
    let supportedMetrics: Set<MetricID>
    let supportedDetails: Set<DetailKind>
    /// Clock read when a start is recorded.
    var now: () -> Double = { 0 }
    var requests: [RichAcquisitionRequest] = []
    var terminals: [(MonitoringResult) -> Bool] = []
    var startTimes: [Double] = []
    var cancels = 0
    var finished: Set<Int> = []
    /// How a cancelled read is recorded; each file keeps its original choice.
    enum CancelRecording { case strong, weak, ignored }
    var cancelRecording = CancelRecording.strong
    // Knobs used by the per-file result builders.
    var value = 25.0
    var presence: BatteryPresence = .present
    var failedCharge = false

    init(_ source: SourceID) {
        self.source = source
        let shape: ([String], Set<DetailKind>)
        switch source {
        case .cpuFast: shape = (["cpu.usage"], [.cpu])
        case .gpuFast: shape = (["gpu.usage"], [.gpu])
        case .memoryFast: shape = (["memory.used", "memory.total", "memory.pressure"], [.memory])
        case .diskFast: shape = (["disk.read-rate", "disk.write-rate"], [.diskActivity])
        case .diskCapacity: shape = (["disk.used"], [.diskCapacity])
        case .networkFast: shape = (["network.download-rate", "network.upload-rate"], [.networkTraffic])
        case .networkDetail: shape = ([], [.networkInterface])
        case .processDetail: shape = ([], [.processes])
        case .sensors: shape = (["sensors.temperature", "sensors.fan-speed"], [.sensors])
        case .batteryCharge: shape = (["battery.charge"], [.batteryCharge])
        case .batteryHealth: shape = (["battery.cycles", "battery.health"], [.batteryHealth])
        }
        supportedMetrics = Set(shape.0.map { MetricCatalog.standard.resolve($0)! })
        supportedDetails = shape.1
    }
    func start(_ invocation: MonitoringInvocation, terminal: @escaping ([MetricSample]) -> Void) -> (() -> Void)? {
        XCTFail("Rich sources must use the detailed acquisition path"); return nil
    }
    func startResult(_ request: RichAcquisitionRequest, terminal: @escaping (MonitoringResult) -> Bool) -> MonitoringStart {
        startTimes.append(now()); requests.append(request); terminals.append(terminal)
        switch cancelRecording {
        case .strong: return .started(cancel: { self.cancels += 1 })
        case .weak: return .started(cancel: { [weak self] in self?.cancels += 1 })
        case .ignored: return .started(cancel: {})
        }
    }
    /// Display unit the real readers attach to each metric.
    static func unit(_ id: MetricID) -> MetricUnit {
        let name = id.rawValue
        if name.contains("rate") { return .bytesPerSecond }
        if name == "memory.pressure" { return .percent }
        if name.hasPrefix("memory.") || name == "disk.used" { return .bytes }
        if name == "sensors.temperature" { return .celsius }
        if name == "battery.cycles" || name == "sensors.fan-speed" { return .count }
        return .percent
    }
}

/// Shared synthetic preferences storage. Records each transaction phase and can
/// fail any of them; it never touches the owner's real settings.
final class FakePreferencesStorage: PreferencesPersistence {
    enum Phase: String, CaseIterable { case capture, stage, validate, commit, restore }
    var bytes: Data?
    var hidden: [String] = []
    var fail: Phase?
    var failRestore = false
    /// Models a partial durable write before a commit failure is reported.
    var writeBeforeCommitFailure = false
    /// false models storage that keeps nothing: commit and restore don't write.
    var persists = true
    /// true maps an empty restore snapshot back to "nothing saved".
    var emptyRestoreIsNil = true
    var calls: [Phase] = []
    var commits = 0
    var hook: ((Phase) -> Void)?
    var envelope: Data? { get { bytes } set { bytes = newValue } }
    var failCommit: Bool { get { fail == .commit } set { fail = newValue ? .commit : nil } }

    init() {}
    init(_ schema: PreferencesSchema) { bytes = try! JSONEncoder().encode(schema) }
    private func enter(_ phase: Phase) throws {
        calls.append(phase); hook?(phase)
        if fail == phase || (phase == .restore && failRestore) { throw PreferencesFailure.persistence }
    }
    func capture() throws -> Data { try enter(.capture); return bytes ?? Data() }
    func loadEnvelope() throws -> Data? { bytes }
    func legacyHidden() throws -> [String] { hidden }
    func legacySettings() throws -> [String: String] { [:] }
    func stage(_ envelope: Data) throws { try enter(.stage) }
    func validateStaged(_ envelope: Data) throws { try enter(.validate) }
    func commit(_ envelope: Data) throws {
        if writeBeforeCommitFailure && persists { bytes = envelope }
        try enter(.commit)
        if persists { bytes = envelope }
        commits += 1
    }
    func restore(_ snapshot: Data) throws {
        try enter(.restore)
        guard persists else { return }
        bytes = snapshot.isEmpty && emptyRestoreIsNil ? nil : snapshot
    }
}

/// Records what a separate status item would show, without allocating one.
final class ModuleUIRecorder {
    var visibility: [Bool] = []
    var applied = 0
    var snapshots: [ModuleSnapshot] = []
    var onVisible: (() -> Void)?
    var hooks: ModuleControllerUI {
        .init(configure: { _, _, _ in }, setVisible: { self.visibility.append($0); self.onVisible?() },
              apply: { snapshot, _ in self.applied += 1; self.snapshots.append(snapshot) })
    }
}

/// SC-008, on a page shown in the window (found by its "<page>.root" view):
/// - every control under it has a VoiceOver label; a titled push button or
///   checkbox may rely on its title, a pop-up may not;
/// - the window's key-view chain, followed as AppKit does (hidden and disabled
///   views are skipped), reaches every enabled control from the sidebar and
///   comes back to it, forward (Tab) and backward (Shift-Tab).
/// The real Tab key also depends on the system's keyboard navigation setting;
/// that part is in the owner checklist.
func assertLabelledAndReachableWithTab(_ window: NSView?, page: String, minimum: Int,
                                       file: StaticString = #filePath, line: UInt = #line) {
    func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
    guard let window, let root = all(window).first(where: { $0.accessibilityIdentifier() == page + ".root" }) else {
        return XCTFail("No \(page).root in the window", file: file, line: line)
    }
    func usable(_ view: NSView) -> Bool { !view.isHiddenOrHasHiddenAncestor && ((view as? NSControl)?.isEnabled ?? true) }
    func name(_ view: NSView) -> String { view.accessibilityIdentifier().isEmpty ? "\(type(of: view))" : view.accessibilityIdentifier() }
    // A control's own parts (macOS 27 builds a search field's buttons as subviews) are not separate controls;
    // a table's rows hold real controls, so they still count.
    func insideControl(_ view: NSView) -> Bool {
        var next = view.superview
        while let current = next, current !== root {
            if current is NSControl, !(current is NSTableView) { return true }
            next = current.superview
        }
        return false
    }
    let controls = all(root).filter { view in
        guard !view.isHiddenOrHasHiddenAncestor, !insideControl(view) else { return false }
        if let text = view as? NSTextView { return text.isSelectable }
        // Scrollers and plain images are not controls a person uses.
        guard view is NSControl, !(view is NSScroller), (view as? NSImageView)?.isEditable != false else { return false }
        return !(view is NSTextField) || (view as? NSTextField)?.isEditable == true
    }
    XCTAssertGreaterThanOrEqual(controls.count, minimum, "Controls on \(page)", file: file, line: line)
    for control in controls {
        let label = control.accessibilityLabel() ?? ""
        let title = (control as? NSButton).flatMap { $0 is NSPopUpButton ? nil : $0.title } ?? ""
        XCTAssertFalse(label.isEmpty && title.isEmpty, "\(name(control)) has a VoiceOver label", file: file, line: line)
    }
    guard let start = all(window).first(where: { $0 is SidebarNavButton }) else {
        return XCTFail("No sidebar", file: file, line: line)
    }
    let directions: [(String, (NSView) -> NSView?)] = [("Tab", { $0.nextKeyView }), ("Shift-Tab", { $0.previousKeyView })]
    for (key, step) in directions {
        var reached: Set<ObjectIdentifier> = []
        var next = step(start), steps = 0
        while let view = next, view !== start, steps < 2_000 {
            if usable(view) { reached.insert(ObjectIdentifier(view)) }
            next = step(view); steps += 1
        }
        XCTAssertTrue(next === start, "\(key) comes back to the sidebar", file: file, line: line)
        for control in controls where usable(control) && !reached.contains(ObjectIdentifier(control)) {
            XCTFail("\(key) reaches \(name(control))", file: file, line: line)
        }
    }
}

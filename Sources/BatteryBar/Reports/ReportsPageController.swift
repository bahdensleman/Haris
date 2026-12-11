import AppKit
import BatteryBarCore
import UniformTypeIdentifiers

/// Shows the app's one Reports history for the chosen period, in the shared
/// temperature unit, and follows new points while the page is shown.
final class ReportsPageController {
    let view = ReportsView()
    var model: ReportsPageModel? { view.model }
    private let recorder: () -> ReportsRecorder?
    private let commands: () -> (any TopbarCommands)?
    private let now: () -> Date
    private let calendar: Calendar
    private var period = ReportsPeriod.today
    private var unit = TemperatureUnit.celsius
    private var bound: ReportsRecorder?
    private var observer: UInt64?
    private var boundCommands: (any TopbarCommands)?
    private var commandsObserver: UInt64?
    private var revision: UInt64?
    private var attached = false
    private let exportEnvironment: ReportsExportEnvironment
    private var attachmentGeneration: UInt64 = 0
    private var pendingExport: ExportSession?

    /// One request owns its frozen data and both stages of the destination flow.
    private final class ExportSession {
        enum Phase { case scope, chooser, writing }
        let generation: UInt64
        let snapshot: ReportsCSVSnapshot
        weak var window: NSWindow?
        var sheet: ReportsExportSheet?
        weak var chooserSheet: NSWindow?
        var closeObserver: NSObjectProtocol?
        var phase = Phase.scope

        init(generation: UInt64, snapshot: ReportsCSVSnapshot, window: NSWindow) {
            self.generation = generation; self.snapshot = snapshot; self.window = window
        }
        deinit { if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) } }
    }

    init(recorder: @escaping () -> ReportsRecorder?, commands: @escaping () -> (any TopbarCommands)?,
         now: @escaping () -> Date = Date.init, calendar: Calendar = .current,
         exportEnvironment: ReportsExportEnvironment? = nil) {
        self.recorder = recorder; self.commands = commands
        self.now = now; self.calendar = calendar
        self.exportEnvironment = exportEnvironment ?? .live
        view.onRequest = { [weak self] in self?.handle($0) }
    }

    func attach() {
        detach()
        attached = true
        if let shared = recorder() {
            bound = shared
            observer = shared.observe { [weak self] in self?.render() }
        }
        unit = .celsius
        if let owner = commands() {
            boundCommands = owner
            commandsObserver = owner.observe { [weak self] _, snapshot in
                guard let self, self.attached, self.revision.map({ snapshot.revision >= $0 }) ?? true else { return }
                self.revision = snapshot.revision
                self.unit = snapshot.temperatureUnit
                self.render()
            }
        }
        render()
    }

    func detach() {
        attached = false
        attachmentGeneration &+= 1
        if let session = pendingExport { finishExport(session) }
        view.showExportError(nil)
        if let observer { bound?.removeObserver(observer) }
        if let commandsObserver { boundCommands?.removeObserver(commandsObserver) }
        observer = nil; bound = nil
        commandsObserver = nil; boundCommands = nil; revision = nil
    }

    /// Owners bound after the page was shown take effect at once.
    func ownersChanged() { if attached { attach() } }

    private func handle(_ request: ReportsPageRequest) {
        switch request {
        case .period(let choice):
            period = choice
            render()
        case .exportCSV:
            requestExport()
        }
    }

    /// Freeze both datasets when Export is requested, before the scope sheet.
    private func requestExport() {
        guard attached, pendingExport == nil, let window = view.window,
              window.attachedSheet == nil else { return }
        let date = now()
        let snapshot = ReportsCSV.snapshot(bound?.history ?? ReportsHistory(),
            range: ReportsModel.range(period, now: date, calendar: calendar), now: date)
        guard !snapshot.isEmpty else { return }
        let session = ExportSession(generation: attachmentGeneration, snapshot: snapshot, window: window)
        let sheet = ReportsExportSheet(dailyOnly: snapshot.points.isEmpty)
        session.sheet = sheet
        pendingExport = session
        view.showExportError(nil)
        view.setExportEnabled(false)
        sheet.onSave = { [weak self, weak session] in
            guard let self, let session else { return }
            self.chooseDestination(for: session)
        }
        sheet.onCancel = { [weak self, weak session] in
            guard let self, let session else { return }
            self.finishExport(session)
        }
        session.closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
            object: window, queue: .main) { [weak self, weak session] _ in
                guard let self, let session else { return }
                self.finishExport(session)
            }
        window.beginSheet(sheet)
    }

    /// Attachment is checked at every action, not just at page creation.
    private func isCurrent(_ session: ExportSession) -> Bool {
        pendingExport === session && attached && session.generation == attachmentGeneration
            && session.window != nil && view.window === session.window
    }

    private func chooseDestination(for session: ExportSession) {
        guard pendingExport === session, session.phase == .scope else { return }
        guard isCurrent(session), let window = session.window else { finishExport(session); return }
        session.phase = .chooser
        dismiss(session.sheet)
        session.sheet = nil
        exportEnvironment.choose(window, "Haris-reports.csv") { [weak self, weak session] url in
            guard let self, let session else { return }
            self.saveExport(session, to: url)
        }
        // Live NSSavePanel attaches synchronously. Keeping only its weak identity
        // lets detach dismiss this chooser without touching another window's sheet.
        if pendingExport === session, session.phase == .chooser { session.chooserSheet = window.attachedSheet }
    }

    private func saveExport(_ session: ExportSession, to url: URL?) {
        guard pendingExport === session, session.phase == .chooser else { return }
        guard isCurrent(session), let url else { finishExport(session); return }
        // Consume the completion before invoking the writer, including reentrant
        // or duplicate callbacks supplied by an environment.
        session.phase = .writing
        do {
            try exportEnvironment.write(ReportsCSV.data(session.snapshot), url)
            finishExport(session)
        } catch {
            let showError = isCurrent(session)
            finishExport(session)
            if showError { view.showExportError("Couldn't save the file. Try another folder.") }
        }
    }

    private func dismiss(_ sheet: NSWindow?) {
        guard let sheet else { return }
        sheet.sheetParent?.endSheet(sheet, returnCode: .cancel)
        sheet.orderOut(nil)
    }

    /// Invalidate first so dismissal callbacks cannot write or resurrect a sheet.
    private func finishExport(_ session: ExportSession) {
        guard pendingExport === session else { return }
        pendingExport = nil
        if let token = session.closeObserver {
            NotificationCenter.default.removeObserver(token); session.closeObserver = nil
        }
        dismiss(session.sheet); session.sheet = nil
        dismiss(session.chooserSheet); session.chooserSheet = nil
        if attached { render() }
    }

    private func render() {
        guard attached else { return }
        let model = Self.model(bound, period: period, unit: unit, now: now(), calendar: calendar)
        view.apply(model)
        view.setExportEnabled(model.exportAvailable && pendingExport == nil)
    }

    static let notAvailable = "Not available"
    static let notOnThisMac = "Not available on this Mac"

    static func model(_ recorder: ReportsRecorder?, period: ReportsPeriod, unit: TemperatureUnit,
                      now: Date, calendar: Calendar) -> ReportsPageModel {
        let history = recorder?.history ?? ReportsHistory()
        var model = ReportsPageModel()
        model.period = period
        model.temperatureUnit = unit
        model.calendar = calendar
        model.range = ReportsModel.range(period, now: now, calendar: calendar)
        let points = ReportsModel.points(history, in: model.range)

        if recorder?.readOnly == true {
            model.note = "This history was saved by a newer Haris version. It's shown here but not changed."
        } else if recorder?.loadFailed == true {
            model.note = "Couldn't read the saved history on this Mac. Clear Reports History in Settings to start again."
        } else if recorder?.saveFailed == true {
            model.note = "Couldn't save the history on this Mac. What's shown is kept until Haris quits."
        } else if history.points.isEmpty {
            model.note = "No history yet. Haris records a point every 5 minutes while it runs."
        } else if points.isEmpty {
            model.note = "Nothing was recorded in this period."
        }

        if !points.isEmpty {
            let summary = ReportsModel.summary(points)
            model.cards = [summary.onBattery.map(ReportsText.duration) ?? notAvailable,
                           summary.plugIns.map(ReportsText.times) ?? notAvailable,
                           summary.cpuAverage.map(ReportsText.percent) ?? notAvailable,
                           summary.hottest.map { ReportsText.temperature($0, unit: unit) } ?? notAvailable]
        }
        let nothing = points.isEmpty ? "No readings in this period" : nil
        model.charge = ReportsModel.segments(points) { $0.charge }
        model.chargingBands = ReportsModel.chargingBands(points)
        model.chargeNote = nothing ?? (model.charge.isEmpty ? notOnThisMac : nil)
        model.cpu = ReportsModel.segments(points) { $0.cpu }
        model.memory = ReportsModel.segments(points) { $0.memory }
        model.usageNote = nothing ?? (model.cpu.isEmpty && model.memory.isEmpty ? notOnThisMac : nil)
        model.temperature = ReportsModel.segments(points) { $0.temperature.flatMap(unit.value(fromCelsius:)) }
        model.temperatureNote = nothing ?? (model.temperature.isEmpty ? notOnThisMac : nil)

        // Health always covers the last 30 days, whatever the period.
        model.healthRange = ReportsModel.range(.month, now: now, calendar: calendar)
        let health = history.health
            .filter { $0.day.addingTimeInterval(86_400) > model.healthRange.start && $0.day <= model.healthRange.end }
            .sorted { $0.day < $1.day }
        model.exportAvailable = !points.isEmpty || !health.isEmpty
        model.exportToolTip = model.exportAvailable ? nil
            : (history.points.isEmpty && history.health.isEmpty ? "Nothing recorded yet" : "No readings in this period")
        var previousDay: Date?
        for day in health {
            guard let value = day.capacity.flatMap(BatteryCapacityEstimate.percent)?.value else {
                previousDay = nil
                continue
            }
            let consecutive = previousDay.flatMap { calendar.date(byAdding: .day, value: 1, to: $0) } == day.day
            if !consecutive { model.health.append([]) }
            model.health[model.health.count - 1].append(ReportsSample(at: day.day, value: value))
            previousDay = day.day
        }
        let capacity = model.health.flatMap { $0 }
        let cycles = health.compactMap(\.cycles)
        var parts: [String] = []
        if let first = capacity.first, let last = capacity.last {
            parts.append("Battery capacity " + ReportsText.change(first.value, last.value) {
                BatteryCapacityEstimate.displayText(for: $0) ?? notAvailable
            })
        }
        if let first = cycles.first, let last = cycles.last {
            parts.append("Cycles " + ReportsText.change(Double(first), Double(last)) { String(Int($0)) })
        }
        if !parts.isEmpty {
            model.healthText = parts.joined(separator: " · ")
        } else {
            let recent = ReportsModel.points(history, in: model.healthRange)
            model.healthText = !recent.isEmpty && recent.allSatisfy({ $0.charge == nil }) ? notOnThisMac : "No health readings yet"
        }
        return model
    }
}

enum ReportsText {
    /// "15 m" or "5 h 40 m".
    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = Int((seconds / 60).rounded())
        return minutes >= 60 ? "\(minutes / 60) h \(minutes % 60) m" : "\(minutes) m"
    }
    static func percent(_ value: Double) -> String { "\(Int(value.rounded()))%" }
    /// How many times something happened.
    static func times(_ count: Int) -> String { count == 1 ? "1 time" : "\(count) times" }
    static func temperature(_ celsius: Double, unit: TemperatureUnit) -> String {
        guard let value = unit.value(fromCelsius: celsius) else { return ReportsPageController.notAvailable }
        return "\(Int(value.rounded())) \(unit.symbol)"
    }
    /// "100% → 99%", or one value when it didn't change.
    static func change(_ first: Double, _ last: Double, _ text: (Double) -> String) -> String {
        text(first) == text(last) ? text(last) : "\(text(first)) → \(text(last))"
    }
}

/// Main-thread destination effects; tests inject deferred choices and isolated writers.
struct ReportsExportEnvironment {
    var choose: (NSWindow, String, @escaping (URL?) -> Void) -> Void
    var write: (Data, URL) throws -> Void

    /// Normal save-panel overwrite confirmation, followed by an atomic local write.
    static var live: ReportsExportEnvironment {
        ReportsExportEnvironment(choose: { window, name, done in
            let panel = NSSavePanel()
            panel.nameFieldStringValue = name
            panel.allowedContentTypes = [.commaSeparatedText]
            panel.canCreateDirectories = true
            panel.beginSheetModal(for: window) { response in
                done(response == .OK ? panel.url : nil)
            }
        }, write: { data, url in
            try data.write(to: url, options: .atomic)
        })
    }
}

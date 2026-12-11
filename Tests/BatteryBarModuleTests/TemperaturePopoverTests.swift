import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// 1.2.0 step 6 (Issue #362): the temperature menu-bar popover in the approved layout.
/// Readings and the thermal state are synthetic and injected; nothing here reads the
/// owner's sensors, fans or thermal state, or posts to the default notification center.
final class TemperaturePopoverTests: XCTestCase {
    typealias Row = TemperaturePopoverContent.Row
    typealias Fan = TemperaturePopoverContent.Fan
    typealias Pressure = TemperaturePopoverContent.Pressure

    // MARK: - Fixtures

    /// The thermal state a test sets; counts how often it is read.
    final class FakeThermal: ThermalStateSource {
        var current: ProcessInfo.ThermalState
        var reads = 0
        init(_ state: ProcessInfo.ThermalState = .nominal) { current = state }
        var state: ProcessInfo.ThermalState { reads += 1; return current }
    }

    /// A private notification center that knows which observers are still registered.
    final class CountingCenter: NotificationCenter, @unchecked Sendable {
        private(set) var live = Set<ObjectIdentifier>()
        override func addObserver(forName name: NSNotification.Name?, object obj: Any?, queue: OperationQueue?,
                                  using block: @escaping @Sendable (Notification) -> Void) -> NSObjectProtocol {
            let token = super.addObserver(forName: name, object: obj, queue: queue, using: block)
            live.insert(ObjectIdentifier(token as AnyObject))
            return token
        }
        override func addObserver(_ observer: Any, selector aSelector: Selector, name aName: NSNotification.Name?, object anObject: Any?) {
            live.insert(ObjectIdentifier(observer as AnyObject))
            super.addObserver(observer, selector: aSelector, name: aName, object: anObject)
        }
        override func removeObserver(_ observer: Any) {
            live.remove(ObjectIdentifier(observer as AnyObject))
            super.removeObserver(observer)
        }
        override func removeObserver(_ observer: Any, name aName: NSNotification.Name?, object anObject: Any?) {
            live.remove(ObjectIdentifier(observer as AnyObject))
            super.removeObserver(observer, name: aName, object: anObject)
        }
        /// Posts a thermal-state change, as macOS does, and lets any main-queue work run.
        func postThermalChange() {
            post(name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
        }
    }

    static func sensors(hid: HIDCapability = .available, hottest: Double? = 52.4, average: Double? = 44.6, ssd: Double? = 38.2,
                        battery: Double? = 31.4, fans: [(Double, Double?)] = [(1_200, 5_000)]) -> ModuleDetail {
        .sensors(SensorsDetail(hidCapability: hid, cpuMaximum: hottest.flatMap(FiniteNumber.init), cpuAverage: average.flatMap(FiniteNumber.init),
                               ssd: ssd.flatMap(FiniteNumber.init), battery: battery.flatMap(FiniteNumber.init),
                               fans: fans.map { FanRecord(rpm: FiniteNumber($0.0)!, maximum: $0.1.flatMap(FiniteNumber.init))! })!)
    }

    private func frame(_ state: DetailState<ModuleDetail>) -> MonitoringDelivery {
        let sample = DetailSample(kind: .sensors, state: state, capturedAt: 10, displayTime: Date(timeIntervalSince1970: 1_000), completeness: .complete)!
        return MonitoringDelivery(source: .sensors, acquisitionID: 1, generation: 1, samples: [], details: [sample])!
    }

    private func content(sensors: DetailState<ModuleDetail>? = .available(TemperaturePopoverTests.sensors()),
                         history: [HistoryObservation] = [], now: Double = 1_000, unit: TemperatureUnit = .celsius,
                         thermal: ProcessInfo.ThermalState = .nominal) -> TemperaturePopoverContent {
        TemperaturePopoverContent.make(sensors: sensors.map { [frame($0)] } ?? [], history: history, now: now, unit: unit, thermal: thermal)
    }

    private static func temperature(_ at: Double, _ segment: UInt64, _ celsius: Double, stale: Bool = false) -> HistoryObservation {
        let id = MetricCatalog.standard.resolve("sensors.temperature")!
        let state: SampleState = stale ? .stale(FiniteNumber(celsius)!) : .available(FiniteNumber(celsius)!)
        return HistoryObservation(at: at, segment: segment, content: .value(MetricSample(id: id, unit: .celsius, state: state, capturedAt: at,
                                                                                        displayTime: Date(timeIntervalSince1970: at))!))
    }

    // MARK: - Content: header

    func testTheStateWordFollowsMacOSThermalState() {
        let states: [ProcessInfo.ThermalState] = [.nominal, .fair, .serious, .critical]
        XCTAssertEqual(states.map { Pressure($0) }, [.nominal, .fair, .serious, .critical])
        XCTAssertEqual(states.map { Pressure($0).word }, ["Nominal", "Fair", "Serious", "Critical"])
        XCTAssertEqual(states.map { Pressure($0).isThrottling }, [false, false, true, true], "Throttling only at Serious or Critical")
        let made = states.map { content(thermal: $0) }
        XCTAssertEqual(made.map(\.caption), Array(repeating: "CPU (hottest)", count: 4))
        XCTAssertEqual(made.map(\.state), ["Nominal", "Fair", "Throttling (Serious)", "Throttling (Critical)"])
        XCTAssertEqual(made.map(\.pressure), [.nominal, .fair, .serious, .critical])
    }

    func testTheHottestTemperatureIsShownInTheOwnersUnit() {
        XCTAssertEqual(content().temperature, "52 °C", "The hottest CPU sensor, not the average")
        XCTAssertEqual(content().temperature, Fmt.temperature(52.4, unit: .celsius))
        XCTAssertEqual(content(unit: .fahrenheit).temperature, "126 °F")
        let noHottest = content(sensors: .available(Self.sensors(hottest: nil)), thermal: .fair)
        XCTAssertEqual(noHottest.temperature, "–", "No hottest reading: nothing is guessed")
        XCTAssertEqual(noHottest.state, "Fair")
    }

    func testTheHeaderSaysWhenTheReadingIsAwaitedNotAvailableOrOld() {
        for waiting in [content(sensors: nil), content(sensors: .measuring)] {
            XCTAssertEqual(waiting.state, "Measuring…", "No sensors reading yet: still measuring")
            XCTAssertNil(waiting.pressure)
            XCTAssertEqual(waiting.temperature, "–")
        }
        let failed = content(sensors: .unavailable(.unsupported))
        XCTAssertEqual(failed.state, "Not available", "A failed reading says so")
        XCTAssertNil(failed.pressure)
        XCTAssertEqual(failed.temperature, "–")
        let old = content(sensors: .stale(Self.sensors()))
        XCTAssertEqual(old.state, "Nominal · out of date", "An old reading is never shown as current")
        XCTAssertEqual(old.temperature, "52 °C")
        XCTAssertEqual(content(sensors: .stale(Self.sensors()), thermal: .serious).state, "Throttling (Serious) · out of date")
    }

    func testSensorsThatCannotBeReadSaySo() {
        let c = content(sensors: .available(Self.sensors(hid: .unavailable, hottest: nil, average: nil, ssd: nil, battery: nil)), thermal: .fair)
        XCTAssertEqual(c.state, "Sensors not available")
        XCTAssertNil(c.pressure)
        XCTAssertEqual(c.temperature, "–")
        XCTAssertEqual(c.rows, [])
        XCTAssertEqual(c.fans.map(\.name), ["Fan 1"], "The fans are read apart from the temperature sensors")
        XCTAssertEqual(c.pressureRow, "Fair", "macOS's thermal state is still known")
    }

    func testOldFansUnderUnreadableSensorsSayTheyAreOutOfDate() {
        let unreadable = Self.sensors(hid: .unavailable, hottest: nil, average: nil, ssd: nil, battery: nil)
        let c = content(sensors: .stale(unreadable))
        XCTAssertEqual(c.state, "Sensors not available · out of date",
                       "Old fan speeds stay shown, so the header must say they are out of date")
        XCTAssertEqual(c.fans.map(\.name), ["Fan 1"], "The fans are read apart from the temperature sensors")
        XCTAssertEqual(c.fans.map(\.value), ["1,200 / 5,000 rpm"])
        XCTAssertNil(c.pressure)
        XCTAssertEqual(c.temperature, "–")
        XCTAssertEqual(c.rows, [])
        XCTAssertEqual(content(sensors: .available(unreadable)).state, "Sensors not available",
                       "A fresh reading carries no out-of-date mark")
    }

    // MARK: - Content: chart

    func testTheChartKeepsTheLastFiveMinutesUnclampedAndBreaksAtGaps() {
        let history = [Self.temperature(600, 0, 130), Self.temperature(760, 0, 15), Self.temperature(880, 0, 48),
                       HistoryObservation(at: 900, segment: 1, content: .gap(.missing)),
                       Self.temperature(940, 1, 104.5), Self.temperature(1_000, 1, 70, stale: true)]
        let c = content(history: history, now: 1_000)
        XCTAssertEqual(c.chart.map(\.minutesAgo), [4, 2, 1, 0], "Older than 5 minutes is left out")
        XCTAssertEqual(c.chart.map(\.percent), [15, 48, 104.5, 70], "Degrees Celsius, never clamped to a percent")
        guard c.chart.count == 4 else { return XCTFail("Four points expected") }
        XCTAssertEqual(c.chart[0].segment, c.chart[1].segment)
        XCTAssertEqual(c.chart[2].segment, c.chart[3].segment)
        XCTAssertNotEqual(c.chart[1].segment, c.chart[2].segment, "A gap breaks the line")
        XCTAssertEqual(c.axis, 20...120, "The peak inside the window sets the top; the older 130 °C does not")
        XCTAssertEqual(c.axisLabels, ["20°", "70°", "120°"])
        XCTAssertEqual(content(history: history, now: 1_000, unit: .fahrenheit).chart.map(\.percent), [15, 48, 104.5, 70],
                       "The points stay in Celsius; only the labels follow the unit")
    }

    func testTheAxisStartsAt20AndItsTopRisesWithThePeak() {
        let peaks: [Double?] = [nil, 45, 50, 61, 70, 80]
        XCTAssertEqual(peaks.map { TemperaturePopoverContent.axisTop(peak: $0) }, [60, 60, 60, 80, 80, 90],
                       "max(60, ceil(peak / 10) × 10 + 10)")
        let empty = content()
        XCTAssertEqual(empty.chart, [])
        XCTAssertEqual(empty.axis, 20...60, "No history: 20–60 °C")
        XCTAssertEqual(empty.axisLabels, ["20°", "40°", "60°"])
        XCTAssertEqual(content(unit: .fahrenheit).axisLabels, ["68°", "104°", "140°"])
        let hot = [Self.temperature(990, 0, 61)]
        XCTAssertEqual(content(history: hot).axis, 20...80)
        XCTAssertEqual(content(history: hot).axisLabels, ["20°", "50°", "80°"])
        XCTAssertEqual(content(history: hot, unit: .fahrenheit).axisLabels, ["68°", "122°", "176°"])
        XCTAssertEqual([25, 38].map { TemperaturePopoverContent.axisTop(peak: $0) }, [60, 60],
                       "A cool Mac still gets the 20–60 axis")
        let cool = content(history: [Self.temperature(990, 0, 30)])
        XCTAssertEqual(cool.axis, 20...60, "A 30 °C peak keeps the 60 °C floor")
        XCTAssertEqual(cool.axisLabels, ["20°", "40°", "60°"])
    }

    // MARK: - Content: grid

    func testTheGridShowsEachReadingAndLeavesOutMissingOnes() {
        XCTAssertEqual(content().rows, [Row(name: "CPU (average)", value: "45 °C"), Row(name: "SSD", value: "38 °C"),
                                        Row(name: "Battery", value: "31 °C")])
        XCTAssertEqual(content(unit: .fahrenheit).rows.map(\.value), ["112 °F", "101 °F", "89 °F"])
        XCTAssertEqual(content(sensors: .available(Self.sensors(ssd: nil))).rows.map(\.name), ["CPU (average)", "Battery"],
                       "A missing reading is left out, never guessed")
        XCTAssertEqual(content(sensors: .available(Self.sensors(average: nil, ssd: nil, battery: nil))).rows, [])
        XCTAssertEqual(content(sensors: nil).rows, [])
        XCTAssertEqual(content(sensors: nil).fans, [])
    }

    func testFansShowTheirSpeedAgainstTheirMaximum() {
        let c = content(sensors: .available(Self.sensors(fans: [(1_200, 5_000), (0, 5_000), (2_345.6, nil), (0, nil)])))
        XCTAssertEqual(c.fans.map(\.name), ["Fan 1", "Fan 2", "Fan 3", "Fan 4"])
        XCTAssertEqual(c.fans.map(\.value), ["1,200 / 5,000 rpm", "Off", "2,346 rpm", "Off"])
        guard c.fans.count == 4 else { return XCTFail("Four fans expected") }
        XCTAssertEqual(c.fans[0].fraction ?? -1, 0.24, accuracy: 1e-9, "A bar of rpm / maximum")
        XCTAssertEqual(c.fans[1].fraction, 0, "Off: an empty bar")
        XCTAssertNil(c.fans[2].fraction, "Without a maximum, no bar")
        XCTAssertNil(c.fans[3].fraction)
        XCTAssertEqual(content(sensors: .available(Self.sensors(fans: []))).fans, [], "A Mac without fans shows none")
    }

    func testThePressureRowIsAlwaysThere() {
        let states: [ProcessInfo.ThermalState] = [.nominal, .fair, .serious, .critical]
        XCTAssertEqual(states.map { content(thermal: $0).pressureRow }, ["Nominal", "Fair", "Serious", "Critical"])
        XCTAssertEqual(content(sensors: nil, thermal: .critical).pressureRow, "Critical", "Before the first sensors reading too")
        XCTAssertEqual(content(sensors: .unavailable(.unsupported), thermal: .fair).pressureRow, "Fair", "And after a failed one")
    }

    // MARK: - View

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
    private func find(_ root: NSView, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> NSView? {
        let found = descendants(root).first { $0.accessibilityIdentifier() == id }
        if found == nil { XCTFail("No view \(id)", file: file, line: line) }
        return found
    }
    private func text(_ root: NSView, _ id: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        (find(root, id, file: file, line: line) as? NSTextField)?.stringValue ?? ""
    }
    private func visible(_ view: NSView?) -> Bool {
        var current = view
        while let v = current { if v.isHidden { return false }; current = v.superview }
        return view != nil
    }

    private func full() -> TemperaturePopoverContent {
        var c = TemperaturePopoverContent()
        c.state = "Fair"; c.pressure = .fair; c.temperature = "52 °C"
        c.chart = [.init(minutesAgo: 2, percent: 48, segment: 0), .init(minutesAgo: 0, percent: 61, segment: 0)]
        c.axis = 20...80; c.axisLabels = ["20°", "50°", "80°"]
        c.rows = [Row(name: "CPU (average)", value: "45 °C"), Row(name: "SSD", value: "38 °C")]
        c.fans = [Fan(name: "Fan 1", value: "1,200 / 5,000 rpm", fraction: 0.24), Fan(name: "Fan 2", value: "2,346 rpm", fraction: nil)]
        c.pressureRow = "Fair"
        return c
    }

    func testTheViewShowsEachPartInTheApprovedOrder() {
        let view = TemperaturePopoverView(version: "1.2.0")
        let c = full()
        view.render(c)
        XCTAssertNotNil((find(view, "temperature.popover.icon") as? NSImageView)?.image)
        XCTAssertEqual(text(view, "temperature.popover.caption"), "CPU (hottest)")
        XCTAssertEqual(text(view, "temperature.popover.state"), "Fair")
        XCTAssertEqual(text(view, "temperature.popover.temperature"), "52 °C")
        let chart = find(view, "temperature.popover.chart") as? PopoverChartView
        XCTAssertEqual(chart?.points, c.chart)
        XCTAssertEqual(chart?.scale, 20...80, "The axis from 20 °C to the content's top")
        XCTAssertEqual(chart?.tickLabels, ["20°", "50°", "80°"])
        XCTAssertEqual(chart?.minutes, TemperaturePopoverContent.chartMinutes)
        XCTAssertEqual((0..<2).map { text(view, "temperature.popover.rows.\($0).name") }, ["CPU (average)", "SSD"])
        XCTAssertEqual((0..<2).map { text(view, "temperature.popover.rows.\($0).value") }, ["45 °C", "38 °C"])
        XCTAssertFalse(visible(find(view, "temperature.popover.rows.2.name")), "Only the readings there are")
        XCTAssertEqual((0..<2).map { text(view, "temperature.popover.fans.\($0).name") }, ["Fan 1", "Fan 2"])
        XCTAssertEqual((0..<2).map { text(view, "temperature.popover.fans.\($0).value") }, ["1,200 / 5,000 rpm", "2,346 rpm"])
        let bar = find(view, "temperature.popover.fans.0.bar") as? PopoverParts.BarView
        XCTAssertEqual(bar?.fraction ?? -1, 0.24, accuracy: 1e-9)
        XCTAssertTrue(visible(bar))
        XCTAssertFalse(visible(find(view, "temperature.popover.fans.1.bar")), "Without a maximum, no bar")
        XCTAssertFalse(visible(find(view, "temperature.popover.fans.2.name")), "Only the fans there are")
        XCTAssertEqual(text(view, "temperature.popover.pressure.name"), "Thermal pressure")
        XCTAssertEqual(text(view, "temperature.popover.pressure.value"), "Fair")
        XCTAssertEqual(text(view, "temperature.popover.version"), "Haris 1.2.0")
        let titles = ["open", "settings", "updates", "quit"].map { (find(view, "temperature.popover.action.\($0)") as? NSButton)?.title }
        XCTAssertEqual(titles, ["Open Overview", "Settings…", "Check for Updates…", "Quit Haris"])
        // Top to bottom: caption over state, chart, grid rows, fans, pressure, actions, version.
        view.layoutSubtreeIfNeeded()
        let frame = { (id: String) in self.find(view, id).map { $0.convert($0.bounds, to: view) } }
        let order = ["temperature.popover.caption", "temperature.popover.state", "temperature.popover.chart", "temperature.popover.rows.0.name",
                     "temperature.popover.rows.1.name", "temperature.popover.fans.0.name", "temperature.popover.fans.1.name",
                     "temperature.popover.pressure.name", "temperature.popover.action.open", "temperature.popover.version"]
        let tops = order.compactMap { frame($0)?.minY }
        XCTAssertEqual(tops.count, order.count)
        XCTAssertEqual(tops, tops.sorted(), "Parts appear in the approved order")
        if let state = frame("temperature.popover.state"), let digits = frame("temperature.popover.temperature") {
            XCTAssertGreaterThan(digits.minX, state.maxX, "The temperature sits on the right of the header")
        }
    }

    func testColoursFollowTheThermalState() {
        let view = TemperaturePopoverView(version: "1.2.0")
        let state = find(view, "temperature.popover.state") as? NSTextField
        let digits = find(view, "temperature.popover.temperature") as? NSTextField
        let chart = find(view, "temperature.popover.chart") as? PopoverChartView
        let cases: [(Pressure?, NSColor)] = [(.nominal, .systemGreen), (.fair, .systemYellow), (.serious, .systemOrange),
                                             (.critical, .systemRed), (nil, .secondaryLabelColor)]
        for (pressure, color) in cases {
            XCTAssertEqual(TemperaturePopoverView.color(pressure), color, "\(String(describing: pressure))")
            var c = full(); c.pressure = pressure
            view.render(c)
            XCTAssertEqual(state?.textColor, color, "\(String(describing: pressure)): state colour")
            XCTAssertEqual(digits?.textColor, color, "\(String(describing: pressure)): temperature colour")
            XCTAssertEqual(chart?.color, color, "\(String(describing: pressure)): chart colour")
        }
    }

    func testEmptyPartsAreHiddenOrSayWhy() {
        let view = TemperaturePopoverView(version: "1.2.0")
        var waiting = TemperaturePopoverContent(); waiting.state = "Measuring…"; waiting.pressureRow = "Nominal"
        view.render(waiting)
        XCTAssertEqual(text(view, "temperature.popover.state"), "Measuring…")
        XCTAssertEqual(text(view, "temperature.popover.temperature"), "–")
        XCTAssertFalse(visible(find(view, "temperature.popover.rows.0.name")), "No reading: no rows")
        XCTAssertFalse(visible(find(view, "temperature.popover.fans.0.name")), "No reading: no fans")
        XCTAssertTrue(visible(find(view, "temperature.popover.pressure.name")), "The thermal pressure row stays")
        XCTAssertEqual(text(view, "temperature.popover.pressure.value"), "Nominal")
        XCTAssertTrue(visible(find(view, "temperature.popover.action.quit")), "The actions stay without a reading")
        var off = full(); off.fans = [Fan(name: "Fan 1", value: "Off", fraction: 0)]
        view.render(off)
        XCTAssertEqual(text(view, "temperature.popover.fans.0.value"), "Off")
        XCTAssertTrue(visible(find(view, "temperature.popover.fans.0.bar")), "A stopped fan keeps its empty bar")
        XCTAssertEqual((find(view, "temperature.popover.fans.0.bar") as? PopoverParts.BarView)?.fraction, 0)
        XCTAssertFalse(visible(find(view, "temperature.popover.fans.1.name")))
    }

    func testFanBarsShareOneLeftEdgeWhateverTheirValuesWidth() {
        let view = TemperaturePopoverView(version: "1.2.0")
        var c = full()
        c.fans = [Fan(name: "Fan 1", value: "3,210 / 5,900 rpm", fraction: 0.54), Fan(name: "Fan 2", value: "Off", fraction: 0)]
        view.render(c)
        view.layoutSubtreeIfNeeded()
        let frame = { (id: String) in self.find(view, id).map { $0.convert($0.bounds, to: view) } }
        guard let bar0 = frame("temperature.popover.fans.0.bar"), let bar1 = frame("temperature.popover.fans.1.bar"),
              let value0 = frame("temperature.popover.fans.0.value"), let value1 = frame("temperature.popover.fans.1.value") else {
            return XCTFail("Both fans' bars and values expected")
        }
        XCTAssertEqual(bar0.minX, bar1.minX, accuracy: 0.5, "Every fan bar starts at the same left edge")
        XCTAssertLessThan(bar0.maxX, value0.minX, "Fan 1's bar sits left of its value")
        XCTAssertLessThan(bar1.maxX, value1.minX, "Fan 2's bar sits left of its value")
    }

    func testRowsDoTheirActionAndCloseThePopover() {
        let view = TemperaturePopoverView(version: "1.2.0")
        let updates = UpdatesTests.FakeUpdates()
        var done: [String] = []
        view.actions = PopoverActions(openPage: { done.append("page \($0)") }, openSettings: { done.append("settings") },
                                      quit: { done.append("quit") }, updates: { updates })
        view.dismiss = { done.append("dismiss") }
        view.refreshUpdateRow()
        for id in ["open", "settings", "updates", "quit"] { (find(view, "temperature.popover.action.\(id)") as? NSButton)?.performClick(nil) }
        XCTAssertEqual(done, ["dismiss", "page overview", "dismiss", "settings", "dismiss", "dismiss", "quit"])
        XCTAssertEqual(updates.checks, 1)
        (find(view, "temperature.popover.summary") as? PopoverParts.ClickArea)?.click()
        XCTAssertEqual(done.suffix(2), ["dismiss", "page overview"], "The header, chart and grid open the Overview")
    }

    func testTheUpdateRowFollowsTheUpdater() {
        let view = TemperaturePopoverView(version: "1.2.0")
        let updates = UpdatesTests.FakeUpdates()
        view.actions.updates = { updates }
        let row = find(view, "temperature.popover.action.updates") as? NSButton
        updates.updateFound = true
        view.refreshUpdateRow()
        XCTAssertEqual(row?.title, "Update Available…")
        updates.canCheck = false
        view.refreshUpdateRow()
        XCTAssertEqual(row?.isEnabled, false, "Waits while a check is under way")
    }

    // MARK: - Controller

    /// A settings owner with only the temperature unit set; it never touches real preferences.
    private final class UnitCommands: TopbarCommands {
        var snapshot: TopbarSnapshot
        init(temperature: TemperatureUnit) {
            var schema = PreferencesSchema(); schema.temperature = temperature.rawValue
            snapshot = TopbarSnapshot(schema: schema, revision: 0, rates: [:])
        }
        func observe(_ receive: @escaping (UInt64, TopbarSnapshot) -> Void) -> UInt64? { 1 }
        func removeObserver(_ token: UInt64) {}
        func setVisible(_ category: String, visible: Bool, expectedRevision: UInt64) throws {}
        func setInterval(_ source: SourceID, requested: Double, expectedRevision: UInt64) throws {}
        func setTemperatureUnit(_ unit: TemperatureUnit, expectedRevision: UInt64) throws {}
        func setNetworkUnit(_ unit: NetworkUnit, expectedRevision: UInt64) throws {}
    }

    private final class Fixture {
        var now: Double = 30
        var commands: (any TopbarCommands)?
        let thermal = FakeThermal()
        let center = CountingCenter()
        /// The runtime pulses only while something is subscribed, so these count its subscribers' lifetime.
        var pulsesStarted = 0, pulsesStopped = 0
        let sources = SourceID.allCases.map { id -> FakeSource in let s = FakeSource(id); s.cancelRecording = .ignored; return s }
        lazy var runtime = MenuMonitoringRuntime(service: MonitoringService(sources: sources, clock: { self.now }),
                                                 startPulse: { [unowned self] _ in self.pulsesStarted += 1; return { self.pulsesStopped += 1 } },
                                                 clock: { self.now })
        var popover: TemperaturePopoverController!
        init() {
            for source in sources { source.now = { [weak self] in self?.now ?? 0 } }
            popover = TemperaturePopoverController(runtime: runtime, commands: { [unowned self] in self.commands }, thermal: thermal,
                                                   notifications: center, version: "1.2.0")
        }
        func shutdown() { popover.detach(); runtime.shutdown() }
        func source(_ id: SourceID) -> FakeSource { sources.first { $0.source == id }! }
        func pending(_ id: SourceID) -> Int { source(id).requests.indices.filter { !source(id).finished.contains($0) }.count }
        /// Finishes every pending read of `id`; each requested number is 50.
        func complete(_ id: SourceID, _ detail: ModuleDetail?) {
            let fake = source(id)
            for index in fake.requests.indices where !fake.finished.contains(index) {
                fake.finished.insert(index)
                let request = fake.requests[index], wall = Date(timeIntervalSince1970: 1_000)
                let samples = request.metrics.map {
                    MetricSample(id: $0, unit: FakeSource.unit($0), state: .available(FiniteNumber(50)!), capturedAt: now, displayTime: wall)!
                }
                let details = request.details.map { kind in
                    DetailSample(kind: kind, state: detail.map { .available($0) } ?? .unavailable(.unsupported),
                                 capturedAt: now, displayTime: wall, completeness: .complete)!
                }
                _ = fake.terminals[index](MonitoringResult(samples: samples, details: details)!)
            }
            runtime.pulse()
        }
        func view(_ id: String) -> NSView? {
            func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
            return all(popover.view).first { $0.accessibilityIdentifier() == id }
        }
        func text(_ id: String) -> String? { (view(id) as? NSTextField)?.stringValue }
    }

    func testOpenReadsTheSensorsAndShowsThem() {
        let f = Fixture(); defer { f.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        XCTAssertGreaterThan(f.pending(.sensors), 0, "The sensors are read while it is open")
        f.complete(.sensors, Self.sensors())
        XCTAssertEqual(f.text("temperature.popover.temperature"), "52 °C")
        XCTAssertEqual(f.text("temperature.popover.state"), "Nominal", "The injected thermal state, never the Mac's own")
        XCTAssertEqual(f.text("temperature.popover.rows.0.value"), "45 °C")
        XCTAssertEqual(f.text("temperature.popover.fans.0.value"), "1,200 / 5,000 rpm")
        XCTAssertEqual(f.text("temperature.popover.pressure.value"), "Nominal")
    }

    func testOpeningDuringTheItemsReadJoinsItWithoutAnotherOne() {
        let f = Fixture(); defer { f.shutdown() }
        let menu = ModuleController(module: SensorsModule(driver: f.runtime), runtime: f.runtime, ui: ModuleUIRecorder().hooks)
        defer { menu.shutdown() }
        menu.start()
        f.runtime.pulse()
        XCTAssertEqual(f.source(.sensors).requests.count, 1, "Precondition: the item's sensors read is in flight")
        f.popover.attach()
        f.complete(.sensors, Self.sensors())
        XCTAssertEqual(f.text("temperature.popover.temperature"), "52 °C", "The popover joins the read already in flight")
        XCTAssertEqual(f.source(.sensors).requests.count, 1, "No second sensors read")
    }

    func testTheHeaderSaysMeasuringUntilTheFirstReadingAndNotAvailableWhenItFails() {
        let f = Fixture(); defer { f.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        XCTAssertGreaterThan(f.pending(.sensors), 0)
        XCTAssertEqual(f.text("temperature.popover.state"), "Measuring…", "Before any reading completes, the header says it is measuring")
        XCTAssertEqual(f.text("temperature.popover.temperature"), "–")
        f.complete(.sensors, nil)
        XCTAssertEqual(f.text("temperature.popover.state"), "Not available", "A failed reading says so")
        XCTAssertEqual(f.text("temperature.popover.temperature"), "–")
    }

    func testWithdrawnReadingsClearThePopoverUntilAFreshOne() {
        let f = Fixture(); defer { f.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        f.complete(.sensors, Self.sensors())
        XCTAssertEqual(f.text("temperature.popover.temperature"), "52 °C")
        XCTAssertTrue(visible(f.view("temperature.popover.rows.0.name")), "Precondition: the rows are shown")
        XCTAssertTrue(visible(f.view("temperature.popover.fans.0.name")), "Precondition: the fans are shown")
        f.runtime.wake(epoch: 1)
        XCTAssertEqual(f.text("temperature.popover.state"), "Measuring…", "The readings were withdrawn, as after sleep")
        XCTAssertEqual(f.text("temperature.popover.temperature"), "–", "The old temperature is not shown")
        XCTAssertFalse(visible(f.view("temperature.popover.rows.0.name")), "The old rows are not shown")
        XCTAssertFalse(visible(f.view("temperature.popover.fans.0.name")), "The old fans are not shown")
        XCTAssertEqual(f.text("temperature.popover.pressure.value"), "Nominal", "macOS's thermal state is still known")
        f.runtime.pulse()
        XCTAssertGreaterThan(f.pending(.sensors), 0, "The sensors are read again")
        f.complete(.sensors, Self.sensors())
        XCTAssertEqual(f.text("temperature.popover.temperature"), "52 °C", "A fresh reading shows again")
        XCTAssertTrue(visible(f.view("temperature.popover.fans.0.name")))
    }

    func testTheChartComesFromTheLiveHistory() {
        let f = Fixture(); defer { f.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        f.complete(.sensors, Self.sensors())
        let chart = f.view("temperature.popover.chart") as? PopoverChartView
        XCTAssertEqual(chart?.points.map(\.percent), [50], "The sensors.temperature reading the runtime keeps, in °C")
        XCTAssertEqual(chart?.points.map(\.minutesAgo), [0], "Measured on the history's own clock")
        XCTAssertEqual(chart?.scale, 20...60)
        XCTAssertEqual(chart?.tickLabels, ["20°", "40°", "60°"])
    }

    func testTheTemperatureUnitComesFromTheSettings() {
        let f = Fixture(); defer { f.shutdown() }
        f.commands = UnitCommands(temperature: .fahrenheit)
        f.popover.attach()
        f.runtime.pulse()
        f.complete(.sensors, Self.sensors())
        XCTAssertEqual(f.text("temperature.popover.temperature"), "126 °F")
        XCTAssertEqual(f.text("temperature.popover.rows.0.value"), "112 °F")
        XCTAssertEqual((f.view("temperature.popover.chart") as? PopoverChartView)?.tickLabels, ["68°", "104°", "140°"])
    }

    func testAThermalStateChangeWhileOpenShowsAtOnce() {
        let f = Fixture(); defer { f.shutdown() }
        XCTAssertEqual(LiveThermalState.changeNotification, ProcessInfo.thermalStateDidChangeNotification)
        f.popover.attach()
        f.runtime.pulse()
        f.complete(.sensors, Self.sensors())
        XCTAssertEqual(f.text("temperature.popover.state"), "Nominal")
        f.thermal.current = .serious
        f.center.postThermalChange()
        XCTAssertEqual(f.text("temperature.popover.state"), "Throttling (Serious)", "A posted change re-renders with the new state")
        XCTAssertEqual(f.text("temperature.popover.pressure.value"), "Serious")
        XCTAssertEqual((f.view("temperature.popover.temperature") as? NSTextField)?.textColor, .systemOrange)
        f.popover.detach()
        let reads = f.thermal.reads
        f.thermal.current = .critical
        f.center.postThermalChange()
        XCTAssertEqual(f.thermal.reads, reads, "Closed: a change is no longer followed")
        XCTAssertEqual(f.text("temperature.popover.state"), "Throttling (Serious)")
        f.popover.attach()
        XCTAssertEqual(f.text("temperature.popover.pressure.value"), "Critical", "Reopening shows the current state")
    }

    func testReadingsAndTheThermalObserverStopWhenItCloses() {
        let f = Fixture(); defer { f.shutdown() }
        f.popover.attach()
        f.popover.attach()
        XCTAssertEqual(f.center.live.count, 1, "Reopening never adds a second thermal-state observer")
        f.popover.detach()
        let started = f.pulsesStarted, stopped = f.pulsesStopped
        for open in 1...3 {
            f.popover.attach()
            XCTAssertEqual(f.center.live.count, 1, "Open: the popover follows the thermal state")
            XCTAssertEqual(f.pulsesStarted, started + open, "The popover is the only subscriber, so opening starts the runtime's pulse")
            f.runtime.pulse()
            XCTAssertGreaterThan(f.pending(.sensors), 0, "The sensors are read while it is open")
            f.complete(.sensors, Self.sensors())
            f.popover.detach()
            XCTAssertEqual(f.center.live.count, 0, "Closing removes the thermal-state observer")
            XCTAssertEqual(f.pulsesStopped, stopped + open, "Closing leaves no subscription behind, so the pulse stops")
            let before = f.source(.sensors).requests.count
            f.now += 600
            f.runtime.pulse()
            XCTAssertEqual(before, f.source(.sensors).requests.count, "Closed: no more sensors reads for the popover")
        }
    }

    func testALeftClickOnTheSensorsItemOpensThePopoverAndARightClickTheMenu() {
        let f = Fixture(); defer { f.shutdown() }
        var shown: [NSView] = [], menus: [NSMenu] = []
        var ui = ModuleControllerUI(configure: { _, _, _ in }, setVisible: { _ in }, apply: { _, _ in })
        ui.popover = StatusPopoverHost(show: { shown.append($0) }, close: {}, showMenu: { menus.append($0) })
        let item = ModuleController(module: SensorsModule(driver: f.runtime), runtime: f.runtime, ui: ui, popover: f.popover)
        defer { item.shutdown() }
        item.statusClicked(rightClick: false)
        XCTAssertTrue(shown.last === f.popover.view)
        f.runtime.pulse()
        XCTAssertGreaterThan(f.pending(.sensors), 0, "Opening starts the popover's sensors reading")
        f.complete(.sensors, Self.sensors())
        XCTAssertEqual(f.text("temperature.popover.temperature"), "52 °C", "The drawn popover, not the text menu")
        item.statusClicked(rightClick: true)
        XCTAssertEqual(menus.count, 1, "A right-click still opens the menu")
        XCTAssertFalse(item.isPopoverShown)
    }
}

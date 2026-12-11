import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// 1.2.0 step 7 (Issue #365): the GPU menu-bar popover in the approved layout.
/// Readings, GPU clients and app lookups are synthetic and injected; nothing here walks the
/// owner's IORegistry, looks up the owner's running apps, or touches files or preferences.
final class GPUPopoverTests: XCTestCase {
    typealias Bar = GPUPopoverContent.Bar
    typealias App = GPUPopoverContent.App

    // MARK: - Fixtures

    /// 1.5 GiB: "1.5 GB" counted in binary units, "1.61 GB" in decimal ones.
    static let memoryBytes: UInt64 = 1_610_612_736

    static func gpu(model: String? = "Apple M5 Pro", cores: UInt32? = 20, device: Double? = 42, renderer: Double? = 40,
                    tiler: Double? = 12, memory: UInt64? = GPUPopoverTests.memoryBytes) -> ModuleDetail {
        .gpu(GPUDetail(model: model, cores: cores, devicePercent: device.flatMap(FiniteNumber.init),
                       rendererPercent: renderer.flatMap(FiniteNumber.init), tilerPercent: tiler.flatMap(FiniteNumber.init),
                       memoryBytes: memory)!)
    }

    private func frame(_ state: DetailState<ModuleDetail>) -> MonitoringDelivery {
        let sample = DetailSample(kind: .gpu, state: state, capturedAt: 10, displayTime: Date(timeIntervalSince1970: 1_000), completeness: .complete)!
        return MonitoringDelivery(source: .gpuFast, acquisitionID: 1, generation: 1, samples: [], details: [sample])!
    }

    private func content(gpu: DetailState<ModuleDetail>? = .available(GPUPopoverTests.gpu()), history: [HistoryObservation] = [],
                         now: Double = 1_000, unit: ByteUnit = .binary, apps: GPUAppsSample? = nil) -> GPUPopoverContent {
        GPUPopoverContent.make(gpu: gpu.map { [frame($0)] } ?? [], history: history, now: now, unit: unit, apps: apps)
    }

    private static func usage(_ at: Double, _ segment: UInt64, _ percent: Double, stale: Bool = false) -> HistoryObservation {
        let id = MetricCatalog.standard.resolve("gpu.usage")!
        let state: SampleState = stale ? .stale(FiniteNumber(percent)!) : .available(FiniteNumber(percent)!)
        return HistoryObservation(at: at, segment: segment, content: .value(MetricSample(id: id, unit: .percent, state: state, capturedAt: at,
                                                                                        displayTime: Date(timeIntervalSince1970: at))!))
    }

    static func counter(_ pid: Int32, _ name: String, _ nanos: UInt64) -> GPUAppCounter {
        GPUAppCounter(pid: pid, name: name, gpuTimeNanos: nanos)
    }
    static func rate(_ pid: Int32, _ name: String, _ percent: Double) -> GPUAppRate {
        GPUAppRate(pid: pid, name: name, percent: percent)
    }

    /// Compares shares by pid and name exactly and by percent within rounding.
    private func assertShares(_ rates: [GPUAppRate]?, _ expected: [(Int32, String, Double)], _ message: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        guard let rates else { return XCTFail("No shares: \(message)", file: file, line: line) }
        XCTAssertEqual(rates.map(\.pid), expected.map(\.0), message, file: file, line: line)
        XCTAssertEqual(rates.map(\.name), expected.map(\.1), message, file: file, line: line)
        guard rates.count == expected.count else { return }
        for (rate, want) in zip(rates, expected) {
            XCTAssertEqual(rate.percent, want.2, accuracy: 1e-9, "\(rate.name): \(message)", file: file, line: line)
        }
    }

    // MARK: - Content: header

    func testTheHeaderShowsTheDevicePercentItsLevelAndTheChip() {
        let c = content()
        XCTAssertEqual(c.caption, "GPU")
        XCTAssertEqual(c.chip, "Apple M5 Pro · 20-core")
        XCTAssertEqual(c.percent, "42%", "The device utilization, not the renderer or tiler")
        XCTAssertEqual(c.level, .light)
        XCTAssertEqual(c.word, "Light")
    }

    func testTheLevelFollowsTheCPUPopoversThresholds() {
        let made = [10, 59.9, 60, 70, 84.9, 85, 90].map { content(gpu: .available(Self.gpu(device: $0))) }
        XCTAssertEqual(made.map(\.level), [.light, .light, .busy, .busy, .busy, .heavy, .heavy], "Light < 60, Busy < 85, Heavy above")
        XCTAssertEqual(made.map(\.word), ["Light", "Light", "Busy", "Busy", "Busy", "Heavy", "Heavy"])
        XCTAssertEqual([made[0], made[3], made[6]].map(\.percent), ["10%", "70%", "90%"])
    }

    func testTheChipNamesTheSanitizedModelAndItsCoresWhenKnown() {
        XCTAssertEqual(content(gpu: .available(Self.gpu(model: "Apple\u{202E} M5 Pro"))).chip, "Apple M5 Pro · 20-core",
                       "A model name that could alter the line is cleaned")
        XCTAssertEqual(content(gpu: .available(Self.gpu(cores: nil))).chip, "Apple M5 Pro", "No core count: the model alone")
        XCTAssertEqual(content(gpu: .available(Self.gpu(model: nil, cores: 10))).chip, "10-core")
        XCTAssertEqual(content(gpu: .available(Self.gpu(model: nil, cores: nil))).chip, "", "Nothing known: no chip line")
        XCTAssertEqual(content(gpu: .stale(Self.gpu())).chip, "Apple M5 Pro · 20-core", "An old reading keeps its chip")
    }

    func testTheHeaderSaysWhenTheReadingIsAwaitedNotAvailableOrOld() {
        for waiting in [content(gpu: nil), content(gpu: .measuring)] {
            XCTAssertEqual(waiting.word, "Measuring…", "No GPU reading yet: still measuring")
            XCTAssertEqual(waiting.percent, "–")
            XCTAssertEqual(waiting.level, .unknown)
        }
        let failed = content(gpu: .unavailable(.unsupported))
        XCTAssertEqual(failed.word, "Not available", "A failed reading says so")
        XCTAssertEqual(failed.percent, "–")
        XCTAssertEqual(failed.level, .unknown)
        let old = content(gpu: .stale(Self.gpu(device: 70)))
        XCTAssertEqual(old.word, "Busy · out of date", "An old reading is never shown as current")
        XCTAssertEqual(old.percent, "70%")
        XCTAssertEqual(old.level, .busy)
        let noDevice = content(gpu: .available(Self.gpu(device: nil)))
        XCTAssertEqual(noDevice.percent, "–", "No device reading: nothing is guessed")
        XCTAssertEqual(noDevice.level, .unknown)
        XCTAssertEqual(noDevice.chip, "Apple M5 Pro · 20-core")
    }

    // MARK: - Content: chart, bars and memory

    func testTheChartKeepsTheLastFiveMinutesOnZeroToHundredAndBreaksAtGaps() {
        XCTAssertEqual(GPUPopoverContent.chartMinutes, 5)
        let history = [Self.usage(600, 0, 30), Self.usage(760, 0, 20), Self.usage(880, 0, 48),
                       HistoryObservation(at: 900, segment: 1, content: .gap(.missing)),
                       Self.usage(940, 1, 130), Self.usage(1_000, 1, 70, stale: true)]
        let c = content(history: history, now: 1_000)
        XCTAssertEqual(c.chart.map(\.minutesAgo), [4, 2, 1, 0], "Older than 5 minutes is left out")
        XCTAssertEqual(c.chart.map(\.percent), [20, 48, 100, 70], "On a 0–100 axis")
        guard c.chart.count == 4 else { return XCTFail("Four points expected") }
        XCTAssertEqual(c.chart[0].segment, c.chart[1].segment)
        XCTAssertEqual(c.chart[2].segment, c.chart[3].segment)
        XCTAssertNotEqual(c.chart[1].segment, c.chart[2].segment, "A gap breaks the line")
        XCTAssertEqual(content(gpu: nil, history: history).chart.count, 4, "The history shows before the first reading too")
    }

    func testTheBarsShowDeviceRendererAndTiler() {
        let bars = content().bars
        XCTAssertEqual(bars.map(\.name), ["Device", "Renderer", "Tiler"])
        XCTAssertEqual(bars.map(\.value), ["42%", "40%", "12%"])
        XCTAssertEqual(bars.count, 3)
        for (bar, want) in zip(bars, [0.42, 0.40, 0.12]) {
            XCTAssertEqual(bar.fraction ?? -1, want, accuracy: 1e-9, "\(bar.name): a bar of percent / 100")
        }
        let partial = content(gpu: .available(Self.gpu(renderer: nil, tiler: 0))).bars
        XCTAssertEqual(partial.map(\.name), ["Device", "Renderer", "Tiler"], "A missing value keeps its row")
        XCTAssertEqual(partial.map(\.value), ["42%", "–", "0%"])
        XCTAssertNil(partial.count == 3 ? partial[1].fraction : 0, "Not measured: no bar")
        XCTAssertEqual(partial.count == 3 ? partial[2].fraction : nil, 0, "0 %: an empty bar")
        for none in [content(gpu: nil), content(gpu: .unavailable(.unsupported))] {
            XCTAssertEqual(none.bars, [Bar(name: "Device", value: "–", fraction: nil), Bar(name: "Renderer", value: "–", fraction: nil),
                                       Bar(name: "Tiler", value: "–", fraction: nil)], "No reading: the three rows wait")
        }
    }

    func testMemoryInUseFollowsTheOwnersMemoryUnit() {
        let binary = Fmt.bytes(Self.memoryBytes, unit: .binary), decimal = Fmt.bytes(Self.memoryBytes, unit: .decimal)
        XCTAssertNotEqual(binary, decimal, "Precondition: the two units read differently")
        XCTAssertEqual(content(unit: .binary).memory, "Memory in use: \(binary)")
        XCTAssertEqual(content(unit: .decimal).memory, "Memory in use: \(decimal)", "As the GPU item follows the memory choice")
        XCTAssertEqual(content(gpu: .available(Self.gpu(memory: nil))).memory, "Memory in use: –", "Not measured: nothing is guessed")
        XCTAssertEqual(content(gpu: nil).memory, "Memory in use: –")
    }

    // MARK: - Content: top GPU apps

    func testTopGPUListsTheBusiestThreeByShareWithTheKernelName() {
        let apps = GPUAppsSample.rates([Self.rate(10, "mds", 2), Self.rate(501, "com.apple.WebKit\u{202E}", 30),
                                        Self.rate(472, "WindowServer", 4.5), Self.rate(88, "Idle", 0), Self.rate(99, "Music", 12.25)])
        let c = content(apps: apps)
        XCTAssertEqual(c.apps.map { [String($0.pid), $0.name, $0.value] },
                       [["501", "com.apple.WebKit", "30%"], ["99", "Music", "12%"], ["472", "WindowServer", "4.5%"]],
                       "Busiest three by share, the kernel's cleaned name, one decimal under 10 %")
        XCTAssertNil(c.appsStatus, "With rows, no status line")
        XCTAssertEqual(c.note, "Share of GPU time")
        XCTAssertEqual(content(gpu: nil, apps: apps).apps.count, 3, "The list does not wait for the header reading")
    }

    func testTopGPUSaysMeasuringNotAvailableOrNoActivity() {
        let cases: [(GPUAppsSample?, String)] = [(nil, "Measuring…"), (.measuring, "Measuring…"), (.unavailable, "Not available"),
                                                 (.rates([]), "No GPU activity"), (.rates([Self.rate(88, "Idle", 0)]), "No GPU activity")]
        for (sample, status) in cases {
            let c = content(apps: sample)
            XCTAssertEqual(c.appsStatus, status, "\(String(describing: sample))")
            XCTAssertEqual(c.apps, [], "\(String(describing: sample)): no rows")
            XCTAssertEqual(c.note, "Share of GPU time")
        }
    }

    // MARK: - GPU clients: parsing and shares

    func testTheCreatorParserReadsThePidAndName() {
        XCTAssertEqual(GPUClientParser.pid(fromCreator: "pid 971, NotificationCent"), 971)
        XCTAssertEqual(GPUClientParser.name(fromCreator: "pid 971, NotificationCent"), "NotificationCent")
        XCTAssertEqual(GPUClientParser.pid(fromCreator: "pid 472, WindowServer"), 472)
        XCTAssertEqual(GPUClientParser.name(fromCreator: "pid 472, WindowServer"), "WindowServer")
        for bad in ["", "garbage", "pid x", "pid x, Foo", "pid , Foo", "pid 99999999999, Foo"] {
            XCTAssertNil(GPUClientParser.pid(fromCreator: bad), "\(bad): no pid")
        }
        for bad in ["", "garbage", "pid x"] {
            XCTAssertNil(GPUClientParser.name(fromCreator: bad), "\(bad): no name")
        }
    }

    func testTheGPUTimeIsTheSumOfAccumulatedGPUTime() {
        let usage: [[String: Any]] = [["accumulatedGPUTime": NSNumber(value: UInt64(1_000)), "API": "Metal"],
                                      ["accumulatedGPUTime": 500], ["API": "Metal"], ["accumulatedGPUTime": -5, "API": "Metal"]]
        XCTAssertEqual(GPUClientParser.gpuTimeNanos(usage), 1_000,
                       "Only Metal entries count; an entry without an API, a missing time and a negative time are ignored")
        let mixed: [[String: Any]] = [["API": "Metal", "accumulatedGPUTime": 1_000], ["API": "OpenGL", "accumulatedGPUTime": 500],
                                      ["accumulatedGPUTime": 250], ["API": "Metal", "accumulatedGPUTime": 20]]
        XCTAssertEqual(GPUClientParser.gpuTimeNanos(mixed), 1_020, "Metal entries are summed; another API or no API is ignored")
        XCTAssertEqual(GPUClientParser.gpuTimeNanos([]), 0)
    }

    func testCountersSumEachPidsClientsAndSkipBadCreators() {
        let clients: [(creator: String, appUsage: [[String: Any]])] = Self.mixedClients
        XCTAssertEqual(GPUClientParser.counters(from: clients), [Self.counter(501, "Safari", 175), Self.counter(472, "WindowServer", 7)],
                       "One counter per pid, summing its clients and keeping its first name; a bad creator is skipped")
    }

    static let mixedClients: [(creator: String, appUsage: [[String: Any]])] = [
        ("pid 501, Safari", [["API": "Metal", "accumulatedGPUTime": 100]]),
        ("garbage", [["API": "Metal", "accumulatedGPUTime": 9]]),
        ("pid 472, WindowServer", [["API": "Metal", "accumulatedGPUTime": 7]]),
        ("pid 501, SafariOther", [["API": "Metal", "accumulatedGPUTime": 50], ["API": "Metal", "accumulatedGPUTime": NSNumber(value: 25)]])]

    func testAWalkWithNoMeasurableClientOrCutShortIsNotAvailable() {
        XCTAssertEqual(GPUClientRegistry.childLimit, 4_096)
        let unreadable: [(creator: String, appUsage: [[String: Any]]?)] = [("pid 501, Safari", nil), ("pid 472, WindowServer", nil)]
        XCTAssertNil(GPUClientRegistry.counters(from: unreadable, truncated: false),
                     "No client carries a readable AppUsage array: not available, never a zero counter")
        let oneZero: [(creator: String, appUsage: [[String: Any]]?)] = [("pid 501, Safari", nil), ("pid 472, WindowServer", [])]
        XCTAssertEqual(GPUClientRegistry.counters(from: oneZero, truncated: false), [Self.counter(472, "WindowServer", 0)],
                       "An empty array is a valid zero; a client with no usage is skipped")
        let valid: [(creator: String, appUsage: [[String: Any]]?)] = Self.mixedClients.map { ($0.creator, $0.appUsage) }
        XCTAssertNil(GPUClientRegistry.counters(from: valid, truncated: true), "A walk cut short at the child limit is not available")
        XCTAssertEqual(GPUClientRegistry.counters(from: valid, truncated: false),
                       [Self.counter(501, "Safari", 175), Self.counter(472, "WindowServer", 7)],
                       "A complete walk with readable clients keeps the parser's counters")
    }

    func testSharesNeedTwoReadsAndAreGPUTimeOverElapsedTime() {
        XCTAssertEqual(LiveGPUAppsSampler.maximumGap, 10)
        var rates = GPUAppRates(maximumGap: LiveGPUAppsSampler.maximumGap)
        XCTAssertNil(rates.rates(from: [Self.counter(501, "Safari", 1_000_000_000), Self.counter(472, "WindowServer", 5_000_000_000)], at: 100),
                     "One read has no share yet")
        assertShares(rates.rates(from: [Self.counter(501, "Safari", 1_300_000_000), Self.counter(472, "WindowServer", 5_050_000_000),
                                        Self.counter(77, "Music", 9_000_000_000)], at: 101),
                     [(501, "Safari", 30), (472, "WindowServer", 5)],
                     "300 ms of GPU time in 1 s is 30 %; a process first seen now has no share yet")
        assertShares(rates.rates(from: [Self.counter(501, "Safari", 1_800_000_000), Self.counter(77, "Music", 9_000_000_000)], at: 103),
                     [(501, "Safari", 25), (77, "Music", 0)], "500 ms in 2 s is 25 %; an idle process has 0 %")
    }

    func testACounterThatWentBackIsDroppedAndAGapStartsOver() {
        var rates = GPUAppRates(maximumGap: LiveGPUAppsSampler.maximumGap)
        _ = rates.rates(from: [Self.counter(501, "Safari", 2_000_000_000), Self.counter(472, "WindowServer", 1_000_000_000)], at: 100)
        assertShares(rates.rates(from: [Self.counter(501, "Safari", 10), Self.counter(472, "WindowServer", 1_100_000_000)], at: 101),
                     [(472, "WindowServer", 10)], "A counter that went back (a new process on that pid) is dropped")
        XCTAssertFalse(rates.startedOver)
        XCTAssertNil(rates.rates(from: [Self.counter(472, "WindowServer", 1_200_000_000)], at: 112), "A gap above the maximum starts over")
        XCTAssertTrue(rates.startedOver)
        assertShares(rates.rates(from: [Self.counter(472, "WindowServer", 1_450_000_000)], at: 113), [(472, "WindowServer", 25)],
                     "The read after the gap is the new baseline")
        XCTAssertFalse(rates.startedOver)
        XCTAssertNil(rates.rates(from: [Self.counter(472, "WindowServer", 1_900_000_000)], at: 113), "No time passed: no share")
        assertShares(rates.rates(from: [Self.counter(472, "WindowServer", 1_950_000_000)], at: 114), [(472, "WindowServer", 50)],
                     "The earlier read stays the baseline after a zero-time read")
    }

    func testAPidReusedByAnotherProcessStartsANewBaseline() {
        var rates = GPUAppRates(maximumGap: LiveGPUAppsSampler.maximumGap)
        XCTAssertNil(rates.rates(from: [Self.counter(501, "Safari", 100_000_000), Self.counter(472, "WindowServer", 1_000_000_000)], at: 100))
        assertShares(rates.rates(from: [Self.counter(501, "Preview", 600_000_000), Self.counter(472, "WindowServer", 1_100_000_000)], at: 101),
                     [(472, "WindowServer", 10)], "Another process on pid 501 has no share until its own second read")
        assertShares(rates.rates(from: [Self.counter(501, "Preview", 900_000_000), Self.counter(472, "WindowServer", 1_200_000_000)], at: 102),
                     [(501, "Preview", 30), (472, "WindowServer", 10)], "Its second read gives it a share: 300 ms in 1 s is 30 %")
    }

    // MARK: - Live sampler (injected reader and a hand-driven tick)

    /// Stands in for the repeating timer: records each interval and cancel; the test fires the tick.
    private final class Ticker {
        var intervals: [Double] = []
        var ticks: [() -> Void] = []
        var cancels = 0
        var every: (Double, @escaping () -> Void) -> () -> Void {
            { [self] interval, tick in intervals.append(interval); ticks.append(tick); return { self.cancels += 1 } }
        }
        func fire() { ticks.last?() }
    }

    /// The next snapshots the reader returns, read from the sampler's own queue. The IORegistry is never read.
    private final class Reader {
        private let lock = NSLock()
        private var outputs: [[GPUAppCounter]?]
        private var calls = 0
        init(_ outputs: [[GPUAppCounter]?]) { self.outputs = outputs }
        func read() -> [GPUAppCounter]? {
            lock.lock(); defer { lock.unlock() }
            calls += 1
            return outputs.isEmpty ? nil : outputs.removeFirst()
        }
        var count: Int { lock.lock(); defer { lock.unlock() }; return calls }
    }

    /// A reader whose first call blocks until released, so a second tick queues behind it.
    private final class SlowReader {
        private let lock = NSLock()
        private let gate = DispatchSemaphore(value: 0)
        /// Signalled when the first call has started.
        let entered = DispatchSemaphore(value: 0)
        private var calls = 0
        func read() -> [GPUAppCounter]? {
            lock.lock(); calls += 1; let first = calls == 1; lock.unlock()
            if first { entered.signal(); _ = gate.wait(timeout: .now() + 2) }
            return [GPUPopoverTests.counter(501, "Safari", 1_000_000_000)]
        }
        func release() { gate.signal() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return calls }
    }

    /// Lets the sampler's queue and the main queue settle without waiting for a delivery.
    private func settle(_ seconds: TimeInterval = 0.3) {
        let none = expectation(description: "settle"); none.isInverted = true
        wait(for: [none], timeout: seconds)
    }

    func testTheAppsSamplerReadsAtStartThenEachTickAndDeliversOnTheMainThread() {
        let ticker = Ticker()
        let reader = Reader([[Self.counter(501, "Safari", 1_000_000_000)], [Self.counter(501, "Safari", 1_500_000_000)], nil])
        var times = [100.0, 101.0, 102.0, 103.0]
        let sampler = LiveGPUAppsSampler(read: reader.read, clock: { times.isEmpty ? 200 : times.removeFirst() }, interval: 1,
                                         every: ticker.every)
        var delivered: [GPUAppsSample] = [], onMain: [Bool] = []
        var arrived: XCTestExpectation?
        arrived = expectation(description: "shares after the second read")
        sampler.start { delivered.append($0); onMain.append(Thread.isMainThread); arrived?.fulfill() }
        XCTAssertEqual(ticker.intervals, [1], "One read per second")
        ticker.fire()
        wait(for: [arrived!], timeout: 1)
        XCTAssertEqual(delivered, [.rates([Self.rate(501, "Safari", 50)])], "Read once at start; the first read alone delivers nothing")
        arrived = expectation(description: "the reader fails")
        ticker.fire()
        wait(for: [arrived!], timeout: 1)
        XCTAssertEqual(delivered.count, 2)
        XCTAssertEqual(delivered.last, .unavailable, "The GPU clients could not be read")
        XCTAssertEqual(onMain, [true, true], "Delivered on the main thread")
        XCTAssertEqual(reader.count, 3)

        sampler.stop()
        XCTAssertEqual(ticker.cancels, 1, "Stopping cancels the tick")
        let none = expectation(description: "nothing after stop"); none.isInverted = true
        arrived = none
        ticker.fire()
        wait(for: [none], timeout: 0.3)
        XCTAssertEqual(reader.count, 3, "Stopped: the clients are not read again")
    }

    /// As the network sampler: a tick queued behind a slow read never reads after the popover closes.
    func testTheAppsSamplerRunsNoQueuedReadAfterStop() {
        let ticker = Ticker()
        let reader = SlowReader()
        let sampler = LiveGPUAppsSampler(read: reader.read, clock: { 100 }, interval: 1, every: ticker.every)
        var delivered: [GPUAppsSample] = []
        sampler.start { delivered.append($0) }
        XCTAssertEqual(reader.entered.wait(timeout: .now() + 1), .success, "The first read is running")
        ticker.fire()  // queued on the serial queue behind the slow read
        sampler.stop()
        reader.release()
        settle()
        XCTAssertEqual(reader.count, 1, "Stopped: the queued tick never reads; only the read already running finished")
        XCTAssertEqual(delivered, [], "Nothing is delivered after stop")
    }

    /// After shares were shown, a gap above the maximum (sleep) falls back to measuring once,
    /// until a new pair of reads gives fresh shares.
    func testTheAppsSamplerFallsBackToMeasuringAfterAGap() {
        let ticker = Ticker()
        let reader = Reader([[Self.counter(501, "Safari", 1_000_000_000)], [Self.counter(501, "Safari", 1_500_000_000)],
                             [Self.counter(501, "Safari", 1_600_000_000)], [Self.counter(501, "Safari", 1_850_000_000)]])
        let gap = 101 + LiveGPUAppsSampler.maximumGap + 9
        var times = [100.0, 101.0, gap, gap + 1]
        let sampler = LiveGPUAppsSampler(read: reader.read, clock: { times.isEmpty ? 1_000 : times.removeFirst() }, interval: 1,
                                         every: ticker.every)
        var delivered: [GPUAppsSample] = []
        var arrived: XCTestExpectation?
        sampler.start { delivered.append($0); arrived?.fulfill() }
        for n in 2...4 {
            let next = XCTestExpectation(description: "read \(n)")
            arrived = next
            ticker.fire()
            // Waits without failing: a missing delivery shows in the assertion below.
            _ = XCTWaiter().wait(for: [next], timeout: 0.5)
            arrived = nil
        }
        XCTAssertEqual(reader.count, 4)
        XCTAssertEqual(delivered, [.rates([Self.rate(501, "Safari", 50)]), .measuring, .rates([Self.rate(501, "Safari", 25)])],
                       "Shares, then measuring after the gap (the old shares are not kept), then fresh shares from the next pair")
        sampler.stop()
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

    /// Hand-built content, so the view tests do not depend on `make`.
    private func full() -> GPUPopoverContent {
        var c = GPUPopoverContent()
        c.chip = "Apple M5 Pro · 20-core"; c.percent = "42%"; c.level = .light; c.word = "Light"
        c.chart = [.init(minutesAgo: 2, percent: 30, segment: 0), .init(minutesAgo: 0, percent: 42, segment: 0)]
        c.bars = [Bar(name: "Device", value: "42%", fraction: 0.42), Bar(name: "Renderer", value: "40%", fraction: 0.4),
                  Bar(name: "Tiler", value: "12%", fraction: 0.12)]
        c.memory = "Memory in use: 1.5 GB"
        c.apps = [App(pid: 501, name: "com.apple.WebKit", value: "30%"), App(pid: 472, name: "WindowServer", value: "12%"),
                  App(pid: 99, name: "Music", value: "4.5%")]
        return c
    }

    /// The view never asks macOS about running apps; names and icons come from the content (B7).
    private func makeView() -> GPUPopoverView { GPUPopoverView(version: "1.2.0") }

    func testTheViewShowsEachPartInTheApprovedOrder() {
        let view = makeView()
        let c = full()
        view.render(c)
        XCTAssertNotNil((find(view, "gpu.popover.icon") as? NSImageView)?.image)
        XCTAssertEqual(text(view, "gpu.popover.caption"), "GPU")
        XCTAssertEqual(text(view, "gpu.popover.chip"), "Apple M5 Pro · 20-core")
        XCTAssertEqual(text(view, "gpu.popover.percent"), "42%")
        XCTAssertEqual(text(view, "gpu.popover.word"), "Light")
        let chart = find(view, "gpu.popover.chart") as? PopoverChartView
        XCTAssertEqual(chart?.points, c.chart)
        XCTAssertEqual(chart?.scale, 0...100, "A fixed 0–100 axis")
        XCTAssertEqual(chart?.minutes, GPUPopoverContent.chartMinutes)
        XCTAssertEqual((0..<3).map { text(view, "gpu.popover.bars.\($0).name") }, ["Device", "Renderer", "Tiler"])
        XCTAssertEqual((0..<3).map { text(view, "gpu.popover.bars.\($0).value") }, ["42%", "40%", "12%"])
        XCTAssertEqual((0..<3).map { (find(view, "gpu.popover.bars.\($0).bar") as? PopoverParts.BarView)?.fraction }, [0.42, 0.4, 0.12])
        XCTAssertEqual(text(view, "gpu.popover.memory"), "Memory in use: 1.5 GB")
        XCTAssertEqual(text(view, "gpu.popover.apps.title"), "Top GPU")
        XCTAssertEqual((0..<3).map { text(view, "gpu.popover.apps.\($0).name") }, ["com.apple.WebKit", "WindowServer", "Music"],
                       "Not a running app: the kernel's name")
        XCTAssertEqual((0..<3).map { text(view, "gpu.popover.apps.\($0).badge") }, ["Metal", "Metal", "Metal"])
        XCTAssertEqual((0..<3).map { text(view, "gpu.popover.apps.\($0).value") }, ["30%", "12%", "4.5%"])
        XCTAssertNotNil((find(view, "gpu.popover.apps.0.icon") as? NSImageView)?.image, "A generic icon when no app is running")
        XCTAssertEqual(text(view, "gpu.popover.apps.note"), "Share of GPU time")
        XCTAssertEqual(text(view, "gpu.popover.version"), "Haris 1.2.0")
        let titles = ["open", "settings", "updates", "quit"].map { (find(view, "gpu.popover.action.\($0)") as? NSButton)?.title }
        XCTAssertEqual(titles, ["Open Overview", "Settings…", "Check for Updates…", "Quit Haris"])
        // Top to bottom: caption over chip, chart, bars, memory, apps, note, actions, version.
        view.layoutSubtreeIfNeeded()
        let frame = { (id: String) in self.find(view, id).map { $0.convert($0.bounds, to: view) } }
        let order = ["gpu.popover.caption", "gpu.popover.chip", "gpu.popover.chart", "gpu.popover.bars.0.name", "gpu.popover.bars.1.name",
                     "gpu.popover.bars.2.name", "gpu.popover.memory", "gpu.popover.apps.title", "gpu.popover.apps.0.name",
                     "gpu.popover.apps.2.name", "gpu.popover.apps.note", "gpu.popover.action.open", "gpu.popover.version"]
        let tops = order.compactMap { frame($0)?.minY }
        XCTAssertEqual(tops.count, order.count)
        XCTAssertEqual(tops, tops.sorted(), "Parts appear in the approved order")
        if let caption = frame("gpu.popover.caption"), let digits = frame("gpu.popover.percent"), let chartFrame = frame("gpu.popover.chart") {
            XCTAssertGreaterThan(digits.minX, caption.maxX, "The device % sits on the right of the header")
            XCTAssertLessThan(digits.minY, chartFrame.minY, "The device % is in the header, above the chart")
        }
    }

    func testColoursFollowTheLevel() {
        let view = makeView()
        let percent = find(view, "gpu.popover.percent") as? NSTextField
        let word = find(view, "gpu.popover.word") as? NSTextField
        let chart = find(view, "gpu.popover.chart") as? PopoverChartView
        let icon = find(view, "gpu.popover.icon") as? NSImageView
        let cases: [(GPUPopoverContent.Level, NSColor)] = [(.light, .systemGreen), (.busy, .systemOrange), (.heavy, .systemRed),
                                                           (.unknown, .secondaryLabelColor)]
        for (level, color) in cases {
            XCTAssertEqual(GPUPopoverView.color(level), color, "\(level)")
            var c = full(); c.level = level
            view.render(c)
            XCTAssertEqual(percent?.textColor, color, "\(level): the device % colour")
            XCTAssertEqual(word?.textColor, color, "\(level): the level word colour")
            XCTAssertEqual(chart?.color, color, "\(level): the chart colour")
            XCTAssertEqual(icon?.contentTintColor, color, "\(level): the icon colour")
        }
    }

    func testEmptyPartsAreHiddenOrSayWhy() {
        let view = makeView()
        var waiting = GPUPopoverContent()
        waiting.word = "Measuring…"
        waiting.bars = [Bar(name: "Device", value: "–", fraction: nil), Bar(name: "Renderer", value: "–", fraction: nil),
                        Bar(name: "Tiler", value: "–", fraction: nil)]
        waiting.memory = "Memory in use: –"; waiting.appsStatus = "Measuring…"
        view.render(waiting)
        XCTAssertEqual(text(view, "gpu.popover.percent"), "–")
        XCTAssertEqual(text(view, "gpu.popover.word"), "Measuring…")
        XCTAssertEqual((0..<3).map { text(view, "gpu.popover.bars.\($0).value") }, ["–", "–", "–"])
        XCTAssertTrue(visible(find(view, "gpu.popover.bars.0.name")), "The three rows stay and wait")
        XCTAssertFalse(visible(find(view, "gpu.popover.bars.0.bar")), "Not measured: no bar")
        XCTAssertEqual(text(view, "gpu.popover.memory"), "Memory in use: –")
        XCTAssertEqual(text(view, "gpu.popover.apps.status"), "Measuring…")
        XCTAssertTrue(visible(find(view, "gpu.popover.apps.status")))
        XCTAssertFalse(visible(find(view, "gpu.popover.apps.0.name")), "No apps: no rows")
        XCTAssertTrue(visible(find(view, "gpu.popover.action.quit")), "The actions stay without a reading")
        var partial = full()
        partial.bars[1] = Bar(name: "Renderer", value: "–", fraction: nil)
        partial.apps = Array(partial.apps.prefix(2))
        view.render(partial)
        XCTAssertTrue(visible(find(view, "gpu.popover.bars.0.bar")))
        XCTAssertFalse(visible(find(view, "gpu.popover.bars.1.bar")), "A missing value has no bar")
        XCTAssertEqual(text(view, "gpu.popover.bars.1.value"), "–")
        XCTAssertTrue(visible(find(view, "gpu.popover.apps.1.name")))
        XCTAssertFalse(visible(find(view, "gpu.popover.apps.2.name")), "Only the apps there are")
        XCTAssertFalse(visible(find(view, "gpu.popover.apps.status")), "With rows, no status line")
    }

    func testRowsDoTheirActionAndCloseThePopover() {
        let view = makeView()
        let updates = UpdatesTests.FakeUpdates()
        var done: [String] = []
        view.actions = PopoverActions(openPage: { done.append("page \($0)") }, openSettings: { done.append("settings") },
                                      quit: { done.append("quit") }, updates: { updates })
        view.dismiss = { done.append("dismiss") }
        view.refreshUpdateRow()
        for id in ["open", "settings", "updates", "quit"] { (find(view, "gpu.popover.action.\(id)") as? NSButton)?.performClick(nil) }
        XCTAssertEqual(done, ["dismiss", "page overview", "dismiss", "settings", "dismiss", "dismiss", "quit"])
        XCTAssertEqual(updates.checks, 1)
        (find(view, "gpu.popover.summary") as? PopoverParts.ClickArea)?.click()
        XCTAssertEqual(done.suffix(2), ["dismiss", "page overview"], "The header, chart, bars and list open the Overview")
        updates.updateFound = true
        view.refreshUpdateRow()
        XCTAssertEqual((find(view, "gpu.popover.action.updates") as? NSButton)?.title, "Update Available…")
        updates.canCheck = false
        view.refreshUpdateRow()
        XCTAssertEqual((find(view, "gpu.popover.action.updates") as? NSButton)?.isEnabled, false, "Waits while a check is under way")
    }

    // MARK: - Controller

    /// A settings owner with only the memory unit set; it never touches real preferences.
    private final class UnitCommands: TopbarCommands {
        var snapshot: TopbarSnapshot
        init(memory: ByteUnit) {
            var schema = PreferencesSchema(); schema.memoryUnit = memory.rawValue
            snapshot = TopbarSnapshot(schema: schema, revision: 0, rates: [:])
        }
        func observe(_ receive: @escaping (UInt64, TopbarSnapshot) -> Void) -> UInt64? { 1 }
        func removeObserver(_ token: UInt64) {}
        func setVisible(_ category: String, visible: Bool, expectedRevision: UInt64) throws {}
        func setInterval(_ source: SourceID, requested: Double, expectedRevision: UInt64) throws {}
        func setTemperatureUnit(_ unit: TemperatureUnit, expectedRevision: UInt64) throws {}
        func setNetworkUnit(_ unit: NetworkUnit, expectedRevision: UInt64) throws {}
    }

    /// Records starts and stops; the test delivers shares by hand. The IORegistry is never read.
    private final class FakeApps: GPUAppsSampling {
        var starts = 0
        var stops = 0
        private(set) var deliver: ((GPUAppsSample) -> Void)?
        private(set) var last: ((GPUAppsSample) -> Void)?
        var running: Bool { deliver != nil }
        func start(deliver: @escaping (GPUAppsSample) -> Void) { starts += 1; self.deliver = deliver; last = deliver }
        func stop() { stops += 1; deliver = nil }
    }

    private final class CountingUpdates: AppUpdates {
        var automaticallyChecks = true, canCheck = true, updateFound = false
        var live: Set<UInt64> = [], next: UInt64 = 0
        func checkNow() {}
        func observe(_ changed: @escaping () -> Void) -> UInt64 { next += 1; live.insert(next); return next }
        func removeObserver(_ token: UInt64) { live.remove(token) }
    }

    private final class Fixture {
        var now: Double = 30
        var commands: (any TopbarCommands)?
        /// The runtime pulses only while something is subscribed, so these count its subscribers' lifetime.
        var pulsesStarted = 0, pulsesStopped = 0
        let sources = SourceID.allCases.map { id -> FakeSource in let s = FakeSource(id); s.cancelRecording = .ignored; return s }
        lazy var runtime = MenuMonitoringRuntime(service: MonitoringService(sources: sources, clock: { self.now }),
                                                 startPulse: { [unowned self] _ in self.pulsesStarted += 1; return { self.pulsesStopped += 1 } },
                                                 clock: { self.now })
        let apps = FakeApps()
        var popover: GPUPopoverController!
        init() {
            for source in sources { source.now = { [weak self] in self?.now ?? 0 } }
            popover = GPUPopoverController(runtime: runtime, commands: { [unowned self] in self.commands }, apps: apps, version: "1.2.0")
        }
        func shutdown() { popover.detach(); runtime.shutdown() }
        func source(_ id: SourceID) -> FakeSource { sources.first { $0.source == id }! }
        func pending(_ id: SourceID) -> Int { source(id).requests.indices.filter { !source(id).finished.contains($0) }.count }
        /// Finishes every pending read of `id`; each requested number (gpu.usage) is 50.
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

    func testOpenReadsTheGPUAndShowsIt() {
        let f = Fixture(); defer { f.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        XCTAssertGreaterThan(f.pending(.gpuFast), 0, "The GPU is read while it is open")
        XCTAssertEqual(f.source(.gpuFast).requests.last?.details, [.gpu])
        XCTAssertEqual(f.text("gpu.popover.word"), "Measuring…", "Before the first reading")
        XCTAssertEqual(f.text("gpu.popover.percent"), "–")
        f.complete(.gpuFast, Self.gpu())
        XCTAssertEqual(f.text("gpu.popover.percent"), "42%")
        XCTAssertEqual(f.text("gpu.popover.word"), "Light")
        XCTAssertEqual(f.text("gpu.popover.chip"), "Apple M5 Pro · 20-core")
        XCTAssertEqual((0..<3).map { f.text("gpu.popover.bars.\($0).value") }, ["42%", "40%", "12%"])
        XCTAssertEqual(f.text("gpu.popover.memory"), "Memory in use: \(Fmt.bytes(Self.memoryBytes, unit: .binary))")
    }

    func testOpeningDuringTheItemsReadJoinsItWithoutAnotherOne() {
        let f = Fixture(); defer { f.shutdown() }
        let menu = ModuleController(module: GPUModule(driver: f.runtime), runtime: f.runtime, ui: ModuleUIRecorder().hooks)
        defer { menu.shutdown() }
        menu.start()
        f.runtime.pulse()
        XCTAssertEqual(f.source(.gpuFast).requests.count, 1, "Precondition: the item's GPU read is in flight")
        f.popover.attach()
        f.complete(.gpuFast, Self.gpu())
        XCTAssertEqual(f.text("gpu.popover.percent"), "42%", "The popover joins the read already in flight")
        XCTAssertEqual(f.source(.gpuFast).requests.count, 1, "No second GPU read")
    }

    func testTheHeaderSaysMeasuringUntilTheFirstReadingAndNotAvailableWhenItFails() {
        let f = Fixture(); defer { f.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        XCTAssertGreaterThan(f.pending(.gpuFast), 0)
        XCTAssertEqual(f.text("gpu.popover.word"), "Measuring…")
        f.complete(.gpuFast, nil)
        XCTAssertEqual(f.text("gpu.popover.word"), "Not available", "A failed reading says so")
        XCTAssertEqual(f.text("gpu.popover.percent"), "–")
    }

    func testWithdrawnReadingsClearTheHeaderUntilAFreshOne() {
        let f = Fixture(); defer { f.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        f.complete(.gpuFast, Self.gpu())
        XCTAssertEqual(f.text("gpu.popover.percent"), "42%")
        f.runtime.wake(epoch: 1)
        XCTAssertEqual(f.text("gpu.popover.word"), "Measuring…", "The readings were withdrawn, as after sleep")
        XCTAssertEqual(f.text("gpu.popover.percent"), "–", "The old device % is not shown")
        XCTAssertEqual(f.text("gpu.popover.bars.0.value"), "–", "The old bars are not shown")
        XCTAssertEqual(f.text("gpu.popover.memory"), "Memory in use: –")
        f.runtime.pulse()
        XCTAssertGreaterThan(f.pending(.gpuFast), 0, "The GPU is read again")
        f.complete(.gpuFast, Self.gpu())
        XCTAssertEqual(f.text("gpu.popover.percent"), "42%", "A fresh reading shows again")
    }

    func testTheChartComesFromTheLiveHistoryAndTheMemoryUnitFromTheSettings() {
        let f = Fixture(); defer { f.shutdown() }
        f.commands = UnitCommands(memory: .decimal)
        f.popover.attach()
        f.runtime.pulse()
        f.complete(.gpuFast, Self.gpu())
        let chart = f.view("gpu.popover.chart") as? PopoverChartView
        XCTAssertEqual(chart?.points.map(\.percent), [50], "The gpu.usage reading the runtime keeps")
        XCTAssertEqual(chart?.points.map(\.minutesAgo), [0], "Measured on the history's own clock")
        XCTAssertEqual(f.text("gpu.popover.memory"), "Memory in use: \(Fmt.bytes(Self.memoryBytes, unit: .decimal))",
                       "The owner chose decimal memory units")
    }

    func testTheAppsListRunsOnlyWhileOpen() {
        let f = Fixture(); defer { f.shutdown() }
        f.popover.attach()
        XCTAssertEqual(f.apps.starts, 1, "Opening starts the GPU apps sampler")
        XCTAssertEqual(f.text("gpu.popover.apps.status"), "Measuring…")
        f.apps.deliver?(.rates([Self.rate(501, "Safari", 30), Self.rate(472, "WindowServer", 4.5)]))
        XCTAssertEqual(f.text("gpu.popover.apps.0.name"), "Safari")
        XCTAssertEqual(f.text("gpu.popover.apps.0.value"), "30%")
        XCTAssertEqual(f.text("gpu.popover.apps.1.name"), "WindowServer")
        XCTAssertEqual(f.text("gpu.popover.apps.1.value"), "4.5%")
        f.apps.deliver?(.unavailable)
        XCTAssertEqual(f.text("gpu.popover.apps.status"), "Not available", "The GPU clients could not be read")
        XCTAssertFalse(visible(f.view("gpu.popover.apps.0.name")), "The old shares are not kept")
        f.apps.deliver?(.rates([Self.rate(88, "Idle", 0)]))
        XCTAssertEqual(f.text("gpu.popover.apps.status"), "No GPU activity")
        f.popover.detach()
        XCTAssertEqual(f.apps.stops, 1, "Closing stops the sampler")
        XCTAssertFalse(f.apps.running)
        f.apps.last?(.rates([Self.rate(9, "Late", 90)]))
        XCTAssertNotEqual(f.text("gpu.popover.apps.0.name"), "Late", "A late result after closing is ignored")
        f.popover.attach()
        XCTAssertEqual(f.apps.starts, 2, "Reopening starts it again")
        XCTAssertEqual(f.text("gpu.popover.apps.status"), "Measuring…", "Reopening waits for fresh shares")
    }

    func testReadingsStopWhenItClosesAndNoSubscriptionIsLeftBehind() {
        let f = Fixture(); defer { f.shutdown() }
        for open in 1...3 {
            f.popover.attach()
            XCTAssertEqual(f.pulsesStarted, open, "The popover is the only subscriber, so opening starts the runtime's pulse")
            XCTAssertTrue(f.apps.running, "The apps sampler runs while open")
            f.runtime.pulse()
            XCTAssertGreaterThan(f.pending(.gpuFast), 0, "The GPU is read while it is open")
            f.complete(.gpuFast, Self.gpu())
            f.popover.detach()
            XCTAssertEqual(f.pulsesStopped, open, "Closing leaves no subscription behind, so the pulse stops")
            XCTAssertFalse(f.apps.running, "Closed: the apps sampler stops")
            let before = f.source(.gpuFast).requests.count
            f.now += 600
            f.runtime.pulse()
            XCTAssertEqual(before, f.source(.gpuFast).requests.count, "Closed: no more GPU reads for the popover")
        }
    }

    func testReopeningNeverStartsASecondSamplerOrUpdaterObserver() {
        let f = Fixture(); defer { f.shutdown() }
        let updates = CountingUpdates()
        f.popover.view.actions.updates = { updates }
        f.popover.attach()
        XCTAssertEqual(updates.live.count, 1, "Open: the popover follows the updater")
        f.popover.attach()
        XCTAssertEqual(updates.live.count, 1, "Reopening never adds a second observer")
        XCTAssertEqual(f.apps.starts - f.apps.stops, 1, "Reopening never leaves a second sampler running")
        XCTAssertTrue(f.apps.running)
        f.popover.detach()
        XCTAssertEqual(updates.live, [], "Closing removes the observer")
        XCTAssertFalse(f.apps.running)
    }

    func testALeftClickOnTheGPUItemOpensThePopoverAndARightClickTheMenu() {
        let f = Fixture(); defer { f.shutdown() }
        var shown: [NSView] = [], menus: [NSMenu] = []
        var ui = ModuleControllerUI(configure: { _, _, _ in }, setVisible: { _ in }, apply: { _, _ in })
        ui.popover = StatusPopoverHost(show: { shown.append($0) }, close: {}, showMenu: { menus.append($0) })
        let item = ModuleController(module: GPUModule(driver: f.runtime), runtime: f.runtime, ui: ui, popover: f.popover)
        defer { item.shutdown() }
        item.statusClicked(rightClick: false)
        XCTAssertTrue(shown.last === f.popover.view)
        f.runtime.pulse()
        XCTAssertGreaterThan(f.pending(.gpuFast), 0, "Opening starts the popover's GPU reading")
        f.complete(.gpuFast, Self.gpu())
        XCTAssertEqual(f.text("gpu.popover.percent"), "42%", "The drawn popover, not the text menu")
        item.statusClicked(rightClick: true)
        XCTAssertEqual(menus.count, 1, "A right-click still opens the menu")
        XCTAssertFalse(item.isPopoverShown)
    }
}

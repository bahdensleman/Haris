import XCTest
import AppKit
import BatteryBarCore
import BatteryBarPlatform
@testable import BatteryBar

/// 1.2.0 step 5 (Issue #359): the network menu-bar popover in the approved layout.
/// Readings, pings and nettop snapshots are synthetic; nothing here runs ping or nettop,
/// touches the owner's network, apps, files or preferences.
final class NetworkPopoverTests: XCTestCase {
    typealias App = NetworkPopoverContent.App

    // MARK: - Fixtures

    static func traffic(totalIn: UInt64? = 1_500_000_000, totalOut: UInt64? = 250_000_000) -> ModuleDetail {
        .networkTraffic(NetworkTrafficDetail(downRate: FiniteNumber(2_500_000), upRate: FiniteNumber(800_000), totalIn: totalIn, totalOut: totalOut,
                                             coverage: totalIn != nil && totalOut != nil ? .complete : .unavailable)!)
    }
    static func interface(bsd: String? = "en0", display: String? = "Wi-Fi", ipv4: String? = "192.168.1.20",
                          router: String? = "192.168.1.1") -> ModuleDetail {
        .networkInterface(NetworkInterfaceDetail(bsdName: bsd, displayName: display, ipv4: ipv4, router: router)!)
    }

    private static func rate(_ name: String, _ state: SampleState) -> MetricSample {
        MetricSample(id: MetricCatalog.standard.resolve(name)!, unit: .bytesPerSecond, state: state, capturedAt: 10,
                     displayTime: Date(timeIntervalSince1970: 1_000))!
    }
    private func frame(_ source: SourceID, samples: [MetricSample] = [], _ kind: DetailKind? = nil,
                       _ state: DetailState<ModuleDetail>? = nil) -> MonitoringDelivery? {
        let details = kind.flatMap { kind in state.map { [DetailSample(kind: kind, state: $0, capturedAt: 10,
                                                                       displayTime: Date(timeIntervalSince1970: 1_000), completeness: .complete)!] } } ?? []
        return MonitoringDelivery(source: source, acquisitionID: 1, generation: 1, samples: samples, details: details)
    }

    private static let downRate = SampleState.available(FiniteNumber(2_500_000)!)
    private static let upRate = SampleState.available(FiniteNumber(800_000)!)
    private func content(down: SampleState? = NetworkPopoverTests.downRate, up: SampleState? = NetworkPopoverTests.upRate,
                         traffic: DetailState<ModuleDetail>? = .available(NetworkPopoverTests.traffic()),
                         interface: DetailState<ModuleDetail>? = .available(NetworkPopoverTests.interface()),
                         history: (down: [HistoryObservation], up: [HistoryObservation]) = ([], []), now: Double = 1_000,
                         unit: NetworkUnit = .bytes, latency: RouterLatencyWindow? = nil, router: String? = "192.168.1.1",
                         apps: NetworkAppsSample = .measuring) -> NetworkPopoverContent {
        let rates = [down.map { Self.rate("network.download-rate", $0) }, up.map { Self.rate("network.upload-rate", $0) }].compactMap { $0 }
        let frames = [frame(.networkFast, samples: rates, .networkTraffic, traffic), frame(.networkDetail, .networkInterface, interface)].compactMap { $0 }
        return NetworkPopoverContent.make(network: frames, history: history, now: now, unit: unit, latency: latency, router: router, apps: apps)
    }

    private static func window(_ pings: [Double?]) -> RouterLatencyWindow {
        var window = RouterLatencyWindow()
        for ping in pings { window.add(RouterPing(roundTripMs: ping)) }
        return window
    }

    // MARK: - Content: rates and chart

    func testTheRatesShowTheLiveDownloadAndUploadInTheChosenUnit() {
        let c = content()
        XCTAssertEqual(c.down, Fmt.rate(2_500_000, unit: .bytes))
        XCTAssertEqual(c.down, "2.5 MB/s")
        XCTAssertEqual(c.up, Fmt.rate(800_000, unit: .bytes))
        let bits = content(unit: .bits)
        XCTAssertEqual(bits.down, "20.0 Mb/s", "Bits per second when the owner chose bits, like the menu-bar item")
        XCTAssertEqual(bits.up, Fmt.rate(800_000, unit: .bits))
        XCTAssertEqual(content(down: .stale(FiniteNumber(2_500_000)!)).down, "2.5 MB/s", "An old rate still shows its value")
        XCTAssertFalse(c.stale, "Live readings are not out of date")
    }

    func testTheRatesSayWhenTheyAreMeasuringOrNotAvailable() {
        for (state, text) in [(nil, "Measuring…"), (.measuring, "Measuring…"), (.unavailable(.failed), "Not available")] as [(SampleState?, String)] {
            let c = content(down: state, up: state)
            XCTAssertEqual(c.down, text, String(describing: state))
            XCTAssertEqual(c.up, text, String(describing: state))
        }
        XCTAssertEqual(content(up: .measuring).down, "2.5 MB/s", "Each side stands on its own reading")
    }

    func testOldTrafficIsMarkedOutOfDate() {
        let history = ([Self.observation("network.download-rate", at: 990, segment: 0, 8_000_000)], [HistoryObservation]())
        let old = content(down: .stale(FiniteNumber(2_500_000)!), up: .stale(FiniteNumber(800_000)!), traffic: .stale(Self.traffic()), history: history)
        XCTAssertTrue(old.stale)
        XCTAssertEqual(old.peak, "Last 5 minutes · peak 8.0 MB/s · out of date", "Like the disk popover, the caption says the reading is old")
        XCTAssertTrue(content(down: .stale(FiniteNumber(2_500_000)!)).stale, "An old download rate alone is enough")
        XCTAssertTrue(content(traffic: .stale(Self.traffic())).stale, "An old traffic detail alone is enough")
        XCTAssertEqual(content(traffic: .stale(Self.traffic())).peak, "Last 5 minutes · out of date", "No peak to name, still out of date")
        let fresh = content(history: history)
        XCTAssertFalse(fresh.stale)
        XCTAssertEqual(fresh.peak, "Last 5 minutes · peak 8.0 MB/s", "A live reading has no suffix")
    }

    private static func observation(_ name: String, at: Double, segment: UInt64, _ value: Double, stale: Bool = false) -> HistoryObservation {
        let state: SampleState = stale ? .stale(FiniteNumber(value)!) : .available(FiniteNumber(value)!)
        return HistoryObservation(at: at, segment: segment, content: .value(MetricSample(id: MetricCatalog.standard.resolve(name)!, unit: .bytesPerSecond,
                                                                                         state: state, capturedAt: at, displayTime: Date(timeIntervalSince1970: at))!))
    }

    func testTheChartMirrorsDownloadsAboveAndUploadsBelowOnOneScaleOverFiveMinutes() {
        let downloads = [Self.observation("network.download-rate", at: 600, segment: 0, 9_000_000),
                         Self.observation("network.download-rate", at: 760, segment: 0, 1_000_000),
                         Self.observation("network.download-rate", at: 880, segment: 0, 4_000_000),
                         HistoryObservation(at: 900, segment: 1, content: .gap(.missing)),
                         Self.observation("network.download-rate", at: 940, segment: 1, 2_000_000)]
        let uploads = [Self.observation("network.upload-rate", at: 760, segment: 0, 500_000),
                       Self.observation("network.upload-rate", at: 1_000, segment: 1, 8_000_000, stale: true)]
        let c = content(history: (downloads, uploads), now: 1_000)
        XCTAssertEqual(c.chart.peak, 8_000_000, "The peak is the largest rate in either series inside the window")
        XCTAssertEqual(c.chart.up.map(\.minutesAgo), [4, 2, 1], "Downloads above the line; older than 5 minutes is left out")
        XCTAssertEqual(c.chart.up.map(\.percent), [12.5, 50, 25], "Each point is its share of the one shared peak")
        XCTAssertEqual(c.chart.down.map(\.minutesAgo), [4, 0], "Uploads below the line")
        XCTAssertEqual(c.chart.down.map(\.percent), [6.25, 100])
        if c.chart.up.count == 3 {
            XCTAssertEqual(c.chart.up[0].segment, c.chart.up[1].segment)
            XCTAssertNotEqual(c.chart.up[1].segment, c.chart.up[2].segment, "A gap breaks the line")
        }
        XCTAssertEqual(c.peak, "Last 5 minutes · peak \(Fmt.rate(8_000_000, unit: .bytes))")
        XCTAssertEqual(c.peak, "Last 5 minutes · peak 8.0 MB/s")
        XCTAssertEqual(content(history: (downloads, uploads), now: 1_000, unit: .bits).peak, "Last 5 minutes · peak 64.0 Mb/s",
                       "The peak follows the chosen unit")
        XCTAssertEqual(NetworkPopoverContent.chartMinutes, 5)
        let empty = content(history: ([], []))
        XCTAssertEqual(empty.chart, PopoverMirroredChart(up: [], down: [], peak: 0))
        XCTAssertEqual(empty.peak, "Last 5 minutes", "No history yet: no peak to name")
    }

    // MARK: - Content: connection

    func testTheConnectionShowsTheInterfaceAddressAndTotalsSinceLaunch() {
        let c = content()
        XCTAssertEqual(c.interface, "Wi-Fi (en0)", "macOS's name for the interface, then its BSD name")
        XCTAssertEqual(c.ip, "192.168.1.20")
        XCTAssertEqual(c.since, "Since Haris opened ↓ \(Fmt.bytes(1_500_000_000)) ↑ \(Fmt.bytes(250_000_000))")
        XCTAssertEqual(c.since, "Since Haris opened ↓ 1.5 GB ↑ 250 MB")
        XCTAssertEqual(content(interface: .available(Self.interface(display: nil))).interface, "en0", "No display name: the BSD name alone")
        XCTAssertEqual(content(interface: .available(Self.interface(bsd: "en0\t", display: "Wi\n-Fi\u{202E}"))).interface, "Wi-Fi (en0)",
                       "Control and format characters are dropped")
        XCTAssertEqual(content(interface: .available(Self.interface(ipv4: nil))).ip, "–", "Connected without an IPv4 address")
        XCTAssertEqual(content(interface: .stale(Self.interface())).interface, "Wi-Fi (en0) · out of date",
                       "An old reading keeps its values and says it is old (Codex r1 finding 4)")
        XCTAssertEqual(content(interface: .stale(Self.interface())).ip, "192.168.1.20", "An old reading keeps its address")
        XCTAssertEqual(content(traffic: .available(Self.traffic(totalIn: nil, totalOut: 250_000_000))).since,
                       "Since Haris opened ↓ – ↑ \(Fmt.bytes(250_000_000))", "A missing total says so")
        XCTAssertEqual(content(traffic: nil).since, "", "No traffic reading: no totals line")
    }

    func testTheConnectionSaysNotConnectedOrWaiting() {
        let offline = content(interface: .available(Self.interface(bsd: nil, display: nil, ipv4: nil, router: nil)))
        XCTAssertEqual(offline.interface, "Not connected")
        XCTAssertEqual(offline.ip, "")
        for (state, text) in [(nil, "Measuring…"), (.measuring, "Measuring…"), (.unavailable(.failed), "Not available")] as [(DetailState<ModuleDetail>?, String)] {
            let c = content(interface: state)
            XCTAssertEqual(c.interface, text, String(describing: state))
            XCTAssertEqual(c.ip, "", String(describing: state))
        }
    }

    /// Codex r1 finding 4: an old interface reading is marked on its own line, and only
    /// old traffic marks the chart caption.
    func testAnOldInterfaceIsMarkedOnTheConnectionLineAndOldTrafficOnlyOnTheCaption() {
        let history = ([Self.observation("network.download-rate", at: 990, segment: 0, 8_000_000)], [HistoryObservation]())
        let oldInterface = content(interface: .stale(Self.interface()), history: history)
        XCTAssertTrue(oldInterface.interface.hasSuffix(" · out of date"), "Fresh rates, old interface: the connection line says so, got \(oldInterface.interface)")
        XCTAssertEqual(oldInterface.interface, "Wi-Fi (en0) · out of date")
        XCTAssertFalse(oldInterface.peak.contains("out of date"), "The traffic is live, so the caption is not the one marking it")
        XCTAssertEqual(oldInterface.peak, "Last 5 minutes · peak 8.0 MB/s")
        XCTAssertEqual(oldInterface.down, "2.5 MB/s")
        let oldTraffic = content(down: .stale(FiniteNumber(2_500_000)!), up: .stale(FiniteNumber(800_000)!), traffic: .stale(Self.traffic()),
                                 history: history)
        XCTAssertEqual(oldTraffic.peak, "Last 5 minutes · peak 8.0 MB/s · out of date", "Old traffic marks the caption")
        XCTAssertEqual(oldTraffic.interface, "Wi-Fi (en0)", "A live interface reading is not marked")
        XCTAssertFalse(oldTraffic.interface.contains("out of date"))
        let both = content(down: .stale(FiniteNumber(2_500_000)!), traffic: .stale(Self.traffic()), interface: .stale(Self.interface()))
        XCTAssertTrue(both.peak.hasSuffix(" · out of date"), "Both old: each part says so")
        XCTAssertEqual(both.interface, "Wi-Fi (en0) · out of date")
    }

    // MARK: - Content: latency to the router

    func testLatencyShowsTheWindowsMeanJitterAndLoss() {
        let c = content(latency: Self.window([2.7, 3.0, 3.3, 3.0]))
        XCTAssertNil(c.latencyStatus)
        XCTAssertEqual(c.latency, "3.0 ms", "The mean round trip of the successful pings")
        XCTAssertEqual(c.jitter, "0.3 ms", "The mean change between consecutive round trips")
        XCTAssertEqual(c.loss, "0 %")
        let lossy = content(latency: Self.window([2.0, nil, 4.0]))
        XCTAssertEqual(lossy.latency, "3.0 ms", "Lost pings are left out of the mean")
        XCTAssertEqual(lossy.loss, "33 %", "Lost pings as a share of those sent in the window")
        XCTAssertEqual(content(latency: Self.window([3.0, nil, nil])).loss, "67 %", "Two of three lost: 66.7 rounds to the nearest whole percent")
    }

    func testLatencySaysMeasuringNoRouterOrAllLost() {
        for window in [nil, RouterLatencyWindow()] as [RouterLatencyWindow?] {
            let c = content(latency: window)
            XCTAssertEqual(c.latencyStatus, "Measuring…", "Before the first ping's result")
            XCTAssertEqual([c.latency, c.jitter, c.loss], ["–", "–", "–"])
        }
        for router in [nil, "fe80::1", "10.0.0.1; rm"] as [String?] {
            XCTAssertEqual(content(latency: Self.window([3.0]), router: router).latencyStatus, "No router",
                           "Only an IPv4 router address is pinged: \(String(describing: router))")
        }
        XCTAssertEqual(content(interface: .available(Self.interface(bsd: nil, display: nil, ipv4: nil, router: nil)), router: nil).latencyStatus,
                       "No router", "Not connected: no router to ping")
        XCTAssertEqual(content(interface: nil, router: nil).latencyStatus, "Measuring…", "The interface is not read yet")
        let lost = content(latency: Self.window([nil, nil, nil]))
        XCTAssertNil(lost.latencyStatus, "All lost is a result, not a wait")
        XCTAssertEqual(lost.latency, "–")
        XCTAssertEqual(lost.jitter, "–")
        XCTAssertEqual(lost.loss, "100 %")
    }

    func testAnOldInterfaceReadingSaysOutOfDateInsteadOfTheLatency() {
        let c = content(interface: .stale(Self.interface()), latency: Self.window([2.7, 3.0, 3.3, 3.0]), router: "192.168.1.1")
        XCTAssertFalse(c.stale, "The traffic is live")
        XCTAssertEqual(c.latencyStatus, "Out of date", "An old interface reading: the router is not trusted")
        XCTAssertEqual([c.latency, c.jitter, c.loss], ["–", "–", "–"], "No values from an old reading")
    }

    // MARK: - Content: top network apps

    private static func app(_ pid: Int32, _ name: String, _ down: Double, _ up: Double) -> NetworkAppRate {
        NetworkAppRate(pid: pid, name: name, downRate: down, upRate: up)
    }

    func testTopAppsAreTheBusiestThreeWithBarsAgainstTheBusiest() {
        let rates = [Self.app(1, "Mail", 1_000, 0), Self.app(2, "Safari\n", 3_000, 1_000), Self.app(3, "Idle", 0, 0),
                     Self.app(4, "Music", 500, 500), Self.app(5, "Notes", 100, 100)]
        let c = content(apps: .rates(rates))
        XCTAssertNil(c.appsStatus)
        XCTAssertEqual(c.apps.map(\.name), ["Safari", "Mail", "Music"], "The top 3 by in+out; ties keep nettop's order; names are cleaned")
        XCTAssertEqual(c.apps.map(\.fraction), [1, 0.25, 0.25], "Each bar is a share of the busiest app")
        XCTAssertEqual(c.apps.first.map { [$0.name, $0.down, $0.up] }, ["Safari", Fmt.rate(3_000, unit: .bytes), Fmt.rate(1_000, unit: .bytes)])
        XCTAssertEqual(c.apps.first?.fraction, 1)
        XCTAssertEqual(content(unit: .bits, apps: .rates(rates)).apps.first?.down, Fmt.rate(3_000, unit: .bits), "The chosen unit")
        XCTAssertEqual(content(apps: .rates(Array(rates.prefix(2)))).apps.count, 2, "Only the apps there are")
    }

    func testTopAppsSayMeasuringNotAvailableOrNoTraffic() {
        let waiting = content(apps: .measuring)
        XCTAssertEqual(waiting.appsStatus, "Measuring…", "Before two nettop snapshots")
        XCTAssertEqual(waiting.apps, [])
        XCTAssertEqual(content(apps: .unavailable).appsStatus, "Not available", "nettop could not be read")
        XCTAssertEqual(content(apps: .rates([])).appsStatus, "No traffic")
        let idle = content(apps: .rates([Self.app(3, "Idle", 0, 0)]))
        XCTAssertEqual(idle.appsStatus, "No traffic", "Apps that moved no bytes are not listed")
        XCTAssertEqual(idle.apps, [])
    }

    // MARK: - Ping parsing and the latency window

    static let pingSuccess = """
        PING 192.168.1.1 (192.168.1.1): 56 data bytes

        --- 192.168.1.1 ping statistics ---
        1 packets transmitted, 1 packets received, 0.0% packet loss
        round-trip min/avg/max/stddev = 2.662/2.662/2.662/0.000 ms

        """
    static let pingLost = """
        PING 192.168.1.1 (192.168.1.1): 56 data bytes

        --- 192.168.1.1 ping statistics ---
        1 packets transmitted, 0 packets received, 100.0% packet loss

        """

    func testThePingParserReadsTheRoundTripOrALoss() {
        XCTAssertEqual(RouterPingParser.parse(Self.pingSuccess), RouterPing(roundTripMs: 2.662))
        XCTAssertEqual(RouterPingParser.parse(Self.pingLost), RouterPing(roundTripMs: nil), "No reply: a lost ping")
        let spread = Self.pingSuccess.replacingOccurrences(of: "2.662/2.662/2.662/0.000", with: "2.100/3.000/4.200/0.800")
        XCTAssertEqual(RouterPingParser.parse(spread), RouterPing(roundTripMs: 3.0), "The avg field, not min, max or stddev")
        XCTAssertNil(RouterPingParser.parse("ping: cannot resolve router: Unknown host\n"), "Not ping's summary")
        XCTAssertNil(RouterPingParser.parse(""))
    }

    func testTheLatencyWindowKeepsTheLastTenAndComputesItsValues() {
        var window = RouterLatencyWindow()
        XCTAssertEqual(window.count, 0)
        XCTAssertNil(window.latencyMs); XCTAssertNil(window.jitterMs); XCTAssertNil(window.lossPercent)
        for ms in [2.7, 3.0, 3.3, 3.0] { window.add(RouterPing(roundTripMs: ms)) }
        XCTAssertEqual(window.count, 4)
        XCTAssertEqual(window.latencyMs ?? -1, 3.0, accuracy: 1e-9)
        XCTAssertEqual(window.jitterMs ?? -1, 0.3, accuracy: 1e-9)
        XCTAssertEqual(window.lossPercent, 0)
        window.add(RouterPing(roundTripMs: nil))
        XCTAssertEqual(window.lossPercent ?? -1, 20, accuracy: 1e-9, "One of five lost")
        XCTAssertEqual(window.latencyMs ?? -1, 3.0, accuracy: 1e-9)
        XCTAssertEqual(RouterLatencyWindow.size, 10)
        var full = Self.window([nil, nil] + Array(repeating: 5.0, count: 10))
        XCTAssertEqual(full.count, 10, "Only the last ten results")
        XCTAssertEqual(full.lossPercent, 0, "The two older losses left the window")
        XCTAssertEqual(full.latencyMs ?? -1, 5, accuracy: 1e-9)
        XCTAssertEqual(full.jitterMs ?? -1, 0, accuracy: 1e-9)
        full.add(RouterPing(roundTripMs: nil))
        XCTAssertEqual(full.count, 10)
        XCTAssertEqual(full.lossPercent ?? -1, 10, accuracy: 1e-9)
        XCTAssertNil(Self.window([4.0]).jitterMs, "One round trip has no change to measure")
        let lost = Self.window([nil, nil, nil])
        XCTAssertNil(lost.latencyMs); XCTAssertNil(lost.jitterMs)
        XCTAssertEqual(lost.lossPercent, 100)
    }

    func testOnlyADottedQuadRouterIsPinged() {
        for address in ["10.0.0.138", "192.168.1.1", "172.16.0.1", "10.0.0.0", "0.0.0.0"] {
            XCTAssertTrue(LiveRouterLatencySampler.isIPv4(address), address)
        }
        for address in ["fe80::1", "10.0.0.138; rm", "", "256.1.1.1", "1.2.3", "1.2.3.4.5", " 10.0.0.1", "-c", "router.local", "١٠.٠.٠.١",
                        "10.0.0.010", "010.0.0.1"] {
            XCTAssertFalse(LiveRouterLatencySampler.isIPv4(address), address)
        }
        XCTAssertEqual(LiveRouterLatencySampler.arguments(router: "192.168.1.1"), ["-c", "1", "-W", "1000", "-n", "-q", "192.168.1.1"],
                       "One reply, at most a second's wait, numeric, summary only")
    }

    // MARK: - nettop parsing and app rates

    func testTheNettopParserReadsNamesWithDotsAndSkipsBadLines() {
        let csv = """
            time,,bytes_in,bytes_out,
            10:41:07.123456,Safari.501,1000,200,
            10:41:07.123456,com.apple.WebKit.Networking.1234,52000,8100,

            10:41:07.123456,bad line,
            10:41:07.123456,NoPid,10,10,
            10:41:07.123456,Mail.88,x,5,
            10:41:07.123456,mDNSResponder.330,0,0,
            """
        XCTAssertEqual(NettopParser.parse(csv), [
            NetworkAppCounter(pid: 501, name: "Safari", bytesIn: 1_000, bytesOut: 200),
            NetworkAppCounter(pid: 1_234, name: "com.apple.WebKit.Networking", bytesIn: 52_000, bytesOut: 8_100),
            NetworkAppCounter(pid: 330, name: "mDNSResponder", bytesIn: 0, bytesOut: 0)
        ], "The pid follows the last dot; the header, blank and malformed lines are skipped")
        XCTAssertEqual(NettopParser.parse(""), [])
    }

    func testAppRatesNeedTwoReadsAndDropResetsAndGaps() {
        func counter(_ pid: Int32, _ name: String, _ bytesIn: UInt64, _ bytesOut: UInt64) -> NetworkAppCounter {
            NetworkAppCounter(pid: pid, name: name, bytesIn: bytesIn, bytesOut: bytesOut)
        }
        var rates = NetworkAppRates(maximumGap: LiveNetworkAppsSampler.maximumGap)
        XCTAssertEqual(LiveNetworkAppsSampler.maximumGap, 10)
        XCTAssertNil(rates.rates(from: [counter(501, "Safari", 1_000, 200)], at: 100), "One snapshot has no rate yet")
        XCTAssertEqual(rates.rates(from: [counter(501, "Safari", 3_000, 700), counter(77, "Mail", 500, 0)], at: 102),
                       [Self.app(501, "Safari", 1_000, 250)], "Bytes moved ÷ seconds; a process first seen now has no rate yet")
        XCTAssertEqual(rates.rates(from: [counter(501, "Safari", 10, 10), counter(77, "Mail", 600, 50)], at: 103),
                       [Self.app(77, "Mail", 100, 50)], "A counter that went back is a reset: no rate")
        XCTAssertEqual(rates.rates(from: [counter(501, "Safari", 110, 60), counter(501, "Helper", 900, 900)], at: 104),
                       [Self.app(501, "Safari", 100, 50)], "Keyed by pid and name: a reused pid is a new process")
        XCTAssertNil(rates.rates(from: [counter(501, "Safari", 1_110, 1_060)], at: 120), "A gap above the maximum starts over")
        XCTAssertEqual(rates.rates(from: [counter(501, "Safari", 1_210, 1_160)], at: 121), [Self.app(501, "Safari", 100, 100)])
        XCTAssertNil(rates.rates(from: [counter(501, "Safari", 1_310, 1_260)], at: 121), "No time passed: no rate")
    }

    // MARK: - Live samplers (injected tools and a hand-driven tick)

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

    /// The tool's arguments and its next outputs, read from the sampler's own queue.
    private final class Tool {
        private let lock = NSLock()
        private var outputs: [Data?]
        private(set) var asked: [[String]] = []
        init(_ outputs: [Data?]) { self.outputs = outputs }
        func run(_ arguments: [String]) -> Data? {
            lock.lock(); defer { lock.unlock() }
            asked.append(arguments)
            return outputs.isEmpty ? nil : outputs.removeFirst()
        }
        var count: Int { lock.lock(); defer { lock.unlock() }; return asked.count }
    }

    func testTheLatencySamplerPingsTheRouterEachTickAndDeliversOnTheMainThread() {
        let ticker = Ticker()
        let tool = Tool([Data(Self.pingSuccess.utf8), nil, Data(Self.pingLost.utf8), Data(Self.pingSuccess.utf8)])
        let sampler = LiveRouterLatencySampler(ping: tool.run, clock: { 0 }, interval: 1, every: ticker.every)
        var windows: [RouterLatencyWindow] = [], onMain: [Bool] = []
        var arrived: XCTestExpectation?
        let deliver: (RouterLatencyWindow) -> Void = { windows.append($0); onMain.append(Thread.isMainThread); arrived?.fulfill() }
        arrived = expectation(description: "first ping, at once")
        sampler.start(router: "192.168.1.1", deliver: deliver)
        wait(for: [arrived!], timeout: 1)
        XCTAssertEqual(ticker.intervals, [1], "One ping per second")
        for n in 2...3 {
            arrived = expectation(description: "ping \(n)")
            ticker.fire()
            wait(for: [arrived!], timeout: 1)
        }
        XCTAssertEqual(tool.asked, Array(repeating: LiveRouterLatencySampler.arguments(router: "192.168.1.1"), count: 3))
        XCTAssertEqual(windows.map(\.count), [1, 2, 3])
        XCTAssertEqual(onMain, [true, true, true], "Delivered on the main thread")
        XCTAssertEqual(windows.last?.lossPercent ?? -1, 200.0 / 3, accuracy: 1e-9,
                       "No output (ping exits non-zero without a reply) and a loss summary both count as lost")
        XCTAssertEqual(windows.last?.latencyMs ?? -1, 2.662, accuracy: 1e-9)

        sampler.stop()
        XCTAssertEqual(ticker.cancels, 1, "Stopping cancels the tick")
        let none = expectation(description: "nothing after stop"); none.isInverted = true
        arrived = none
        ticker.fire()
        wait(for: [none], timeout: 0.3)
        XCTAssertEqual(tool.count, 3, "Stopped: no more pings")

        arrived = expectation(description: "restart")
        sampler.start(router: "192.168.1.1", deliver: deliver)
        wait(for: [arrived!], timeout: 1)
        XCTAssertEqual(windows.last?.count, 1, "Reopening starts a fresh window")
        sampler.stop()
    }

    func testTheLatencySamplerNeverPingsAnAddressThatIsNotIPv4() {
        let ticker = Ticker()
        let tool = Tool([Data(Self.pingSuccess.utf8)])
        let sampler = LiveRouterLatencySampler(ping: tool.run, clock: { 0 }, interval: 1, every: ticker.every)
        let none = expectation(description: "no delivery"); none.isInverted = true
        sampler.start(router: "10.0.0.1; rm -rf ~") { _ in none.fulfill() }
        ticker.fire()
        wait(for: [none], timeout: 0.3)
        XCTAssertEqual(tool.count, 0, "Nothing that is not a dotted quad reaches ping")
        XCTAssertEqual(ticker.intervals, [], "No tick is scheduled")
        sampler.stop()
    }

    static func nettop(_ rows: [(String, UInt64, UInt64)]) -> Data {
        Data((["time,,bytes_in,bytes_out,"] + rows.map { "10:41:07.123456,\($0.0),\($0.1),\($0.2)," }).joined(separator: "\n").utf8)
    }

    func testTheAppsSamplerDeliversRatesFromTheSecondSnapshotOnTheMainThread() {
        XCTAssertEqual(LiveNetworkAppsSampler.arguments, ["-P", "-x", "-J", "bytes_in,bytes_out", "-L", "1", "-t", "external"])
        let ticker = Ticker()
        let tool = Tool([Self.nettop([("Safari.501", 1_000, 200)]), Self.nettop([("Safari.501", 4_000, 1_200)]), nil])
        var times = [100.0, 101.0, 102.0, 103.0]
        let sampler = LiveNetworkAppsSampler(nettop: tool.run, clock: { times.isEmpty ? 200 : times.removeFirst() }, interval: 1, every: ticker.every)
        var delivered: [NetworkAppsSample] = [], onMain: [Bool] = []
        var arrived: XCTestExpectation?
        arrived = expectation(description: "rates after the second snapshot")
        sampler.start { delivered.append($0); onMain.append(Thread.isMainThread); arrived?.fulfill() }
        XCTAssertEqual(ticker.intervals, [1], "One snapshot per second")
        ticker.fire()
        wait(for: [arrived!], timeout: 1)
        XCTAssertEqual(delivered, [.rates([Self.app(501, "Safari", 3_000, 1_000)])], "The first snapshot alone delivers nothing")
        arrived = expectation(description: "nettop fails")
        ticker.fire()
        wait(for: [arrived!], timeout: 1)
        XCTAssertEqual(delivered.count, 2)
        XCTAssertEqual(delivered.last, .unavailable, "No output: could not be read")
        XCTAssertEqual(onMain, [true, true], "Delivered on the main thread")
        XCTAssertEqual(tool.asked, Array(repeating: LiveNetworkAppsSampler.arguments, count: 3))

        sampler.stop()
        XCTAssertEqual(ticker.cancels, 1, "Stopping cancels the tick")
        let none = expectation(description: "nothing after stop"); none.isInverted = true
        arrived = none
        ticker.fire()
        wait(for: [none], timeout: 0.3)
        XCTAssertEqual(tool.count, 3, "Stopped: nettop is not run again")
    }

    /// A tool whose first call blocks until released, so a second tick queues behind it.
    private final class SlowTool {
        private let lock = NSLock()
        private let gate = DispatchSemaphore(value: 0)
        /// Signalled when the first call has started.
        let entered = DispatchSemaphore(value: 0)
        private var calls = 0
        private let output: Data?
        init(_ output: Data?) { self.output = output }
        func run(_ arguments: [String]) -> Data? {
            lock.lock(); calls += 1; let first = calls == 1; lock.unlock()
            if first { entered.signal(); _ = gate.wait(timeout: .now() + 2) }
            return output
        }
        func release() { gate.signal() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return calls }
    }

    /// Lets the samplers' queues and the main queue settle without waiting for a delivery.
    private func settle(_ seconds: TimeInterval = 0.3) {
        let none = expectation(description: "settle"); none.isInverted = true
        wait(for: [none], timeout: seconds)
    }

    /// Codex r1 finding 1: a tick queued behind a slow ping never pings after the popover closes.
    func testTheLatencySamplerRunsNoQueuedPingAfterStop() {
        let ticker = Ticker()
        let tool = SlowTool(Data(Self.pingSuccess.utf8))
        let sampler = LiveRouterLatencySampler(ping: tool.run, clock: { 0 }, interval: 1, every: ticker.every)
        var delivered = 0
        sampler.start(router: "192.168.1.1") { _ in delivered += 1 }
        XCTAssertEqual(tool.entered.wait(timeout: .now() + 1), .success, "The first ping is running")
        ticker.fire()  // queued on the serial queue behind the slow ping
        sampler.stop()
        tool.release()
        settle()
        XCTAssertEqual(tool.count, 1, "Stopped: the queued tick never calls ping; only the one already running finished")
        XCTAssertEqual(delivered, 0, "The running ping's late result is dropped")
    }

    /// Codex r1 finding 1: a tick queued behind a slow nettop never runs it after the popover closes.
    func testTheAppsSamplerRunsNoQueuedNettopAfterStop() {
        let ticker = Ticker()
        let tool = SlowTool(Self.nettop([("Safari.501", 1_000, 200)]))
        let sampler = LiveNetworkAppsSampler(nettop: tool.run, clock: { 100 }, interval: 1, every: ticker.every)
        var delivered: [NetworkAppsSample] = []
        sampler.start { delivered.append($0) }
        XCTAssertEqual(tool.entered.wait(timeout: .now() + 1), .success, "The first snapshot is running")
        ticker.fire()  // queued on the serial queue behind the slow snapshot
        sampler.stop()
        tool.release()
        settle()
        XCTAssertEqual(tool.count, 1, "Stopped: the queued tick never runs nettop; only the one already running finished")
        XCTAssertEqual(delivered, [], "Nothing is delivered after stop")
    }

    /// Codex r1 finding 3: after rates were shown, a gap above the maximum (sleep) falls back
    /// to measuring until a new pair of snapshots gives fresh rates.
    func testTheAppsSamplerFallsBackToMeasuringAfterAGap() {
        let ticker = Ticker()
        let tool = Tool([Self.nettop([("Safari.501", 1_000, 200)]), Self.nettop([("Safari.501", 4_000, 1_200)]),
                         Self.nettop([("Safari.501", 5_000, 1_300)]), Self.nettop([("Safari.501", 6_000, 1_500)])])
        let gap = 101 + LiveNetworkAppsSampler.maximumGap + 9
        var times = [100.0, 101.0, gap, gap + 1]
        let sampler = LiveNetworkAppsSampler(nettop: tool.run, clock: { times.isEmpty ? 1_000 : times.removeFirst() }, interval: 1,
                                             every: ticker.every)
        var delivered: [NetworkAppsSample] = []
        var arrived: XCTestExpectation?
        sampler.start { delivered.append($0); arrived?.fulfill() }
        for n in 2...4 {
            let next = XCTestExpectation(description: "snapshot \(n)")
            arrived = next
            ticker.fire()
            // Waits without failing: a missing delivery shows in the assertion below.
            _ = XCTWaiter().wait(for: [next], timeout: 0.5)
            arrived = nil
        }
        XCTAssertEqual(tool.count, 4)
        XCTAssertEqual(delivered, [.rates([Self.app(501, "Safari", 3_000, 1_000)]), .measuring, .rates([Self.app(501, "Safari", 1_000, 200)])],
                       "Rates, then measuring after the gap (the old rates are not kept), then fresh rates from the next pair")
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
    private func full() -> NetworkPopoverContent {
        var c = NetworkPopoverContent()
        c.down = "2.5 MB/s"; c.up = "800 KB/s"
        c.chart = PopoverMirroredChart(up: [.init(minutesAgo: 2, percent: 40, segment: 0), .init(minutesAgo: 0, percent: 100, segment: 0)],
                                       down: [.init(minutesAgo: 1, percent: 30, segment: 0)], peak: 2_500_000)
        c.peak = "Last 5 minutes · peak 2.5 MB/s"
        c.interface = "Wi-Fi (en0)"; c.ip = "192.168.1.20"; c.since = "Since Haris opened ↓ 1.5 GB ↑ 250 MB"
        c.latency = "3.0 ms"; c.jitter = "0.3 ms"; c.loss = "0 %"
        c.apps = [App(name: "Safari", down: "3 KB/s", up: "1 KB/s", fraction: 1), App(name: "Mail", down: "1 KB/s", up: "0 B/s", fraction: 0.25),
                  App(name: "Music", down: "500 B/s", up: "500 B/s", fraction: 0.25)]
        return c
    }

    func testTheViewShowsEachPartInTheApprovedOrder() {
        let view = NetworkPopoverView(version: "1.2.0")
        let c = full()
        view.render(c)
        XCTAssertEqual(text(view, "network.popover.down.title"), "↓ Download")
        XCTAssertEqual(text(view, "network.popover.up.title"), "↑ Upload")
        XCTAssertEqual(text(view, "network.popover.down"), "2.5 MB/s")
        XCTAssertEqual(text(view, "network.popover.up"), "800 KB/s")
        let chart = find(view, "network.popover.chart") as? PopoverMirroredChartView
        XCTAssertEqual(chart?.chart, c.chart)
        XCTAssertEqual(chart?.minutes, NetworkPopoverContent.chartMinutes)
        XCTAssertEqual(text(view, "network.popover.chart.caption"), "Last 5 minutes · peak 2.5 MB/s")
        XCTAssertEqual(text(view, "network.popover.interface"), "Wi-Fi (en0)")
        XCTAssertEqual(text(view, "network.popover.ip"), "192.168.1.20")
        XCTAssertEqual(text(view, "network.popover.since"), "Since Haris opened ↓ 1.5 GB ↑ 250 MB")
        XCTAssertEqual(text(view, "network.popover.latency.title"), "Latency to router")
        XCTAssertEqual([text(view, "network.popover.latency"), text(view, "network.popover.jitter"), text(view, "network.popover.loss")],
                       ["3.0 ms", "0.3 ms", "0 %"])
        XCTAssertEqual(text(view, "network.popover.apps.title"), "Top network apps")
        XCTAssertEqual((0..<3).map { text(view, "network.popover.apps.\($0).name") }, ["Safari", "Mail", "Music"])
        XCTAssertEqual((0..<3).map { text(view, "network.popover.apps.\($0).value") }, ["↓ 3 KB/s ↑ 1 KB/s", "↓ 1 KB/s ↑ 0 B/s", "↓ 500 B/s ↑ 500 B/s"])
        XCTAssertEqual((0..<3).map { (find(view, "network.popover.apps.\($0).bar") as? PopoverParts.BarView)?.fraction }, [1, 0.25, 0.25],
                       "Each bar is scaled to the busiest app")
        XCTAssertNotNil((find(view, "network.popover.apps.0.icon") as? NSImageView)?.image, "A generic icon without the identity's own")
        XCTAssertEqual(text(view, "network.popover.version"), "Haris 1.2.0")
        let titles = ["open", "settings", "updates", "quit"].map { (find(view, "network.popover.action.\($0)") as? NSButton)?.title }
        XCTAssertEqual(titles, ["Open Overview", "Settings…", "Check for Updates…", "Quit Haris"])
        // Top to bottom: rates, chart, connection, latency, apps, actions, version.
        view.layoutSubtreeIfNeeded()
        let order = ["network.popover.down", "network.popover.chart", "network.popover.chart.caption", "network.popover.interface",
                     "network.popover.since", "network.popover.latency.title", "network.popover.latency", "network.popover.apps.title",
                     "network.popover.apps.0.name", "network.popover.apps.2.name", "network.popover.action.open", "network.popover.version"]
        let tops = order.compactMap { id in find(view, id).map { $0.convert($0.bounds, to: view).minY } }
        XCTAssertEqual(tops.count, order.count)
        XCTAssertEqual(tops, tops.sorted(), "Parts appear in the approved order")
    }

    func testDownloadsAreBlueAndUploadsPink() {
        let view = NetworkPopoverView(version: "1.2.0")
        view.render(full())
        for id in ["network.popover.down", "network.popover.down.title"] {
            XCTAssertEqual((find(view, id) as? NSTextField)?.textColor, .systemBlue, id)
        }
        for id in ["network.popover.up", "network.popover.up.title"] {
            XCTAssertEqual((find(view, id) as? NSTextField)?.textColor, .systemPink, id)
        }
        let chart = find(view, "network.popover.chart") as? PopoverMirroredChartView
        XCTAssertEqual(chart?.upColor, .systemBlue, "Downloads above the line, in the download colour")
        XCTAssertEqual(chart?.downColor, .systemPink, "Uploads below it, in the upload colour")
    }

    func testEmptyPartsAreHiddenOrSayWhy() {
        let view = NetworkPopoverView(version: "1.2.0")
        view.render(full())
        XCTAssertFalse(visible(find(view, "network.popover.latency.status")), "With values, no status line")
        XCTAssertFalse(visible(find(view, "network.popover.apps.status")))
        XCTAssertTrue(visible(find(view, "network.popover.latency")))
        var waiting = NetworkPopoverContent()
        waiting.down = "Measuring…"; waiting.up = "Measuring…"; waiting.peak = "Last 5 minutes"; waiting.interface = "Measuring…"
        waiting.latency = "–"; waiting.jitter = "–"; waiting.loss = "–"; waiting.latencyStatus = "No router"; waiting.appsStatus = "Measuring…"
        view.render(waiting)
        XCTAssertEqual(text(view, "network.popover.down"), "Measuring…")
        XCTAssertEqual(text(view, "network.popover.latency.status"), "No router")
        XCTAssertTrue(visible(find(view, "network.popover.latency.status")))
        XCTAssertFalse(visible(find(view, "network.popover.latency")), "The status line replaces the three values")
        XCTAssertEqual(text(view, "network.popover.apps.status"), "Measuring…")
        XCTAssertTrue(visible(find(view, "network.popover.apps.status")))
        XCTAssertFalse(visible(find(view, "network.popover.apps.0.name")), "No apps: no rows")
        XCTAssertFalse(visible(find(view, "network.popover.ip")), "No address line while waiting")
        XCTAssertFalse(visible(find(view, "network.popover.since")), "No totals line without a reading")
        var two = full(); two.apps = Array(two.apps.prefix(2))
        view.render(two)
        XCTAssertTrue(visible(find(view, "network.popover.apps.1.name")))
        XCTAssertFalse(visible(find(view, "network.popover.apps.2.name")), "Only the apps there are")
        XCTAssertTrue(visible(find(view, "network.popover.action.quit")), "The actions stay without a reading")
    }

    func testRowsDoTheirActionAndCloseThePopover() {
        let view = NetworkPopoverView(version: "1.2.0")
        let updates = UpdatesTests.FakeUpdates()
        var done: [String] = []
        view.actions = PopoverActions(openPage: { done.append("page \($0)") }, openSettings: { done.append("settings") },
                                      quit: { done.append("quit") }, updates: { updates })
        view.dismiss = { done.append("dismiss") }
        view.refreshUpdateRow()
        for id in ["open", "settings", "updates", "quit"] { (find(view, "network.popover.action.\(id)") as? NSButton)?.performClick(nil) }
        XCTAssertEqual(done, ["dismiss", "page overview", "dismiss", "settings", "dismiss", "dismiss", "quit"])
        XCTAssertEqual(updates.checks, 1)
        (find(view, "network.popover.summary") as? PopoverParts.ClickArea)?.click()
        XCTAssertEqual(done.suffix(2), ["dismiss", "page overview"], "The rates, chart, connection and lists open the Overview's network card")
        updates.updateFound = true
        view.refreshUpdateRow()
        XCTAssertEqual((find(view, "network.popover.action.updates") as? NSButton)?.title, "Update Available…")
    }

    // MARK: - Controller

    /// A settings owner with only the network unit set; it never touches real preferences.
    private final class UnitCommands: TopbarCommands {
        var snapshot: TopbarSnapshot
        init(network: NetworkUnit) {
            var schema = PreferencesSchema(); schema.networkUnit = network.rawValue
            snapshot = TopbarSnapshot(schema: schema, revision: 0, rates: [:])
        }
        func observe(_ receive: @escaping (UInt64, TopbarSnapshot) -> Void) -> UInt64? { 1 }
        func removeObserver(_ token: UInt64) {}
        func setVisible(_ category: String, visible: Bool, expectedRevision: UInt64) throws {}
        func setInterval(_ source: SourceID, requested: Double, expectedRevision: UInt64) throws {}
        func setTemperatureUnit(_ unit: TemperatureUnit, expectedRevision: UInt64) throws {}
        func setNetworkUnit(_ unit: NetworkUnit, expectedRevision: UInt64) throws {}
    }

    /// Records starts and stops; the test delivers windows by hand. Nothing is pinged.
    private final class FakeLatency: RouterLatencySampling {
        var starts: [String] = []
        var stops = 0
        private(set) var deliver: ((RouterLatencyWindow) -> Void)?
        /// The last deliver closure, kept after stop to check late deliveries are ignored.
        private(set) var last: ((RouterLatencyWindow) -> Void)?
        /// Every start's deliver closure, in order.
        private(set) var delivers: [(RouterLatencyWindow) -> Void] = []
        var running: Bool { deliver != nil }
        func start(router: String, deliver: @escaping (RouterLatencyWindow) -> Void) {
            starts.append(router); self.deliver = deliver; last = deliver; delivers.append(deliver)
        }
        func stop() { stops += 1; deliver = nil }
    }

    /// Records starts and stops; the test delivers rates by hand. nettop is never run.
    private final class FakeApps: NetworkAppsSampling {
        var starts = 0
        var stops = 0
        private(set) var deliver: ((NetworkAppsSample) -> Void)?
        private(set) var last: ((NetworkAppsSample) -> Void)?
        var running: Bool { deliver != nil }
        func start(deliver: @escaping (NetworkAppsSample) -> Void) { starts += 1; self.deliver = deliver; last = deliver }
        func stop() { stops += 1; deliver = nil }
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
        let latency = FakeLatency()
        let apps = FakeApps()
        var popover: NetworkPopoverController!
        init() {
            for source in sources { source.now = { [weak self] in self?.now ?? 0 } }
            popover = NetworkPopoverController(runtime: runtime, commands: { [unowned self] in self.commands }, latency: latency, apps: apps,
                                               version: "1.2.0")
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
        /// Opens the popover and finishes the traffic and interface reads.
        func open(interface: ModuleDetail = NetworkPopoverTests.interface()) {
            popover.attach()
            runtime.pulse()
            complete(.networkFast, NetworkPopoverTests.traffic())
            complete(.networkDetail, interface)
        }
        func view(_ id: String) -> NSView? {
            func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
            return all(popover.view).first { $0.accessibilityIdentifier() == id }
        }
        func text(_ id: String) -> String? { (view(id) as? NSTextField)?.stringValue }
    }

    func testOpenReadsTheTrafficAndTheInterfaceAndShowsThem() {
        let f = Fixture(); defer { f.shutdown() }
        f.popover.attach()
        f.runtime.pulse()
        XCTAssertGreaterThan(f.pending(.networkFast), 0, "The traffic is read")
        XCTAssertEqual(f.source(.networkFast).requests.last?.details, [.networkTraffic])
        XCTAssertEqual(f.text("network.popover.down"), "Measuring…", "Before the first reading")
        f.complete(.networkFast, Self.traffic())
        XCTAssertGreaterThan(f.pending(.networkDetail), 0, "Open: the interface detail is read, as for the open menu")
        f.complete(.networkDetail, Self.interface())
        XCTAssertEqual(f.text("network.popover.down"), Fmt.rate(50, unit: .bytes), "The live network.download-rate reading")
        XCTAssertEqual(f.text("network.popover.up"), Fmt.rate(50, unit: .bytes))
        XCTAssertEqual(f.text("network.popover.interface"), "Wi-Fi (en0)")
        XCTAssertEqual(f.text("network.popover.ip"), "192.168.1.20")
        XCTAssertEqual(f.text("network.popover.since"), "Since Haris opened ↓ \(Fmt.bytes(1_500_000_000)) ↑ \(Fmt.bytes(250_000_000))")
    }

    func testTheChartComesFromTheLiveHistoryAndTheUnitFromTheSettings() {
        let f = Fixture(); defer { f.shutdown() }
        f.commands = UnitCommands(network: .bits)
        f.open()
        let chart = f.view("network.popover.chart") as? PopoverMirroredChartView
        XCTAssertEqual(chart?.chart.peak, 50, "The network.download-rate and network.upload-rate readings the runtime keeps")
        XCTAssertEqual(chart?.chart.up.map(\.percent), [100])
        XCTAssertEqual(chart?.chart.down.map(\.percent), [100])
        XCTAssertEqual(chart?.chart.up.map(\.minutesAgo), [0], "Measured on the history's own clock")
        XCTAssertEqual(f.text("network.popover.down"), Fmt.rate(50, unit: .bits), "The owner chose bits")
        XCTAssertEqual(f.text("network.popover.down"), "400 b/s")
        XCTAssertEqual(f.text("network.popover.chart.caption"), "Last 5 minutes · peak 400 b/s")
    }

    func testPingsStartWithTheRouterAddressAndStopWhenItCloses() {
        let f = Fixture(); defer { f.shutdown() }
        f.popover.attach()
        XCTAssertEqual(f.latency.starts, [], "No router known yet: nothing is pinged")
        XCTAssertEqual(f.text("network.popover.latency.status"), "Measuring…")
        f.runtime.pulse()
        f.complete(.networkFast, Self.traffic())
        f.complete(.networkDetail, Self.interface(router: "192.168.1.1"))
        XCTAssertEqual(f.latency.starts, ["192.168.1.1"], "Only the router in the interface reading is pinged")
        XCTAssertTrue(f.latency.running)
        f.latency.deliver?(Self.window([2.7, 3.0, 3.3, 3.0]))
        XCTAssertEqual(f.text("network.popover.latency"), "3.0 ms")
        XCTAssertEqual(f.text("network.popover.jitter"), "0.3 ms")
        XCTAssertEqual(f.text("network.popover.loss"), "0 %")
        f.now += 1
        f.runtime.pulse()
        XCTAssertEqual(f.latency.starts.count, 1, "A new reading of the same router does not restart the pings")
        f.popover.detach()
        XCTAssertGreaterThanOrEqual(f.latency.stops, 1, "Closing stops the pings")
        XCTAssertFalse(f.latency.running)
        f.latency.last?(Self.window([9.0]))
        XCTAssertNotEqual(f.text("network.popover.latency"), "9.0 ms", "A late result after closing is ignored")
    }

    func testANewRouterRestartsThePingsAndNoRouterStopsThem() {
        let f = Fixture(); defer { f.shutdown() }
        f.open(interface: Self.interface(router: "10.0.0.1"))
        XCTAssertEqual(f.latency.starts, ["10.0.0.1"])
        let stops = f.latency.stops
        // Lets time pass second by second, finishing each traffic read as in real use, until the interface is read
        // again (its 10 s interval, below the 20 s staleness limit, so the held reading stays fresh); finishes that
        // read with `router`.
        func reread(router: String?, file: StaticString = #filePath, line: UInt = #line) {
            for _ in 0..<40 where f.pending(.networkDetail) == 0 {
                f.now += 1
                f.runtime.pulse()
                if f.pending(.networkFast) > 0 { f.complete(.networkFast, Self.traffic()) }
            }
            f.complete(.networkFast, Self.traffic())
            XCTAssertGreaterThan(f.pending(.networkDetail), 0, "The interface is read again while open", file: file, line: line)
            f.complete(.networkDetail, Self.interface(router: router))
        }
        reread(router: "10.0.0.2")
        XCTAssertEqual(f.latency.starts, ["10.0.0.1", "10.0.0.2"], "A new router address restarts the pings at the new router")
        XCTAssertEqual(f.latency.stops, stops + 1, "The old router's pings stop first")
        XCTAssertTrue(f.latency.running)
        reread(router: "10.0.0.2")
        XCTAssertEqual(f.latency.starts, ["10.0.0.1", "10.0.0.2"], "The same new router again does not restart them")
        XCTAssertEqual(f.latency.stops, stops + 1)
        reread(router: nil)
        XCTAssertEqual(f.latency.stops, stops + 2, "The router went away: the pings stop")
        XCTAssertFalse(f.latency.running)
        XCTAssertEqual(f.latency.starts.count, 2)
        XCTAssertEqual(f.text("network.popover.latency.status"), "No router")
    }

    func testNoRouterMeansNoPings() {
        let f = Fixture(); defer { f.shutdown() }
        f.open(interface: Self.interface(router: nil))
        XCTAssertEqual(f.latency.starts, [])
        XCTAssertEqual(f.text("network.popover.latency.status"), "No router")
        f.popover.detach()
        let g = Fixture(); defer { g.shutdown() }
        g.open(interface: Self.interface(router: "fe80::1"))
        XCTAssertEqual(g.latency.starts, [], "Only a dotted-quad IPv4 router is pinged")
        XCTAssertEqual(g.text("network.popover.latency.status"), "No router")
    }

    /// Lets time pass until the traffic is read again, which reads the interface too; finishes
    /// the traffic read only, leaving the interface read pending.
    private func rereadTraffic(_ f: Fixture, file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<20 where f.pending(.networkFast) == 0 { f.now += 30; f.runtime.pulse() }
        XCTAssertGreaterThan(f.pending(.networkFast), 0, "The traffic is read again while open", file: file, line: line)
        f.complete(.networkFast, Self.traffic())
    }

    /// Codex r1 finding 2: withdrawn interface readings (after sleep) stop the pings and clear
    /// their window; a fresh reading with the router starts them again in a fresh window.
    func testAWithdrawnInterfaceStopsThePingsUntilAFreshReading() {
        let f = Fixture(); defer { f.shutdown() }
        f.open(interface: Self.interface(router: "10.0.0.1"))
        XCTAssertEqual(f.latency.starts, ["10.0.0.1"])
        f.latency.deliver?(Self.window([2.7, 3.0, 3.3, 3.0]))
        XCTAssertEqual(f.text("network.popover.latency"), "3.0 ms")
        f.runtime.wake(epoch: 1)
        XCTAssertEqual(f.text("network.popover.interface"), "Measuring…", "The readings were withdrawn")
        XCTAssertFalse(f.latency.running, "No interface reading: the pings stop")
        XCTAssertEqual(f.text("network.popover.latency.status"), "Measuring…", "The latency part waits for the interface")
        XCTAssertFalse(visible(f.view("network.popover.latency")), "The old values are not shown")
        f.runtime.pulse()
        f.complete(.networkFast, Self.traffic())
        XCTAssertGreaterThan(f.pending(.networkDetail), 0, "The interface is read again")
        f.complete(.networkDetail, Self.interface(router: "10.0.0.1"))
        XCTAssertEqual(f.latency.starts, ["10.0.0.1", "10.0.0.1"], "A fresh reading with the router starts the pings again")
        XCTAssertTrue(f.latency.running)
        XCTAssertEqual(f.text("network.popover.latency.status"), "Measuring…", "A fresh window: no old values")
        XCTAssertFalse(visible(f.view("network.popover.latency")))
    }

    /// A late window from a stopped run is dropped even when the same router is pinged again.
    func testAStoppedRunsLateWindowIsIgnoredWhenTheSameRouterIsPingedAgain() {
        let f = Fixture(); defer { f.shutdown() }
        f.open(interface: Self.interface(router: "10.0.0.1"))
        XCTAssertEqual(f.latency.starts, ["10.0.0.1"])
        f.runtime.wake(epoch: 1)
        XCTAssertFalse(f.latency.running, "No interface reading: the pings stop")
        f.runtime.pulse()
        f.complete(.networkFast, Self.traffic())
        XCTAssertGreaterThan(f.pending(.networkDetail), 0, "The interface is read again")
        f.complete(.networkDetail, Self.interface(router: "10.0.0.1"))
        XCTAssertEqual(f.latency.starts, ["10.0.0.1", "10.0.0.1"], "The same router is pinged again")
        XCTAssertEqual(f.latency.delivers.count, 2)
        f.latency.delivers[0](Self.window([9.0]))
        XCTAssertEqual(f.text("network.popover.latency"), "–", "The stopped run's late window is ignored")
        XCTAssertEqual(f.text("network.popover.latency.status"), "Measuring…")
        f.latency.delivers[1](Self.window([3.0]))
        XCTAssertEqual(f.text("network.popover.latency"), "3.0 ms", "The current run's window shows")
    }

    /// Codex r1 finding 2: a failed interface read stops the pings and says so.
    func testAFailedInterfaceReadStopsThePings() {
        let f = Fixture(); defer { f.shutdown() }
        f.open(interface: Self.interface(router: "10.0.0.1"))
        XCTAssertEqual(f.latency.starts, ["10.0.0.1"])
        f.latency.deliver?(Self.window([2.7, 3.0, 3.3, 3.0]))
        rereadTraffic(f)
        XCTAssertGreaterThan(f.pending(.networkDetail), 0, "The interface is read again")
        f.complete(.networkDetail, nil)
        XCTAssertEqual(f.text("network.popover.interface"), "Not available")
        XCTAssertFalse(f.latency.running, "A failed interface read: the pings stop")
        XCTAssertEqual(f.text("network.popover.latency.status"), "Not available")
        XCTAssertFalse(visible(f.view("network.popover.latency")), "The old values are not shown")
        f.latency.last?(Self.window([9.0]))
        XCTAssertNotEqual(f.text("network.popover.latency"), "9.0 ms", "A late result of the stopped pings is ignored")
    }

    /// Codex r1 finding 2: an old interface reading stops the pings.
    func testAnOldInterfaceReadingStopsThePings() {
        let f = Fixture(); defer { f.shutdown() }
        f.open(interface: Self.interface(router: "10.0.0.1"))
        XCTAssertEqual(f.latency.starts, ["10.0.0.1"])
        f.latency.deliver?(Self.window([2.7, 3.0, 3.3, 3.0]))
        // Time passes and the traffic is read again, but the interface read does not finish.
        f.now += 120
        f.runtime.pulse()
        rereadTraffic(f)
        XCTAssertEqual(f.text("network.popover.down"), Fmt.rate(50, unit: .bytes), "The traffic is live")
        XCTAssertEqual(f.text("network.popover.interface"), "Wi-Fi (en0) · out of date", "The connection line says the reading is old")
        XCTAssertFalse(f.text("network.popover.chart.caption")?.contains("out of date") ?? true, "The live traffic's caption is not marked")
        XCTAssertFalse(f.latency.running, "An old interface reading: the pings stop")
        XCTAssertNotNil(f.text("network.popover.latency.status").flatMap { $0.isEmpty ? nil : $0 }, "The latency part shows its status")
        XCTAssertEqual(f.text("network.popover.latency.status"), "Out of date", "The latency part says the interface reading is old")
        XCTAssertFalse(visible(f.view("network.popover.latency")), "The old values are not shown")
    }

    /// Codex r1 finding 3: when the sampler falls back to measuring, the rows go.
    func testTheAppsListClearsItsRowsWhenMeasuringAgain() {
        let f = Fixture(); defer { f.shutdown() }
        f.popover.attach()
        f.apps.deliver?(.rates([Self.app(501, "Safari", 3_000, 1_000)]))
        XCTAssertTrue(visible(f.view("network.popover.apps.0.name")))
        f.apps.deliver?(.measuring)
        XCTAssertFalse(visible(f.view("network.popover.apps.0.name")), "The old rates are not kept")
        XCTAssertEqual(f.text("network.popover.apps.status"), "Measuring…")
        XCTAssertTrue(visible(f.view("network.popover.apps.status")))
    }

    func testTheAppsListRunsOnlyWhileOpen() {
        let f = Fixture(); defer { f.shutdown() }
        f.popover.attach()
        XCTAssertEqual(f.apps.starts, 1, "Opening starts nettop")
        XCTAssertEqual(f.text("network.popover.apps.status"), "Measuring…")
        f.apps.deliver?(.rates([Self.app(501, "Safari", 3_000, 1_000), Self.app(77, "Mail", 1_000, 0)]))
        XCTAssertEqual(f.text("network.popover.apps.0.name"), "Safari")
        XCTAssertEqual(f.text("network.popover.apps.0.value"), "↓ \(Fmt.rate(3_000, unit: .bytes)) ↑ \(Fmt.rate(1_000, unit: .bytes))")
        XCTAssertEqual(f.text("network.popover.apps.1.name"), "Mail")
        f.apps.deliver?(.unavailable)
        XCTAssertEqual(f.text("network.popover.apps.status"), "Not available", "nettop could not be read")
        f.popover.detach()
        XCTAssertEqual(f.apps.stops, 1, "Closing stops nettop")
        XCTAssertFalse(f.apps.running)
        f.apps.last?(.rates([Self.app(9, "Late", 9_000, 9_000)]))
        XCTAssertNotEqual(f.text("network.popover.apps.0.name"), "Late", "A late snapshot after closing is ignored")
        f.popover.attach()
        XCTAssertEqual(f.apps.starts, 2, "Reopening starts it again")
        XCTAssertEqual(f.text("network.popover.apps.status"), "Measuring…", "Reopening waits for fresh rates")
    }

    func testReadingsStopWhenItClosesAndNoSubscriptionIsLeftBehind() {
        let f = Fixture(); defer { f.shutdown() }
        for open in 1...3 {
            f.open()
            XCTAssertEqual(f.pulsesStarted, open, "The popover is the only subscriber, so opening starts the runtime's pulse")
            XCTAssertTrue(f.apps.running, "nettop runs while open")
            XCTAssertTrue(f.latency.running, "The router is pinged while open")
            f.popover.detach()
            XCTAssertEqual(f.pulsesStopped, open, "Closing leaves no subscription behind, so the pulse stops")
            XCTAssertFalse(f.apps.running, "Closed: nettop stops")
            XCTAssertFalse(f.latency.running, "Closed: the pings stop")
            let before = (f.source(.networkFast).requests.count, f.source(.networkDetail).requests.count)
            f.now += 600
            f.runtime.pulse()
            XCTAssertEqual(before.0, f.source(.networkFast).requests.count, "Closed: no more traffic reads for the popover")
            XCTAssertEqual(before.1, f.source(.networkDetail).requests.count, "Closed: no more interface reads")
        }
    }

    private final class CountingUpdates: AppUpdates {
        var automaticallyChecks = true, canCheck = true, updateFound = false
        var live: Set<UInt64> = [], next: UInt64 = 0
        func checkNow() {}
        func observe(_ changed: @escaping () -> Void) -> UInt64 { next += 1; live.insert(next); return next }
        func removeObserver(_ token: UInt64) { live.remove(token) }
    }

    func testClosingStopsFollowingTheUpdater() {
        let f = Fixture(); defer { f.shutdown() }
        let updates = CountingUpdates()
        f.popover.view.actions.updates = { updates }
        f.popover.attach()
        XCTAssertEqual(updates.live.count, 1)
        f.popover.attach()
        XCTAssertEqual(updates.live.count, 1, "Reopening never adds a second observer")
        XCTAssertEqual(f.apps.starts - f.apps.stops, 1, "Reopening never leaves a second nettop running")
        f.popover.detach()
        XCTAssertEqual(updates.live, [], "Closing removes the observer")
    }

    func testALeftClickOnTheNetworkItemOpensThePopoverAndARightClickTheMenu() {
        let f = Fixture(); defer { f.shutdown() }
        var shown: [NSView] = [], menus: [NSMenu] = []
        var ui = ModuleControllerUI(configure: { _, _, _ in }, setVisible: { _ in }, apply: { _, _ in })
        ui.popover = StatusPopoverHost(show: { shown.append($0) }, close: {}, showMenu: { menus.append($0) })
        let item = ModuleController(module: NetworkModule(driver: f.runtime), runtime: f.runtime, ui: ui, popover: f.popover)
        defer { item.shutdown() }
        item.statusClicked(rightClick: false)
        XCTAssertTrue(shown.last === f.popover.view)
        f.runtime.pulse()
        XCTAssertGreaterThan(f.pending(.networkFast), 0, "Opening starts the popover's network reading")
        f.complete(.networkFast, Self.traffic())
        f.complete(.networkDetail, Self.interface())
        XCTAssertEqual(f.text("network.popover.interface"), "Wi-Fi (en0)", "The drawn popover, not the text menu")
        item.statusClicked(rightClick: true)
        XCTAssertEqual(menus.count, 1, "A right-click still opens the menu")
        XCTAssertFalse(item.isPopoverShown)
    }
}

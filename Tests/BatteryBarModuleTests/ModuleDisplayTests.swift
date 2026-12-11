import XCTest
import Foundation
import AppKit
@testable import BatteryBar
import BatteryBarCore
import BatteryBarPlatform

// Prospective T020 contracts. Every value is synthetic; no app launch/native factory.
// A valid fixture's ! is intentional: setup has closed, literal, prevalidated inputs.
private let captureWall = Date(timeIntervalSince1970: 3600)
private func finite(_ value: Double) -> FiniteNumber { FiniteNumber(value)! }
private func check<T: Equatable>(_ actual: T, _ expected: T, _ id: String,
                                file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertEqual(actual, expected, id, file: file, line: line)
}
private func assertReached(_ id: String, reached: Bool, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertTrue(reached, "Not reached: " + id, file: file, line: line)
}
private func metric(_ name: String, _ value: Double, at: Double = 10) -> MetricSample {
    let unit: MetricUnit = name.contains("rate") ? .bytesPerSecond : name == "memory.used" || name == "memory.total" || name == "disk.used" ? .bytes : name == "sensors.temperature" ? .celsius : name == "sensors.fan-speed" || name == "battery.cycles" ? .count : .percent
    return MetricSample(id: MetricCatalog.standard.resolve(name)!, unit: unit,
                        state: .available(finite(value)),
                        capturedAt: at, displayTime: captureWall)!
}
private func frame(_ source: SourceID, _ kind: DetailKind? = nil, _ payload: ModuleDetail? = nil,
                   metrics: [(String, Double)] = [], state: DetailState<ModuleDetail>? = nil,
                   at: Double = 10, id: UInt64 = 1) -> MonitoringDelivery {
    let details = kind.map { [DetailSample(kind: $0, state: state ?? .available(payload!), capturedAt: at,
                                          displayTime: captureWall, completeness: .complete)!] } ?? []
    return MonitoringDelivery(source: source, acquisitionID: id, generation: 0,
                              samples: metrics.map { metric($0.0, $0.1, at: at) }, details: details)!
}
private func cpuPayload(verified: Bool = true, zero: Bool = false) -> ModuleDetail {
    .cpu(CPUDetail(userPercent: finite(zero ? 0 : 12.25), systemPercent: finite(zero ? 0 : 7.75),
        idlePercent: finite(zero ? 100 : 80), loadAverages: [finite(0), finite(2.125), finite(10.5)],
        topologyVerified: verified,
        levels: [CPULevel(name: "P\t\n\u{202E}", cpuIndices: [0,1], busyPercent: finite(33.35))!,
                 CPULevel(name: "E", cpuIndices: [2,3,4,5], busyPercent: finite(0))!])!)
}
private func gpuPayload(device: Double = 12.99) -> ModuleDetail {
    .gpu(GPUDetail(model: "Fixture\t\n\u{202E} GPU", cores: 8, devicePercent: finite(device),
                   rendererPercent: finite(99.99), tilerPercent: finite(0), memoryBytes: 1_073_741_824)!)
}
private func ramPayload(small: Bool = false, pressure: Int32 = 2) -> ModuleDetail {
    let mb: UInt64 = 1_048_576
    return .memory(MemoryDetail(total: small ? 100*mb : 8_589_934_592,
        app: small ? 40*mb : 2_147_483_648, wired: small ? 20*mb : 1_073_741_824,
        compressed: small ? 10*mb : 1_073_741_824, cached: small ? 5*mb : 2_147_483_648,
        used: small ? 70*mb : 4_294_967_296,
        swap: MemorySwap(used: 0, total: 0)!, pressureLevel: pressure, freePercent: finite(25))!)
}
private func sensorsPayload(zero: Bool = false, hid: HIDCapability = .available) -> ModuleDetail {
    .sensors(SensorsDetail(hidCapability: hid, cpuMaximum: hid == .available ? finite(zero ? 0 : 65.25) : nil,
        cpuAverage: hid == .available ? finite(60) : nil, ssd: finite(40.5), battery: finite(30),
        fans: [FanRecord(rpm: finite(0), maximum: finite(6000))!, FanRecord(rpm: finite(2345.5), maximum: nil)!])!)
}
private func health(_ condition: String = "Good", cap: String = "100%", cycles: UInt32 = 4,
                    source: CapacitySource = .macOS) -> ModuleDetail {
    .batteryHealth(BatteryHealthDetail(presence: .present, cycles: cycles, rawCondition: condition,
                                      rawMaximumCapacity: cap, capacitySource: source)!)
}
private func charge(_ presence: BatteryPresence = .present, charging: Bool? = true) -> ModuleDetail {
    .batteryCharge(BatteryChargeDetail(presence: presence, chargePercent: presence == .present ? finite(50) : nil,
                                      charging: charging)!)
}
private func traffic(zero: Bool = false) -> ModuleDetail {
    .networkTraffic(NetworkTrafficDetail(downRate: finite(zero ? 0 : 1500), upRate: finite(zero ? 0 : 1_200_000),
        totalIn: 1_000_000, totalOut: 2_000_000, coverage: .complete)!)
}
private func interface() -> ModuleDetail {
    .networkInterface(NetworkInterfaceDetail(bsdName: "en0\t", displayName: "Wi\n-Fi\u{202E}", ipv4: "192.0.2.1")!)
}
private func processes() -> ModuleDetail {
    .processes(ProcessDetail(records: [
        ProcessRecord(rawExecutableName: "\t\n\u{202E}  Synthetic process name ABCDEFGHIJKLMNOPQRSTUVWXYZ  ", cpuPercent: finite(150))!,
        ProcessRecord(rawExecutableName: "Idle", cpuPercent: finite(0))!])!)
}

private final class SpyDriver: ModuleDriving {
    var frames: [MonitoringDelivery] = []
    var calls: [String] = []
    func read(category: ModuleCategory, force: Bool) -> [MonitoringDelivery] {
        calls.append("read:\(category.rawValue):\(force)"); return frames
    }
    func menuOpen(category: ModuleCategory) -> [MonitoringDelivery] {
        calls.append("open:\(category.rawValue)"); return frames
    }
}

final class ModuleDisplayTests: XCTestCase {
    private func snapshot(_ actual: ModuleSnapshot, symbol: String, bar: String, rows: [String],
                          lines: [String]? = nil, _ id: String, file: StaticString = #filePath, line: UInt = #line) {
        check(actual.symbolName, symbol, id + ".symbol", file: file, line: line)
        check(actual.barText, bar, id + ".barText", file: file, line: line)
        check(actual.barLines, lines ?? [bar], id + ".barLines", file: file, line: line)
        check(actual.menuRows, rows, id + ".wholeRows", file: file, line: line)
    }
    private func battery(_ driver: SpyDriver = SpyDriver(), dates: ((Date) -> Void)? = nil) -> BatteryModule {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0); formatter.dateFormat = "HH:mm 'UTC'"
        return BatteryModule(driver: driver, formatUpdated: { date in dates?(date); return formatter.string(from: date) })
    }
    /// B9 US4: the capacity row is "Maximum Capacity" unless the figure is Haris's own estimate, which keeps its line.
    private func batteryRows(condition: String = "Normal", cap: String = "100%", cycles: String = "4",
                             soc: String = "50%  (charging)", estimate: Bool = false) -> [String] {
        ["Battery:", "State of Charge\t" + soc, "Cycle Count\t" + cycles, "Condition\t" + condition]
            + (estimate ? ["Raw capacity estimate\t" + cap, "Read from macOS once a day. Not Apple's official health figure."]
                        : ["Maximum Capacity\t" + cap])
            + ["Updated\t01:00 UTC"]
    }
    func testConstructorsAndPureRenderPerformZeroDriverOrNativeAcquisition() {
        let spy = SpyDriver()
        let modules: [any Module] = [CPUModule(driver: spy), GPUModule(driver: spy), RAMModule(driver: spy),
            DiskModule(driver: spy), NetworkModule(driver: spy), SensorsModule(driver: spy), battery(spy)]
        check(spy.calls, [], "DP01.init.zero-driver")
        _ = CPUModule(driver: spy).render([frame(.cpuFast,.cpu,cpuPayload())])
        _ = GPUModule(driver: spy).render([frame(.gpuFast,.gpu,gpuPayload())])
        _ = RAMModule(driver: spy).render([frame(.memoryFast,.memory,ramPayload())])
        _ = DiskModule(driver: spy).render([frame(.diskCapacity,.diskCapacity,.diskCapacity(DiskCapacityDetail(used: 50,total: 100,free: 50)!))])
        _ = NetworkModule(driver: spy).render([frame(.networkFast,.networkTraffic,traffic())])
        _ = SensorsModule(driver: spy).render([frame(.sensors,.sensors,sensorsPayload())])
        _ = battery(spy).render([frame(.batteryCharge,.batteryCharge,charge())])
        check(spy.calls, [], "DP01.render.zero-driver")
        check(modules.map(\.title), ["CPU","GPU","RAM","Disk","Network","Sensors","Battery"], "DP01.titles")
        check(modules.map(\.symbolName), ["cpu","display","memorychip","internaldrive","arrow.up.arrow.down","thermometer.medium","battery.100percent"], "DP01.symbols")
        check(modules.map(\.interval), [2,2,2,2,1,5,30], "DP01.intervals")
        let contracts = modules.map { module -> [String] in
            switch module.widget {
            case .labeled(let label, let template): return ["labeled",label,template]
            case .stacked(let template): return ["stacked",template]
            case .labeledColumns(let columns): return ["columns"] + columns.flatMap { [$0.label,$0.template] }
            case .glyph: return ["glyph"]
            }
        }
        check(contracts, [["labeled","CPU","100%"],["labeled","GPU","100%"],["labeled","RAM","100%"],
            ["labeled","SSD","100%"],["stacked","↓ 888.8 MB/s"],["labeled","TMP","-100°C"],
            ["glyph"]], "DP01.widget-template-contracts")
    }
    func testRefreshAndMenuForwardExactCategoryAndForceOnlyOnce() {
        let s=SpyDriver()
        let modules: [any Module] = [CPUModule(driver:s),GPUModule(driver:s),RAMModule(driver:s),DiskModule(driver:s),NetworkModule(driver:s),SensorsModule(driver:s),battery(s)]
        for module in modules { _ = module.refresh(force:false); _ = module.refresh(force:true); _ = module.menuWillOpen() }
        check(s.calls, ["read:cpu:false","read:cpu:true","open:cpu","read:gpu:false","read:gpu:true",
            "read:ram:false","read:ram:true","read:disk:false","read:disk:true","read:network:false","read:network:true","open:network",
            "read:sensors:false","read:sensors:true","read:battery:false","read:battery:true"], "DP01.driver-forwarding")
    }
    func testCPUVerifiedWholeGoldenAndUnverifiedOmission() {
        let p=frame(.processDetail,.processes,processes(),id:2)
        let base=["CPU:","Total\t20.0%","User\t12.2%","System\t7.8%","Idle\t80.0%"]
        let end=["Load average\t0.00  2.12  10.50","-","Top processes:","Synthetic process name ABCD…\t150.0%","Idle\t0.0%"]
        snapshot(CPUModule(driver:SpyDriver()).render([frame(.cpuFast,.cpu,cpuPayload()),p]), symbol:"cpu",bar:"20%",
            rows:base+["P cores (2)\t33.4%","E cores (4)\t0.0%"]+end,"DP01.cpu.verified")
        snapshot(CPUModule(driver:SpyDriver()).render([frame(.cpuFast,.cpu,cpuPayload(verified:false)),p]),symbol:"cpu",bar:"20%",
            rows:base+end,"DP01.cpu.unverified")
    }
    func testGPUFractionTruncationModelAndRendererTilerWholeGolden() {
        snapshot(GPUModule(driver:SpyDriver()).render([frame(.gpuFast,.gpu,gpuPayload())]),symbol:"display",bar:"12%",
            rows:["GPU:","Model\tFixture GPU (8-core)","Utilization\t12%","Renderer\t99%","Tiler\t0%","Memory in use\t1 GB"],"DP01.gpu")
    }
    func testRAMGBAndMBAndZeroSwapWholeGoldens() {
        snapshot(RAMModule(driver:SpyDriver()).render([frame(.memoryFast,.memory,ramPayload())]),symbol:"memorychip",bar:"50%",
            rows:["Memory:","Used\t50%","Used / Total\t4 GB of 8 GB","App memory\t2 GB","Wired\t1 GB","Compressed\t1 GB","Cached files\t2 GB","Swap used\t0 MB","Memory pressure\tWarning (25% free)"],"DP01.ram.gb")
        snapshot(RAMModule(driver:SpyDriver()).render([frame(.memoryFast,.memory,ramPayload(small:true,pressure:7))]),symbol:"memorychip",bar:"70%",
            rows:["Memory:","Used\t70%","Used / Total\t70 MB of 100 MB","App memory\t40 MB","Wired\t20 MB","Compressed\t10 MB","Cached files\t5 MB","Swap used\t0 MB","Memory pressure\tLevel 7 (25% free)"],"DP01.ram.mb")
        let p=ModuleDetail.memory(MemoryDetail(total:100,app:80,wired:20,compressed:10,cached:0,used:110,swap:nil,pressureLevel:4,freePercent:nil)!)
        snapshot(RAMModule(driver:SpyDriver()).render([frame(.memoryFast,.memory,p)]),symbol:"memorychip",bar:"100%",
            rows:["Memory:","Used\t100%","Used / Total\t0 MB of 0 MB","App memory\t0 MB","Wired\t0 MB","Compressed\t0 MB","Cached files\tZero KB","Memory pressure\tCritical"],"DP01.ram.clamped")
    }
    func testDiskCapacityAndRatesWholeGolden() {
        let frames=[frame(.diskCapacity,.diskCapacity,.diskCapacity(DiskCapacityDetail(used:250_000_000_000,total:500_000_000_000,free:250_000_000_000)!)),
            frame(.diskFast,metrics:[("disk.read-rate",0),("disk.write-rate",1_250_000)],id:2)]
        snapshot(DiskModule(driver:SpyDriver()).render(frames),symbol:"internaldrive",bar:"50%",
            rows:["Startup disk:","Used\t50%","Used / Total\t250 GB of 500 GB","Free\t250 GB","-","Activity:","Read\t0 B/s","Write\t1.2 MB/s"],"DP01.disk")
    }
    func testNetworkInterfaceIPAndSessionTotalsWholeGolden() {
        snapshot(NetworkModule(driver:SpyDriver()).render([frame(.networkFast,.networkTraffic,traffic()),frame(.networkDetail,.networkInterface,interface(),id:2)]),
            symbol:"arrow.up.arrow.down",bar:"↓ 1 KB/s ↑ 1.2 MB/s",rows:["Network:","Interface\tWi-Fi (en0)","Local IP\t192.0.2.1","-","Download\t1 KB/s","Upload\t1.2 MB/s","Total in (since launch)\t1 MB","Total out (since launch)\t2 MB"],lines:["↓ 1 KB/s","↑ 1.2 MB/s"],"DP01.network")
    }
    func testSensorGroupsAndFanRowsWholeGolden() {
        snapshot(SensorsModule(driver:SpyDriver()).render([frame(.sensors,.sensors,sensorsPayload())]),symbol:"thermometer.medium",bar:"65°C",
            rows:["Temperature:","CPU (max)\t65 °C","CPU (average)\t60 °C","SSD\t41 °C","Battery\t30 °C","-","Fans:","Fan 1\t0 / 6000 RPM","Fan 2\t2346 RPM"],"DP01.sensors")
    }
    func testBatteryRawCAPCyclesChargeConditionAndAcceptedWallWholeGoldens() {
        var dates:[Date]=[];let module=battery(dates:{dates.append($0)})
        let q=frame(.batteryCharge,.batteryCharge,charge())
        let h=frame(.batteryHealth,.batteryHealth,health("Good\t\n\u{202E}",cap:"9x%\t\n"),metrics:[("battery.cycles",4),("battery.health",0)],id:2)
        snapshot(module.render([q,h]),symbol:"battery.100percent",bar:"Charge 50% · Health – · 4 cycles",rows:batteryRows(cap:"–"),"DP01.battery.raw")
        _ = module.render([q,h]);check(dates,[captureWall,captureWall],"DP02.battery.accepted-time-not-render-now")
        for (raw,shown) in [("Good","Normal"),("Fair","Service Recommended"),("Poor","Service Battery"),("Check Battery","Service Battery"),("Unknown","Unknown")] {
            snapshot(battery().render([q,frame(.batteryHealth,.batteryHealth,health(raw),id:2)]),symbol:"battery.100percent",bar:"Charge 50% · Health 100% · 4 cycles",
                rows:batteryRows(condition:shown),"DP01.battery.condition.\(raw)")
        }
        let unknown=frame(.batteryCharge,.batteryCharge,charge(charging:nil))
        snapshot(battery().render([unknown,frame(.batteryHealth,.batteryHealth,health(),id:2)]),symbol:"battery.100percent",bar:"Charge 50% · Health 100% · 4 cycles",
            rows:batteryRows(soc:"50%"),"DP02.battery.unknown-charging")
    }
    func testTheMenuNamesTheCapacityByItsSource() {
        let q = frame(.batteryCharge, .batteryCharge, charge())
        snapshot(battery().render([q, frame(.batteryHealth, .batteryHealth, health(source: .estimate), id: 2)]), symbol: "battery.100percent",
                 bar: "Charge 50% · Health 100% · 4 cycles", rows: batteryRows(estimate: true), "DP01.battery.estimate")
        snapshot(battery().render([q, frame(.batteryHealth, .batteryHealth, health(), id: 2)]), symbol: "battery.100percent",
                 bar: "Charge 50% · Health 100% · 4 cycles", rows: batteryRows(), "DP01.battery.macOS")
    }
    func testMeasuringAndUnavailableWholeSnapshotsAllSeven() {
        for (state,label) in [(DetailState<ModuleDetail>.measuring,"measuring…"),(.unavailable(.failed),"unavailable")] {
            let missing = label == "measuring…" ? "…" : "–"
            snapshot(CPUModule(driver:SpyDriver()).render([frame(.cpuFast,.cpu,state:state)]),symbol:"cpu",bar:"–",rows:["CPU:","Total\t"+label],"DP02.cpu.\(label)")
            snapshot(GPUModule(driver:SpyDriver()).render([frame(.gpuFast,.gpu,state:state)]),symbol:"display",bar:"–",rows:["GPU:","Status\t"+label],"DP02.gpu.\(label)")
            snapshot(RAMModule(driver:SpyDriver()).render([frame(.memoryFast,.memory,state:state)]),symbol:"memorychip",bar:"–",rows:["Memory:","Status\t"+label],"DP02.ram.\(label)")
            let rates=["disk.read-rate","disk.write-rate"].map { name in MetricSample(id:MetricCatalog.standard.resolve(name)!,unit:.bytesPerSecond,state:label == "measuring…" ? .measuring:.unavailable(.failed),capturedAt:10,displayTime:captureWall)! }
            let disk=MonitoringDelivery(source:.diskFast,acquisitionID:2,generation:0,samples:rates,details:[])!
            snapshot(DiskModule(driver:SpyDriver()).render([frame(.diskCapacity,.diskCapacity,state:state),disk]),symbol:"internaldrive",bar:"–",rows:["Startup disk:","Capacity\t"+label,"-","Activity:","Read\t"+label,"Write\t"+label],"DP02.disk.\(label)")
            snapshot(NetworkModule(driver:SpyDriver()).render([frame(.networkFast,.networkTraffic,state:state),frame(.networkDetail,.networkInterface,state:state,id:2)]),symbol:"arrow.up.arrow.down",bar:"↓ – ↑ –",rows:["Network:","Interface\t"+label,"-","Download\t"+label,"Upload\t"+label,"Total in (since launch)\t–","Total out (since launch)\t–"],lines:["↓ –","↑ –"],"DP02.network.\(label)")
            snapshot(SensorsModule(driver:SpyDriver()).render([frame(.sensors,.sensors,state:state)]),symbol:"thermometer.medium",bar:"–",rows:["Temperature:","Sensors\t"+label],"DP02.sensors.\(label)")
            snapshot(battery().render([frame(.batteryCharge,.batteryCharge,state:state),frame(.batteryHealth,.batteryHealth,state:state,id:2)]),symbol:"battery.100percent",bar:"Charge –",rows:batteryRows(condition:missing,cap:missing,cycles:missing,soc:"–"),"DP02.battery.\(label)")
        }
    }
    func testStaleRetainsValueAndMarksStatusWholeSnapshotsAllSeven() {
        // Complete literals are repeated deliberately: expectations do not render themselves.
        snapshot(CPUModule(driver:SpyDriver()).render([frame(.cpuFast,.cpu,state:.stale(cpuPayload(verified:false)))]),symbol:"cpu",bar:"20%",rows:["CPU:","Total\t20.0%","User\t12.2%","System\t7.8%","Idle\t80.0%","Load average\t0.00  2.12  10.50","Status\tstale"],"DP02.cpu.stale")
        snapshot(GPUModule(driver:SpyDriver()).render([frame(.gpuFast,.gpu,state:.stale(gpuPayload()))]),symbol:"display",bar:"12%",rows:["GPU:","Model\tFixture GPU (8-core)","Utilization\t12%","Renderer\t99%","Tiler\t0%","Memory in use\t1 GB","Status\tstale"],"DP02.gpu.stale")
        snapshot(RAMModule(driver:SpyDriver()).render([frame(.memoryFast,.memory,state:.stale(ramPayload()))]),symbol:"memorychip",bar:"50%",rows:["Memory:","Used\t50%","Used / Total\t4 GB of 8 GB","App memory\t2 GB","Wired\t1 GB","Compressed\t1 GB","Cached files\t2 GB","Swap used\t0 MB","Memory pressure\tWarning (25% free)","Status\tstale"],"DP02.ram.stale")
        let disk=frame(.diskCapacity,.diskCapacity,state:.stale(.diskCapacity(DiskCapacityDetail(used:50,total:100,free:50)!)))
        let rates=MonitoringDelivery(source:.diskFast,acquisitionID:2,generation:0,samples:["disk.read-rate","disk.write-rate"].map { MetricSample(id:MetricCatalog.standard.resolve($0)!,unit:.bytesPerSecond,state:.stale(finite(0)),capturedAt:10,displayTime:captureWall)! },details:[])!
        snapshot(DiskModule(driver:SpyDriver()).render([disk,rates]),symbol:"internaldrive",bar:"50%",rows:["Startup disk:","Used\t50%","Used / Total\t50 bytes of 100 bytes","Free\t50 bytes","-","Activity:","Read\t0 B/s","Write\t0 B/s","Status\tstale"],"DP02.disk.stale")
        snapshot(NetworkModule(driver:SpyDriver()).render([frame(.networkFast,.networkTraffic,state:.stale(traffic())),frame(.networkDetail,.networkInterface,state:.stale(interface()),id:2)]),symbol:"arrow.up.arrow.down",bar:"↓ 1 KB/s ↑ 1.2 MB/s",rows:["Network:","Interface\tWi-Fi (en0)","Local IP\t192.0.2.1","-","Download\t1 KB/s","Upload\t1.2 MB/s","Total in (since launch)\t1 MB","Total out (since launch)\t2 MB","Status\tstale"],lines:["↓ 1 KB/s","↑ 1.2 MB/s"],"DP02.network.stale")
        snapshot(SensorsModule(driver:SpyDriver()).render([frame(.sensors,.sensors,state:.stale(sensorsPayload()))]),symbol:"thermometer.medium",bar:"65°C",rows:["Temperature:","CPU (max)\t65 °C","CPU (average)\t60 °C","SSD\t41 °C","Battery\t30 °C","-","Fans:","Fan 1\t0 / 6000 RPM","Fan 2\t2346 RPM","Status\tstale"],"DP02.sensors.stale")
        snapshot(battery().render([frame(.batteryCharge,.batteryCharge,state:.stale(charge())),frame(.batteryHealth,.batteryHealth,state:.stale(health()),id:2)]),symbol:"battery.100percent",bar:"Charge 50% · Health 100% · 4 cycles",rows:batteryRows()+["Status\tstale"],"DP02.battery.stale")
    }
    func testMeasuredZeroIsNotMeasuringAndFailureClearsPriorCurrent() {
        let cpu=CPUModule(driver:SpyDriver())
        snapshot(cpu.render([frame(.cpuFast,.cpu,cpuPayload(verified:false,zero:true))]),symbol:"cpu",bar:"0%",rows:["CPU:","Total\t0.0%","User\t0.0%","System\t0.0%","Idle\t100.0%","Load average\t0.00  2.12  10.50"],"DP02.cpu.zero")
        snapshot(cpu.render([frame(.cpuFast,.cpu,state:.unavailable(.failed),id:2)]),symbol:"cpu",bar:"–",rows:["CPU:","Total\tunavailable"],"DP02.cpu.failure-clears")
        let net=NetworkModule(driver:SpyDriver())
        snapshot(net.render([frame(.networkFast,.networkTraffic,traffic(zero:true)),frame(.networkDetail,.networkInterface,.networkInterface(NetworkInterfaceDetail(bsdName:nil,displayName:nil,ipv4:nil)!),id:2)]),symbol:"arrow.up.arrow.down",bar:"↓ 0 B/s ↑ 0 B/s",rows:["Network:","Interface\tnot connected","-","Download\t0 B/s","Upload\t0 B/s","Total in (since launch)\t1 MB","Total out (since launch)\t2 MB"],lines:["↓ 0 B/s","↑ 0 B/s"],"DP02.network.zero")
        snapshot(net.render([frame(.networkFast,.networkTraffic,state:.unavailable(.failed)),frame(.networkDetail,.networkInterface,state:.unavailable(.failed),id:2)]),symbol:"arrow.up.arrow.down",bar:"↓ – ↑ –",rows:["Network:","Interface\tunavailable","-","Download\tunavailable","Upload\tunavailable","Total in (since launch)\t–","Total out (since launch)\t–"],lines:["↓ –","↑ –"],"DP02.network.failure-clears")
    }
}

/// The real source set, driven directly: invalidation reloads lazily on the worker.
final class ModuleSourceSetInvalidationTests: XCTestCase {
    func testActualSourceSetInvalidationCoalescesHookAndRunsItOnWorkerBeforeRead() {
        let lock=NSLock();var events:[String]=[]
        let done=DispatchSemaphore(value:0)
        func event(_ text:String) { lock.lock();events.append(text);lock.unlock() }
        let set=ModuleSourceSet(clock:{10},wallClock:{captureWall},acquire:{q,_,t,w,_ in
            event("acquire-main:\(Thread.isMainThread)")
            let sample=DetailSample(kind:.sensors,state:.available(sensorsPayload()),capturedAt:t,displayTime:w,completeness:.complete)!
            return .init(outcome:.result(MonitoringResult(samples:[],details:[sample])!))
        },beforeReadAfterInvalidation:{source in event("reload:\(source.rawValue)-main:\(Thread.isMainThread)")})
        set.invalidate(source:.sensors);set.invalidate(source:.sensors)
        lock.lock();let before=events;lock.unlock()
        check(before,[],"SA03.sensors.invalidate-is-lazy-no-caller-hook")
        let request=RichAcquisitionRequest(source:.sensors,acquisitionID:71,generation:1,metrics:[],details:[.sensors])!
        let receipt=set.sources.first{$0.source == .sensors}!.beginResult(request){_ in done.signal();return true}
        if case .started = receipt {}else{XCTFail("fixture actual source should start")}
        check(done.wait(timeout:.now()+2) == .success,true,"SA03.sensors.direct-terminal-control")
        lock.lock();let after=events;lock.unlock()
        check(after,["reload:sensors-main:false","acquire-main:false"],"SA03.sensors.whole-worker-hook-before-acquire-sequence")
    }
}

extension ModuleDisplayTests {
    func testRemainingMeasuredZeroWholeSnapshots() {
        let gpu=ModuleDetail.gpu(GPUDetail(model:nil,cores:nil,devicePercent:finite(0),rendererPercent:finite(0),tilerPercent:finite(0),memoryBytes:0)!)
        snapshot(GPUModule(driver:SpyDriver()).render([frame(.gpuFast,.gpu,gpu)]),symbol:"display",bar:"0%",rows:["GPU:","Utilization\t0%","Renderer\t0%","Tiler\t0%","Memory in use\tZero KB"],"DP02.gpu.zero")
        let ram=ModuleDetail.memory(MemoryDetail(total:104_857_600,app:0,wired:0,compressed:0,cached:0,used:0,swap:MemorySwap(used:0,total:0)!,pressureLevel:1,freePercent:finite(100))!)
        snapshot(RAMModule(driver:SpyDriver()).render([frame(.memoryFast,.memory,ram)]),symbol:"memorychip",bar:"0%",rows:["Memory:","Used\t0%","Used / Total\tZero KB of 100 MB","App memory\tZero KB","Wired\tZero KB","Compressed\tZero KB","Cached files\tZero KB","Swap used\t0 MB","Memory pressure\tNormal (100% free)"],"DP02.ram.zero")
        snapshot(DiskModule(driver:SpyDriver()).render([frame(.diskCapacity,.diskCapacity,.diskCapacity(DiskCapacityDetail(used:0,total:1000,free:1000)!)),frame(.diskFast,metrics:[("disk.read-rate",0),("disk.write-rate",0)],id:2)]),symbol:"internaldrive",bar:"0%",rows:["Startup disk:","Used\t0%","Used / Total\tZero KB of 1 KB","Free\t1 KB","-","Activity:","Read\t0 B/s","Write\t0 B/s"],"DP02.disk.zero")
        let sensors=ModuleDetail.sensors(SensorsDetail(hidCapability:.available,cpuMaximum:finite(0),cpuAverage:finite(0),ssd:finite(0),battery:finite(0),fans:[FanRecord(rpm:finite(0),maximum:finite(0))!])!)
        snapshot(SensorsModule(driver:SpyDriver()).render([frame(.sensors,.sensors,sensors)]),symbol:"thermometer.medium",bar:"0°C",rows:["Temperature:","CPU (max)\t0 °C","CPU (average)\t0 °C","SSD\t0 °C","Battery\t0 °C","-","Fans:","Fan 1\t0 / 0 RPM"],"DP02.sensors.zero")
        let q=ModuleDetail.batteryCharge(BatteryChargeDetail(presence:.present,chargePercent:finite(0),charging:false)!)
        snapshot(battery().render([frame(.batteryCharge,.batteryCharge,q),frame(.batteryHealth,.batteryHealth,health(cap:"0%",cycles:0),id:2)]),symbol:"battery.100percent",bar:"Charge 0% · Health – · 0 cycles",rows:batteryRows(cap:"–",cycles:"0",soc:"0%"),"DP02.battery.zero")
    }
    func testRemainingFailuresClearEveryPreviouslyRenderedCurrentValue() {
        let gpu=GPUModule(driver:SpyDriver());_=gpu.render([frame(.gpuFast,.gpu,gpuPayload())])
        snapshot(gpu.render([frame(.gpuFast,.gpu,state:.unavailable(.failed),id:2)]),symbol:"display",bar:"–",rows:["GPU:","Status\tunavailable"],"DP02.gpu.failure-clears")
        let ram=RAMModule(driver:SpyDriver());_=ram.render([frame(.memoryFast,.memory,ramPayload())])
        snapshot(ram.render([frame(.memoryFast,.memory,state:.unavailable(.failed),id:2)]),symbol:"memorychip",bar:"–",rows:["Memory:","Status\tunavailable"],"DP02.ram.failure-clears")
        let disk=DiskModule(driver:SpyDriver());_=disk.render([frame(.diskCapacity,.diskCapacity,.diskCapacity(DiskCapacityDetail(used:50,total:100,free:50)!)),frame(.diskFast,metrics:[("disk.read-rate",500),("disk.write-rate",500)],id:2)])
        let failed=MonitoringDelivery(source:.diskFast,acquisitionID:4,generation:0,samples:["disk.read-rate","disk.write-rate"].map{MetricSample(id:MetricCatalog.standard.resolve($0)!,unit:.bytesPerSecond,state:.unavailable(.failed),capturedAt:10,displayTime:captureWall)!},details:[])!
        snapshot(disk.render([frame(.diskCapacity,.diskCapacity,state:.unavailable(.failed),id:3),failed]),symbol:"internaldrive",bar:"–",rows:["Startup disk:","Capacity\tunavailable","-","Activity:","Read\tunavailable","Write\tunavailable"],"DP02.disk.failure-clears")
        let sensors=SensorsModule(driver:SpyDriver());_=sensors.render([frame(.sensors,.sensors,sensorsPayload())])
        snapshot(sensors.render([frame(.sensors,.sensors,state:.unavailable(.failed),id:2)]),symbol:"thermometer.medium",bar:"–",rows:["Temperature:","Sensors\tunavailable"],"DP02.sensors.failure-clears")
        let b=battery();_=b.render([frame(.batteryCharge,.batteryCharge,charge()),frame(.batteryHealth,.batteryHealth,health(),id:2)])
        snapshot(b.render([frame(.batteryCharge,.batteryCharge,state:.unavailable(.failed),id:3),frame(.batteryHealth,.batteryHealth,state:.unavailable(.failed),id:4)]),symbol:"battery.100percent",bar:"Charge –",rows:batteryRows(condition:"–",cap:"–",cycles:"–",soc:"–"),"DP02.battery.failure-clears")
    }
}

// Product-r1 review regressions. Original test prefix is frozen byte for byte.
extension ModuleDisplayTests {
    func testReviewR1NetworkDirectionalResetVersusFirstBaselineWholeGoldens() {
        func delivery(_ down: Double?, _ up: Double?, measuring:Bool = false) -> MonitoringDelivery {
            let detail = DetailSample(kind:.networkTraffic,state:.available(.networkTraffic(NetworkTrafficDetail(
                downRate:down.map(finite),upRate:up.map(finite),totalIn:1_000_000,totalOut:2_000_000,
                coverage:measuring ? .complete:.unavailable)!)),capturedAt:10,displayTime:captureWall,completeness:.complete)!
            let samples = [("network.download-rate",down),("network.upload-rate",up)].map { name,value in
                MetricSample(id:MetricCatalog.standard.resolve(name)!,unit:.bytesPerSecond,
                    state:measuring ? .measuring:value.map{.available(finite($0))} ?? .unavailable(.failed),
                    capturedAt:10,displayTime:captureWall)!
            }
            return MonitoringDelivery(source:.networkFast,acquisitionID:71,generation:0,samples:samples,details:[detail])!
        }
        let iface = frame(.networkDetail,.networkInterface,interface(),id:72)
        let head = ["Network:","Interface\tWi-Fi (en0)","Local IP\t192.0.2.1","-"]
        let tail = ["Total in (since launch)\t1 MB","Total out (since launch)\t2 MB"]
        snapshot(NetworkModule(driver:SpyDriver()).render([delivery(nil,1_200_000),iface]),symbol:"arrow.up.arrow.down",bar:"↓ – ↑ 1.2 MB/s",
            rows:head+["Download\tunavailable","Upload\t1.2 MB/s"]+tail,lines:["↓ –","↑ 1.2 MB/s"],"R1.network.download-reset")
        snapshot(NetworkModule(driver:SpyDriver()).render([delivery(1500,nil),iface]),symbol:"arrow.up.arrow.down",bar:"↓ 1 KB/s ↑ –",
            rows:head+["Download\t1 KB/s","Upload\tunavailable"]+tail,lines:["↓ 1 KB/s","↑ –"],"R1.network.upload-reset")
        snapshot(NetworkModule(driver:SpyDriver()).render([delivery(nil,nil,measuring:true),iface]),symbol:"arrow.up.arrow.down",bar:"↓ – ↑ –",
            rows:head+["Download\tmeasuring…","Upload\tmeasuring…"]+tail,lines:["↓ –","↑ –"],"R1.network.first-baseline-control")
    }

    func testReviewR1EmptySanitizedProcessNamesOmitRowsAndEmptySectionWholeGoldens() {
        let rawNames = ["\u{0000}\t\n\u{202E}"," \t\n\u{2028}\u{2029} ","   "]
        let invalid = rawNames.enumerated().map { ProcessRecord(rawExecutableName:$0.element,cpuPercent:finite(Double($0.offset+1)))! }
        check(invalid.map(\.rawExecutableName),rawNames,"R1.process.valid-raw-model-setup-control")
        let cpu = frame(.cpuFast,.cpu,cpuPayload(verified:false))
        let base = ["CPU:","Total\t20.0%","User\t12.2%","System\t7.8%","Idle\t80.0%","Load average\t0.00  2.12  10.50"]
        let valid = ProcessRecord(rawExecutableName:"Visible",cpuPercent:finite(25))!
        for (name,records,expectedRows) in [
            ("mixed",[invalid[0],valid,invalid[1],invalid[2]],base+["-","Top processes:","Visible\t25.0%"]),
            ("all-empty",invalid,base)] {
            let process = frame(.processDetail,.processes,.processes(ProcessDetail(records:records)!),id:2)
            snapshot(CPUModule(driver:SpyDriver()).render([cpu,process]),symbol:"cpu",bar:"20%",rows:expectedRows,"R1.process.\(name)")
        }
    }
}

// Issue42 r2: real runtime and Core, invented sources only.
final class OverviewReturnRuntimeTests: XCTestCase {
    private typealias Source = FakeSource
    private final class Fixture {
        var now: Double = 10
        var queued: [() -> Void] = []
        var pulseStarts = 0, pulseStops = 0
        var onStart: (() -> Void)?
        let sources = SourceID.allCases.map(Source.init)
        let history = HistoryBuffer()
        lazy var service = MonitoringService(sources: sources, clock: { self.now })
        lazy var runtime = MenuMonitoringRuntime(service: service, startPulse: { _ in
            self.pulseStarts += 1; self.onStart?()
            return { self.pulseStops += 1 }
        }, clock: { self.now }, history: history)
        func source(_ id: SourceID) -> Source { sources.first { $0.source == id }! }
        func subscribe(_ category: ModuleCategory, receive: @escaping ([MonitoringDelivery]) -> Void = { _ in }) -> UInt64 {
            let token = runtime.subscribe(category: category, receiveInvalidations: true, receive: receive)
            XCTAssertNotNil(token); return token ?? 0
        }
        func complete(_ id: SourceID, _ result: MonitoringResult) {
            let terminal = source(id).terminals.last
            XCTAssertNotNil(terminal); XCTAssertEqual(terminal?(result), true)
        }
    }

    private func result(_ source: SourceID, at: Double = 10, presence: BatteryPresence = .present) -> MonitoringResult {
        let f: MonitoringDelivery
        switch source {
        case .batteryCharge: f = frame(source, .batteryCharge, charge(presence), metrics: [("battery.charge", 50)], at: at)
        case .batteryHealth: f = frame(source, .batteryHealth, health(cap: "91%"), metrics: [("battery.cycles", 4), ("battery.health", 91)], at: at)
        default:
            let cpu = ModuleDetail.cpu(CPUDetail(userPercent: finite(15), systemPercent: finite(10),
                idlePercent: finite(75), loadAverages: [finite(0), finite(0), finite(0)],
                topologyVerified: false, levels: [])!)
            f = frame(.cpuFast, .cpu, cpu, metrics: [("cpu.usage", 25)], at: at)
        }
        return MonitoringResult(samples: f.samples, details: f.details)!
    }
    private func battery(_ f: Fixture, harvest: Bool = true) -> UInt64 {
        let token = f.subscribe(.battery); f.runtime.pulse()
        f.complete(.batteryCharge, result(.batteryCharge)); f.runtime.pulse()
        f.complete(.batteryHealth, result(.batteryHealth))
        if harvest { f.runtime.pulse() }
        return token
    }


    func testMixedNetworkBaselineSecondHiddenReturnPreservesOriginalRateEvidence() throws {
        try assertMixedNetworkBaselineTransfer(livingDonor: false)
    }

    func testMixedNetworkBaselineLivingDonorTransferPreservesOriginalRateEvidence() throws {
        try assertMixedNetworkBaselineTransfer(livingDonor: true)
    }

    private func assertMixedNetworkBaselineTransfer(livingDonor: Bool) throws {
        let f = Fixture()
        defer { f.runtime.shutdown() }
        let rateNames = ["network.download-rate", "network.upload-rate"]
        let rateIDs = rateNames.map { MetricCatalog.standard.resolve($0)! }
        let originalToken = f.subscribe(.network)
        f.runtime.pulse()
        XCTAssertEqual(f.source(.networkFast).starts, 1)
        XCTAssertEqual(f.source(.networkDetail).starts, 0, "no interface menu or hidden donor")
        let originalDetail = ModuleDetail.networkTraffic(NetworkTrafficDetail(
            downRate: finite(1500), upRate: finite(2500), totalIn: 10000, totalOut: 20000,
            coverage: .complete)!)
        let originalResult = MonitoringResult(samples: [metric(rateNames[0], 1500), metric(rateNames[1], 2500)],
            details: [DetailSample(kind: .networkTraffic, state: .available(originalDetail), capturedAt: 10,
                displayTime: captureWall, completeness: .complete)!])!
        f.complete(.networkFast, originalResult); f.runtime.pulse()
        let original = try XCTUnwrap(f.runtime.frames(for: originalToken).first)
        XCTAssertEqual(original.samples, originalResult.samples, "real Core terminal accepted actual rates")
        XCTAssertEqual(original.details, originalResult.details)
        f.runtime.unsubscribe(originalToken)
        XCTAssertEqual(f.service.diagnostics(.networkFast).requests, 0)
        XCTAssertEqual(f.pulseStops, 1)

        f.now = 11
        let firstReturn = f.subscribe(.network)
        XCTAssertEqual(f.runtime.frames(for: firstReturn), [original], "first hidden return reaches retained seed")
        f.runtime.pulse()
        XCTAssertEqual(f.source(.networkFast).starts, 2, "ordinary permitted reacquisition")
        // Match the native adapter's first baseline: rate samples measure while
        // the available detail honestly carries nil rates and unavailable coverage.
        let baselineWall = captureWall.addingTimeInterval(1)
        let baselineDetail = ModuleDetail.networkTraffic(NetworkTrafficDetail(
            downRate: nil, upRate: nil, totalIn: 11000, totalOut: 22000, coverage: .unavailable)!)
        let baselineResult = MonitoringResult(samples: rateIDs.map {
            MetricSample(id: $0, unit: .bytesPerSecond, state: .measuring,
                capturedAt: 11, displayTime: baselineWall)!
        }, details: [DetailSample(kind: .networkTraffic, state: .available(baselineDetail), capturedAt: 11,
            displayTime: baselineWall, completeness: .complete)!])!
        f.complete(.networkFast, baselineResult); f.runtime.pulse()
        let baseline = try XCTUnwrap(f.runtime.frames(for: firstReturn).first)
        XCTAssertEqual(baseline.samples, baselineResult.samples, "accepted mixed receipt, not synthetic projection only")
        XCTAssertEqual(baseline.details, baselineResult.details)
        XCTAssertNotEqual(baseline.acquisitionID, original.acquisitionID)
        XCTAssertEqual(f.runtime.retainedFrames(for: firstReturn).flatMap(\.samples), original.samples,
                       "old rates still survive before the problematic transfer")
        XCTAssertTrue(f.runtime.retainedFrames(for: firstReturn).flatMap(\.details).isEmpty,
                      "new available detail replaces old detail without borrowing its receipt identity")
        let historyBefore = rateIDs.map { f.history.observations(for: $0, window: .fiveMinutes, now: 14).count }
        let startsBefore = f.source(.networkFast).starts
        if !livingDonor {
            f.runtime.unsubscribe(firstReturn)
            XCTAssertEqual(f.service.diagnostics(.networkFast).requests, 0, "second detach has no living network donor")
        }
        f.now = 14 // Both receipts are older than twice the network's one-second interval.
        let transferred = f.subscribe(.network)
        XCTAssertEqual(f.source(.networkFast).starts, startsBefore, "transfer itself cannot manufacture an acquisition")
        XCTAssertEqual(f.source(.networkDetail).starts, 0)
        XCTAssertEqual(rateIDs.map { f.history.observations(for: $0, window: .fiveMinutes, now: 14).count }, historyBefore,
                       "copying evidence cannot append a history observation")
        let retained = f.runtime.retainedFrames(for: transferred)
        for sample in original.samples {
            let evidence = try XCTUnwrap(retained.first { $0.samples.contains { $0.id == sample.id } },
                "mixed network transfer must preserve each original rate slot")
            XCTAssertEqual(evidence.acquisitionID, original.acquisitionID)
            XCTAssertEqual(evidence.generation, original.generation)
            XCTAssertEqual(evidence.samples.first { $0.id == sample.id }, sample.markingStale(),
                           "original value, capture/display times and stale age survive transfer")
        }
        let current = try XCTUnwrap(f.runtime.frames(for: transferred).first { $0.source == .networkFast })
        XCTAssertEqual(current.acquisitionID, baseline.acquisitionID, "latest detail retains its own accepted identity")
        XCTAssertEqual(current.generation, baseline.generation)
        XCTAssertEqual(current.samples, baselineResult.samples, "never put old rate values under the new receipt")
        XCTAssertEqual(current.details.first?.state, .stale(baselineDetail))
        XCTAssertEqual(current.details.first?.capturedAt, 11)
        XCTAssertEqual(current.details.first?.displayTime, baselineWall)
        var states: [ReturnRefreshState] = []
        let ticket = try XCTUnwrap(f.runtime.requestReturnRefresh([transferred]) { states.append($0) })
        XCTAssertEqual(f.runtime.returnRefreshState(ticket), .refreshing,
                       "transferred mixed evidence is not a new accepted receipt")
        XCTAssertFalse(states.contains(.complete), "neither a seed nor old fallback completes a new ticket")
        XCTAssertEqual(rateIDs.map { f.history.observations(for: $0, window: .fiveMinutes, now: 14).count }, historyBefore)
        f.runtime.cancelReturnRefresh(ticket)
    }

    func testRetainedRefreshMixedTargetsWaitThenPreferFailureAndEmptyTargetsStayIdle() {
        let f = Fixture(); let batteryToken = battery(f)
        let cpu = f.subscribe(.cpu); f.runtime.pulse()
        var states: [ReturnRefreshState] = []
        let mixed = f.runtime.requestReturnRefresh([batteryToken, cpu]) { states.append($0) }
        XCTAssertNotNil(mixed, "prospective ticket API must register nonempty live targets")
        XCTAssertEqual(mixed.map { f.runtime.returnRefreshState($0) }, .refreshing,
                       "CPU awaiting overrides already cadence-deferred battery")
        f.complete(.cpuFast, result(.cpuFast)); f.runtime.pulse()
        XCTAssertEqual(mixed.map { f.runtime.returnRefreshState($0) }, .deferred,
                       "usable CPU cannot falsely complete deferred battery aggregate")
        XCTAssertFalse(states.contains(.complete))
        f.now = 12; f.runtime.pulse()
        let failed = f.runtime.requestReturnRefresh([batteryToken, cpu]) { _ in }
        XCTAssertNotNil(failed)
        let unavailable = frame(.cpuFast, .cpu, state: .unavailable(.failed), at: 12)
        let samples = [MetricSample(id: MetricCatalog.standard.resolve("cpu.usage")!, unit: .percent,
            state: .unavailable(.failed), capturedAt: 12, displayTime: captureWall)!]
        f.complete(.cpuFast, MonitoringResult(samples: samples, details: unavailable.details)!); f.runtime.pulse()
        XCTAssertEqual(failed.map { f.runtime.returnRefreshState($0) }, .failed,
                       "failure takes precedence over deferred once no target awaits")
        var emptyStates: [ReturnRefreshState] = []
        let empty = f.runtime.requestReturnRefresh([]) { emptyStates.append($0) }
        XCTAssertEqual(empty.map { f.runtime.returnRefreshState($0) } ?? .idle, .idle)
        XCTAssertFalse(emptyStates.contains(.complete)); XCTAssertFalse(emptyStates.contains(.refreshing))
        f.runtime.shutdown()
    }

    func testRetainedRefreshFirstAbsenceRevokesDormantBatteryAndReplayCannotCountTwice() {
        let f = Fixture(); let original = battery(f)
        let oldHealth = f.runtime.frames(for: original).first { $0.source == .batteryHealth }
        XCTAssertNotNil(oldHealth)
        f.runtime.unsubscribe(original)
        f.now = 40; let active = f.subscribe(.battery); f.runtime.pulse()
        let absentTerminal = f.source(.batteryCharge).terminals.last
        XCTAssertNotNil(absentTerminal)
        let absent = result(.batteryCharge, at: 40, presence: .absent)
        XCTAssertEqual(absentTerminal?(absent), true); f.runtime.pulse()
        XCTAssertFalse(f.runtime.retainedFrames(for: active).contains {
            $0.source == .batteryHealth || $0.source == .batteryCharge
        }, "first genuine absence clears dormant charge and health display fallback")
        XCTAssertEqual(f.service.diagnostics(.batteryHealth).requests, 1, "first absence does not suppress demand")
        XCTAssertEqual(absentTerminal?(absent), false, "replay must be rejected by Core")
        f.runtime.pulse()
        XCTAssertEqual(f.service.diagnostics(.batteryHealth).requests, 1, "replay is not second presence evidence")
        let next = f.subscribe(.battery)
        XCTAssertFalse(f.runtime.frames(for: next).contains { $0.source == .batteryHealth }, "old dormant health cannot seed")
        XCTAssertTrue(f.runtime.retainedFrames(for: next).isEmpty)
        // Old behavior may start health after first absence; release that real
        // family lease so the second absence exercises presence, not a stuck source.
        if f.source(.batteryHealth).starts > 1 {
            f.complete(.batteryHealth, result(.batteryHealth, at: 40)); f.runtime.pulse()
        }
        f.now = 70; f.runtime.pulse()
        f.complete(.batteryCharge, result(.batteryCharge, at: 70, presence: .absent)); f.runtime.pulse()
        XCTAssertEqual(f.service.diagnostics(.batteryHealth).requests, 0, "second distinct absence retains suppression rule")
        f.runtime.shutdown()
    }

    func testRetainedRefreshHiddenMenuReturnPreservesAllNineOriginalFramesWithoutHistoryAppend() {
        let memberships: [(ModuleCategory, Set<SourceID>)] = [(.cpu, [.cpuFast]), (.gpu, [.gpuFast]),
            (.ram, [.memoryFast]), (.disk, [.diskFast, .diskCapacity]), (.network, [.networkFast]),
            (.sensors, [.sensors]), (.battery, [.batteryCharge, .batteryHealth])]
        for (category, members) in memberships {
            let f = Fixture(); let token = f.subscribe(category)
            var finished: Set<SourceID> = []
            for _ in 0..<4 {
                f.runtime.pulse()
                for source in f.sources where source.starts > 0 && !finished.contains(source.source) {
                    let samples = source.supportedMetrics.map { metric($0.rawValue, 1) }
                    let details = source.supportedDetails.map { DetailSample(kind: $0, state: .unavailable(.unsupported),
                        capturedAt: 10, displayTime: captureWall, completeness: .complete)! }
                    f.complete(source.source, MonitoringResult(samples: samples, details: details)!)
                    finished.insert(source.source)
                }
            }
            f.runtime.pulse()
            let original = f.runtime.frames(for: token)
            let ids = f.sources.flatMap { Array($0.supportedMetrics) }
            let historyBefore = ids.map { f.history.observations(for: $0, window: .fiveMinutes, now: 11).count }
            XCTAssertEqual(Set(original.map(\.source)), members, "fixture reaches each eligible source")
            let starts = f.sources.map(\.starts)
            f.runtime.unsubscribe(token)
            XCTAssertEqual(f.pulseStops, 1)
            XCTAssertTrue(members.allSatisfy { f.service.diagnostics($0).requests == 0 })
            f.now = 11; let returned = f.subscribe(category)
            // Existing-API behavioral red, independent of inert ticket declarations.
            XCTAssertEqual(f.runtime.frames(for: returned), original, "no living donor return: original identity/time/value")
            XCTAssertEqual(f.sources.map(\.starts), starts)
            XCTAssertEqual(ids.map { f.history.observations(for: $0, window: .fiveMinutes, now: 11).count }, historyBefore,
                           "retained seeds cannot append history")
            XCTAssertFalse(f.runtime.frames(for: returned).contains { $0.source == .processDetail || $0.source == .networkDetail })
            f.runtime.shutdown()
        }
    }
    func testRetainedRefreshRecentBatteryTicketDefersAndLateReceiptDoesNotRestartIt() {
        let f = Fixture(); let token = battery(f); f.runtime.unsubscribe(token)
        f.now = 11; let returned = f.subscribe(.battery)
        var states: [ReturnRefreshState] = []
        let ticket = f.runtime.requestReturnRefresh([returned]) { states.append($0) }
        XCTAssertNotNil(ticket, "registered retained battery targets")
        XCTAssertEqual(ticket.map { f.runtime.returnRefreshState($0) }, .deferred)
        XCTAssertFalse(states.contains(.refreshing), "known cadence wait must not spin")
        f.now = 40; f.runtime.pulse(); f.complete(.batteryCharge, result(.batteryCharge, at: 40)); f.runtime.pulse()
        XCTAssertEqual(ticket.map { f.runtime.returnRefreshState($0) }, .deferred)
        if let ticket { f.runtime.cancelReturnRefresh(ticket) }
        f.runtime.shutdown()
    }
    func testRetainedRefreshDormantEvidenceRevokedByZeroConsumerWakeAndRefreshAll() {
        for wake in [false, true] {
            let f = Fixture(); let token = battery(f); f.runtime.unsubscribe(token)
            if wake { f.runtime.wake(epoch: 1) } else { f.runtime.refreshAll() }
            XCTAssertEqual(f.source(.batteryHealth).starts, 1)
            let returned = f.subscribe(.battery)
            XCTAssertTrue(f.runtime.frames(for: returned).isEmpty)
            XCTAssertTrue(f.runtime.retainedFrames(for: returned).isEmpty)
            f.runtime.shutdown()
        }
    }


    func testRetainedRefreshMeasuringIsHealthyUntilDeferredAndActualTimeoutWins() {
        for timeout in [false, true] {
            let f = Fixture(); let token = f.subscribe(.cpu); f.runtime.pulse()
            var states: [ReturnRefreshState] = []
            let ticket = f.runtime.requestReturnRefresh([token]) { states.append($0) }
            XCTAssertNotNil(ticket)
            let measuring = MonitoringResult(samples: [MetricSample(id: MetricCatalog.standard.resolve("cpu.usage")!, unit: .percent, state: .measuring, capturedAt: 10, displayTime: captureWall)!], details: [DetailSample(kind: .cpu, state: .measuring, capturedAt: 10, displayTime: captureWall, completeness: .complete)!])!
            f.complete(.cpuFast, measuring); f.runtime.pulse()
            XCTAssertEqual(ticket.map { f.runtime.returnRefreshState($0) }, .refreshing,
                           "genuine first-baseline measuring; this is not a source failure")
            if timeout {
                f.now = 12; f.runtime.pulse() // Start genuine next acquisition, leave its terminal pending.
                f.now = 22; f.runtime.pulse()
                XCTAssertEqual(f.service.diagnostics(.cpuFast).status, .timedOut)
                XCTAssertEqual(ticket.map { f.runtime.returnRefreshState($0) }, .failed,
                               "actual source timeout takes precedence over ticket measuring fallback")
            } else {
                f.now = 20; f.runtime.pulse()
                XCTAssertEqual(ticket.map { f.runtime.returnRefreshState($0) }, .deferred)
            }
            XCTAssertFalse(states.contains(.complete), "a seed or measuring receipt cannot complete")
            f.runtime.shutdown()
        }
    }
    func testRetainedRefreshTicketFailureAndUsableAvailableAreDistinctTerminals() {
        for failure in [false, true] {
            let f = Fixture(); let token = f.subscribe(.cpu); f.runtime.pulse()
            let ticket = f.runtime.requestReturnRefresh([token]) { _ in }
            XCTAssertNotNil(ticket)
            let terminal = failure
                ? MonitoringResult(samples: [MetricSample(id: MetricCatalog.standard.resolve("cpu.usage")!, unit: .percent, state: .unavailable(.missingSource), capturedAt: 10, displayTime: captureWall)!], details: [DetailSample(kind: .cpu, state: .unavailable(.missingSource), capturedAt: 10, displayTime: captureWall, completeness: .complete)!])!
                : result(.cpuFast)
            f.complete(.cpuFast, terminal); f.runtime.pulse()
            XCTAssertEqual(ticket.map { f.runtime.returnRefreshState($0) }, failure ? .failed : .complete,
                           "accepted genuine terminal, not seed/projection")
            let starts = f.source(.cpuFast).starts
            if let ticket { f.runtime.cancelReturnRefresh(ticket) }
            f.runtime.pulse(); XCTAssertEqual(f.source(.cpuFast).starts, starts)
            f.runtime.shutdown()
        }
    }


    func testRetainedRefreshIncompatibleDetailShapeCannotJoinImmutablePendingInvocation() {
        let f = Fixture()
        let a = SubscriptionIdentity(consumer: "narrow", incarnation: 1)!
        let b = SubscriptionIdentity(consumer: "rich", incarnation: 1)!
        let cpu = MetricCatalog.standard.resolve("cpu.usage")!
        XCTAssertTrue(f.service.register(SamplingRequest(identity: a, source: .cpuFast, metrics: [cpu], requestedInterval: 2)!))
        f.service.drain()
        XCTAssertEqual(f.source(.cpuFast).requests.first?.details, [])
        XCTAssertTrue(f.service.register(MonitoringDemand(identity: b, source: .cpuFast, metrics: [cpu], details: [.cpu], requestedInterval: 2)!))
        XCTAssertEqual(f.service.requestRead(b, source: .cpuFast), .queued, "narrower immutable physical invocation")
        f.service.drain(); XCTAssertEqual(f.source(.cpuFast).starts, 1)
        f.complete(.cpuFast, MonitoringResult(samples: [metric("cpu.usage", 25)], details: [])!)
        XCTAssertNil(f.service.takeLatestDelivery(for: b), "incompatible requester cannot inherit a fabricated detail receipt")
        f.now = 12; f.service.drain()
        XCTAssertEqual(f.source(.cpuFast).starts, 2)
        XCTAssertEqual(f.source(.cpuFast).requests.last?.details, [.cpu])
        f.service.cancel(a, source: .cpuFast); f.service.cancel(b, source: .cpuFast)
    }

    func testR1LivingBatteryImmediateSeedBefore600WithoutReadTimerOrDuplicateHistory() {
        for harvested in [true, false] {
            let f = Fixture(); let menu = battery(f, harvest: harvested)
            let starts = f.source(.batteryHealth).starts; f.now = 11
            var callbacks = 0
            let overview = f.subscribe(.battery) { _ in callbacks += 1 }
            let donor = f.runtime.frames(for: menu)
            XCTAssertEqual(f.runtime.frames(for: overview), donor)
            XCTAssertEqual(f.runtime.frames(for: overview).first { $0.source == .batteryHealth }?.details.first?.state, .available(health(cap: "91%")))
            XCTAssertEqual(callbacks, 0)
            XCTAssertEqual(f.source(.batteryHealth).starts, starts); XCTAssertEqual(f.pulseStarts, 1)
            XCTAssertEqual(f.history.observations(for: MetricCatalog.standard.resolve("battery.cycles")!, window: .fiveMinutes, now: 11).count, 1)
            f.runtime.unsubscribe(overview)
            let returned = f.subscribe(.battery); XCTAssertEqual(f.runtime.frames(for: returned), donor)
            f.now = 609; f.runtime.pulse(); XCTAssertEqual(f.source(.batteryHealth).starts, starts)
            f.runtime.shutdown(); XCTAssertEqual(f.pulseStops, 1)
        }
    }
    func testR2FastSeedExcludesOpenMenuProcessAndOtherCategories() {
        let f = Fixture(); let donor = f.subscribe(.cpu); f.runtime.setMenuOpen(donor, open: true)
        f.runtime.pulse(); f.complete(.cpuFast, result(.cpuFast)); f.runtime.pulse()
        XCTAssertEqual(f.source(.processDetail).starts, 1)
        let process = frame(.processDetail, .processes, processes())
        f.complete(.processDetail, MonitoringResult(samples: process.samples, details: process.details)!)
        f.runtime.pulse(); f.now = 11
        let token = f.subscribe(.cpu)
        XCTAssertEqual(f.runtime.frames(for: token), f.runtime.frames(for: donor).filter { $0.source == .cpuFast })
        XCTAssertFalse(f.runtime.frames(for: token).contains { $0.source == .processDetail })
        let gpu = f.subscribe(.gpu); XCTAssertTrue(f.runtime.frames(for: gpu).isEmpty)
        f.runtime.unsubscribe(token)
        let returned = f.subscribe(.cpu); XCTAssertEqual(f.runtime.frames(for: returned).map(\.source), [.cpuFast])
        XCTAssertEqual(f.source(.cpuFast).starts, 1); f.runtime.shutdown()
    }
    func testR3FinalSourceCancellationRejectsOldTerminalAndReacquiresWithOrWithoutOtherConsumer() {
        for unrelated in [false, true] {
            let f = Fixture(); let token = f.subscribe(.cpu)
            let other = unrelated ? f.subscribe(.gpu) : nil
            f.runtime.pulse(); let old = f.source(.cpuFast).terminals[0]
            f.runtime.unsubscribe(token); XCTAssertEqual(old(result(.cpuFast)), false)
            let reopened = f.subscribe(.cpu); XCTAssertTrue(f.runtime.frames(for: reopened).isEmpty)
            f.now = 12; f.runtime.pulse(); XCTAssertEqual(f.source(.cpuFast).starts, 2)
            f.complete(.cpuFast, result(.cpuFast, at: 12)); f.runtime.pulse()
            XCTAssertEqual(f.runtime.frames(for: reopened).count, 1)
            if let other { f.runtime.unsubscribe(other) }
            f.runtime.unsubscribe(reopened); XCTAssertEqual(f.service.diagnostics(.cpuFast).requests, 0)
            XCTAssertEqual(f.pulseStops, unrelated ? 1 : 2)
            f.runtime.shutdown(); XCTAssertEqual(f.pulseStops, unrelated ? 1 : 2)
        }
    }
    func testR4EveryPullStrictTwiceIntervalImmutableSeedAndInvalidClock() {
        let f = Fixture(); let donor = f.subscribe(.cpu); f.runtime.pulse()
        f.complete(.cpuFast, result(.cpuFast)); f.runtime.pulse()
        f.now = 11; let recipient = f.subscribe(.cpu)
        let original = f.runtime.frames(for: donor).first!
        for (now, stale) in [(14.0, false), (14.0001, true)] {
            f.now = now
            for token in [donor, recipient] {
                let value = f.runtime.frames(for: token).first
                XCTAssertEqual(value?.samples.first?.state, stale ? .stale(finite(25)) : .available(finite(25)))
                XCTAssertEqual(value?.acquisitionID, original.acquisitionID); XCTAssertEqual(value?.generation, original.generation)
                XCTAssertEqual(value?.samples.first?.displayTime, captureWall); XCTAssertEqual(value?.samples.first?.capturedAt, 10)
            }
        }
        XCTAssertEqual(f.source(.cpuFast).starts, 1)
        f.now = .nan; XCTAssertTrue(f.runtime.frames(for: recipient).isEmpty)
        f.now = 9; XCTAssertTrue(f.runtime.frames(for: donor).isEmpty, "future capture relative to current clock cannot be current")
        f.runtime.shutdown()
    }
    func testR5ScopedRefreshEmptyNotificationPreservesUnrelatedAndNewFrameSucceeds() {
        let f = Fixture(); var received: [[MonitoringDelivery]] = []
        let cpu = f.subscribe(.cpu) { received.append($0) }; let menu = battery(f)
        f.complete(.cpuFast, result(.cpuFast)); f.runtime.pulse()
        let preserved = f.runtime.frames(for: menu); received.removeAll(); f.runtime.refresh(cpu)
        XCTAssertEqual(received.last, [], "empty mailbox must still notify revocation")
        XCTAssertTrue(f.runtime.frames(for: cpu).isEmpty); XCTAssertEqual(f.runtime.frames(for: menu), preserved)
        let next = f.subscribe(.cpu); XCTAssertTrue(f.runtime.frames(for: next).isEmpty)
        f.runtime.pulse(); f.complete(.cpuFast, result(.cpuFast)); f.runtime.pulse()
        XCTAssertEqual(f.runtime.frames(for: next).count, 1)
        f.runtime.refreshAll(); XCTAssertTrue(f.runtime.frames(for: menu).isEmpty); f.runtime.shutdown()
    }
    func testR5WakeAtZeroConsumersAndShutdownRejectOldMail() {
        let f = Fixture(); let token = f.subscribe(.cpu); f.runtime.pulse()
        let old = f.source(.cpuFast).terminals[0]; f.runtime.unsubscribe(token); f.runtime.wake(epoch: 1)
        let replacement = f.subscribe(.cpu); XCTAssertEqual(old(result(.cpuFast)), false)
        XCTAssertTrue(f.runtime.frames(for: replacement).isEmpty)
        f.runtime.pulse(); f.complete(.cpuFast, result(.cpuFast)); f.runtime.pulse()
        f.runtime.wake(epoch: 2); XCTAssertTrue(f.runtime.frames(for: replacement).isEmpty)
        f.runtime.shutdown(); XCTAssertNil(f.runtime.subscribe(category: .cpu) { _ in })
        XCTAssertTrue(f.runtime.frames(for: replacement).isEmpty)
    }
    func testR6FirstAbsenceRevokesOnlySeedSecondDistinctSuppressesPresentRequiresNewHealth() {
        let f = Fixture(); let donor = battery(f)
        f.now = 40; f.runtime.pulse(); f.complete(.batteryCharge, result(.batteryCharge, at: 40, presence: .absent)); f.runtime.pulse()
        XCTAssertTrue(f.runtime.frames(for: donor).contains { $0.source == .batteryHealth })
        let newcomer = f.subscribe(.battery)
        XCTAssertFalse(f.runtime.frames(for: newcomer).contains { $0.source == .batteryHealth })
        XCTAssertEqual(f.service.diagnostics(.batteryHealth).requests, 2)
        f.runtime.pulse(); XCTAssertEqual(f.service.diagnostics(.batteryHealth).requests, 2)
        f.now = 70; f.runtime.pulse(); f.complete(.batteryCharge, result(.batteryCharge, at: 70, presence: .absent)); f.runtime.pulse()
        XCTAssertEqual(f.service.diagnostics(.batteryHealth).requests, 0)
        f.now = 100; f.runtime.pulse(); f.complete(.batteryCharge, result(.batteryCharge, at: 100)); f.runtime.pulse()
        XCTAssertFalse(f.runtime.frames(for: newcomer).contains { $0.source == .batteryHealth })
        XCTAssertEqual(f.source(.batteryHealth).starts, 2)
        f.complete(.batteryHealth, result(.batteryHealth, at: 100)); f.runtime.pulse()
        XCTAssertEqual(f.runtime.frames(for: newcomer).first { $0.source == .batteryHealth }?.samples.first?.capturedAt, 100)
        f.runtime.shutdown()
    }
    func testR2HarvestReentrantShutdownRefusesRegistrationAndDoesNotLeakPulse() {
        let f = Fixture(); var stop = false
        _ = f.subscribe(.cpu) { _ in if stop { f.runtime.shutdown() } }
        f.runtime.pulse(); f.complete(.cpuFast, result(.cpuFast)); stop = true
        let next = f.runtime.subscribe(category: .cpu) { _ in }
        XCTAssertNil(next, "pre-registration harvest callback stopped runtime")
        XCTAssertTrue(f.runtime.isStopped); XCTAssertEqual(f.pulseStops, 1)
        XCTAssertEqual(f.service.diagnostics(.cpuFast).requests, 0)
        f.runtime.shutdown()
    }
    func testR4FanoutUsesRegisteredFastIntervalAndExistingStaleNeverBecomesCurrent() {
        let f = Fixture()
        var intervals = Dictionary(uniqueKeysWithValues: SourceID.allCases.map { ($0.rawValue, max(20, SourceCapability.forSource($0).minimumInterval)) })
        XCTAssertTrue(f.runtime.configure(intervals: intervals))
        var received: [[MonitoringDelivery]] = []
        let donor = f.subscribe(.cpu) { received.append($0) }; f.runtime.pulse()
        f.complete(.cpuFast, result(.cpuFast)); f.runtime.pulse()
        f.now = 11; let recipient = f.subscribe(.cpu) { received.append($0) }
        intervals[SourceID.cpuFast.rawValue] = 2; XCTAssertTrue(f.runtime.configure(intervals: intervals))
        f.now = 14.001; received.removeAll(); f.runtime.pulse()
        XCTAssertFalse(received.isEmpty, "Core stale publication must fan out")
        for token in [donor, recipient] {
            XCTAssertEqual(f.runtime.frames(for: token).first?.samples.first?.state, .stale(finite(25)))
        }
        for exposure in received { XCTAssertEqual(exposure.first?.samples.first?.state, .stale(finite(25))) }
        let third = f.subscribe(.cpu)
        XCTAssertEqual(f.runtime.frames(for: third).first?.samples.first?.state, .stale(finite(25)))
        f.runtime.shutdown()
    }
    func testR6UnknownFailedAndStaleChargeDoNotSupplySecondAbsence() {
        for mode in 0...2 {
            let f = Fixture(); _ = battery(f)
            f.now = 40; f.runtime.pulse(); f.complete(.batteryCharge, result(.batteryCharge, at: 40, presence: .absent)); f.runtime.pulse()
            f.now = 70; f.runtime.pulse()
            let state: DetailState<ModuleDetail> = mode == 0 ? .available(charge(.unknown)) : mode == 1 ? .unavailable(.failed) : .stale(charge(.absent))
            let d = DetailSample(kind: .batteryCharge, state: state, capturedAt: 70, displayTime: captureWall, completeness: .complete)!
            let sampleState: SampleState = mode == 0 ? .available(finite(50)) : mode == 1 ? .unavailable(.failed) : .stale(finite(50))
            let sample = MetricSample(id: MetricCatalog.standard.resolve("battery.charge")!, unit: .percent,
                state: sampleState, capturedAt: 70, displayTime: captureWall)!
            f.complete(.batteryCharge, MonitoringResult(samples: [sample], details: [d])!); f.runtime.pulse()
            XCTAssertEqual(f.service.diagnostics(.batteryHealth).requests, 1, "only one accepted absence: mode \(mode)")
            let token = f.subscribe(.battery)
            XCTAssertFalse(f.runtime.frames(for: token).contains { $0.source == .batteryHealth }, "unknown evidence cannot revive pre-absence health")
            f.runtime.shutdown()
        }
    }

    func testR2AllEligibleCategoryMembersSeedWithoutReusingInterfaceDetail() {
        let memberships: [(ModuleCategory, Set<SourceID>)] = [(.cpu, [.cpuFast]), (.gpu, [.gpuFast]),
            (.ram, [.memoryFast]), (.disk, [.diskFast, .diskCapacity]), (.network, [.networkFast]),
            (.sensors, [.sensors]), (.battery, [.batteryCharge, .batteryHealth])]
        for (category, members) in memberships {
            let f = Fixture(); let donor = f.subscribe(category)
            if category == .network { f.runtime.setMenuOpen(donor, open: true) }
            var finished: Set<SourceID> = []
            for _ in 0..<4 {
                f.runtime.pulse()
                for source in f.sources where source.starts > 0 && !finished.contains(source.source) {
                    let samples = source.supportedMetrics.map { metric($0.rawValue, 1) }
                    let details = source.supportedDetails.map { DetailSample(kind: $0, state: .unavailable(.unsupported),
                        capturedAt: 10, displayTime: captureWall, completeness: .complete)! }
                    f.complete(source.source, MonitoringResult(samples: samples, details: details)!)
                    finished.insert(source.source)
                }
            }
            f.runtime.pulse(); f.now = 11
            let recipient = f.subscribe(category)
            let expected = f.runtime.frames(for: donor).filter { members.contains($0.source) }
            XCTAssertEqual(Set(expected.map(\.source)), members, "fixture must reach all \(category) sources")
            XCTAssertEqual(f.runtime.frames(for: recipient), expected, "member seed \(category)")
            XCTAssertFalse(f.runtime.frames(for: recipient).contains { $0.source == .networkDetail || $0.source == .processDetail })
            f.runtime.shutdown()
        }
    }

    func testR5ReentrantSubscribeDuringClearCannotSeedRevokedDonorsAcrossRefreshAndWake() {
        for mode in ["scoped", "all", "wake"] {
            let f = Fixture()
            let unrelated = battery(f)
            let preserved = f.runtime.frames(for: unrelated)
            XCTAssertFalse(preserved.isEmpty, "\(mode): unrelated fixture reached accepted data")
            var tokens: [UInt64] = []
            var armed = false
            var enteredClear = false
            var newcomer: UInt64?
            let receive: ([MonitoringDelivery]) -> Void = { frames in
                guard armed, frames.isEmpty, !enteredClear else { return }
                // Guard before subscribe's nested harvest; either donor may notify first.
                enteredClear = true
                for token in tokens {
                    XCTAssertTrue(f.runtime.frames(for: token).isEmpty,
                        "\(mode): every donor must be revoked before first clear callback")
                }
                let starts = f.source(.cpuFast).starts
                newcomer = f.subscribe(.cpu)
                XCTAssertNotNil(newcomer, "\(mode): clear callback created subscription")
                if let newcomer {
                    XCTAssertTrue(f.runtime.frames(for: newcomer).isEmpty,
                        "\(mode): reentrant seed must not expose revoked frame inside callback")
                }
                XCTAssertEqual(f.source(.cpuFast).starts, starts,
                    "\(mode): reentrant seed must not physically acquire")
                for token in tokens {
                    XCTAssertTrue(f.runtime.frames(for: token).isEmpty,
                        "\(mode): nested harvest must not revive donors")
                }
            }
            tokens.append(f.subscribe(.cpu, receive: receive))
            tokens.append(f.subscribe(.cpu, receive: receive))
            f.runtime.pulse(); f.complete(.cpuFast, result(.cpuFast)); f.runtime.pulse()
            let accepted = f.runtime.frames(for: tokens[0])
            XCTAssertEqual(accepted.count, 1, "\(mode): CPU fixture reached accepted data")
            XCTAssertEqual(f.runtime.frames(for: tokens[1]), accepted,
                "\(mode): both donors hold the same accepted frame")
            let starts = f.source(.cpuFast).starts
            f.now = 11; armed = true
            switch mode {
            case "scoped": f.runtime.refresh(tokens[0])
            case "all": f.runtime.refreshAll()
            default: f.runtime.wake(epoch: 1)
            }
            armed = false
            XCTAssertTrue(enteredClear, "\(mode): first clear callback was entered")
            XCTAssertNotNil(newcomer, "\(mode): nested subscription witness")
            let allTokens = tokens + (newcomer.map { [$0] } ?? [])
            for token in allTokens {
                XCTAssertTrue(f.runtime.frames(for: token).isEmpty,
                    "\(mode): revoked frames must remain absent after invalidation returns")
            }
            XCTAssertEqual(f.source(.cpuFast).starts, starts,
                "\(mode): invalidation and seeding do not physically acquire")
            if mode == "scoped" {
                XCTAssertEqual(f.runtime.frames(for: unrelated), preserved,
                    "scoped CPU refresh preserves unrelated accepted battery data")
            }
            f.runtime.pulse()
            XCTAssertEqual(f.source(.cpuFast).starts, starts + 1,
                "\(mode): all consumers share one replacement acquisition")
            f.complete(.cpuFast, result(.cpuFast, at: 11)); f.runtime.pulse()
            for token in allTokens {
                let recovered = f.runtime.frames(for: token)
                XCTAssertEqual(recovered.count, 1, "\(mode): new accepted frame recovers consumer")
                XCTAssertEqual(recovered.first?.samples.first?.capturedAt, 11)
                XCTAssertNotEqual(recovered.first?.acquisitionID, accepted.first?.acquisitionID)
            }
            XCTAssertEqual(f.source(.cpuFast).starts, starts + 1,
                "\(mode): recovery does not duplicate physical acquisition")
            f.runtime.shutdown()
        }
    }

}

// Issue45 prospective presentation contracts; literal expectations preserve caller policies.
extension ModuleDisplayTests {
    func testTemperatureConverterFinitePolicyAndCallerIndependentDomain() {
        for (raw, fahrenheit) in [(-100.0,-148.0),(-50,-58),(0,32),(65.25,149.45),(200,392),(250,482)] {
            XCTAssertEqual(TemperatureUnit.celsius.value(fromCelsius: raw), raw)
            XCTAssertEqual(TemperatureUnit.fahrenheit.value(fromCelsius: raw) ?? .nan, fahrenheit, accuracy: 0.000001)
        }
        for unit in TemperatureUnit.allCases {
            for invalid in [Double.nan, .infinity, -.infinity] { XCTAssertNil(unit.value(fromCelsius: invalid)) }
        }
        XCTAssertNil(TemperatureUnit.fahrenheit.value(fromCelsius: .greatestFiniteMagnitude))
        XCTAssertEqual(TemperatureUnit.celsius.value(fromCelsius: .greatestFiniteMagnitude), .greatestFiniteMagnitude)
        XCTAssertEqual(TemperatureUnit.celsius.value(fromCelsius: -0.0)?.sign, .minus)
    }
    func testTemperatureMenuPrecisionTiesSignedZeroAndInvalidFormatting() {
        let rows: [(Double,String,String)] = [(-100,"-100 °C","-148 °F"),(-0.0,"0 °C","32 °F"),
            (-0.25,"0 °C","32 °F"),(65.25,"65 °C","149 °F"),(200,"200 °C","392 °F"),(250,"250 °C","482 °F")]
        for (raw,c,f) in rows {
            XCTAssertEqual(Fmt.temperature(raw, unit: .celsius), c)
            XCTAssertEqual(Fmt.celsius(raw), c)
            XCTAssertEqual(Fmt.temperature(raw, unit: .fahrenheit), f)
        }
        for unit in TemperatureUnit.allCases {
            for raw in [Double?.none, Double.nan, Double.infinity, -Double.infinity] { XCTAssertEqual(Fmt.temperature(raw, unit: unit), "–") }
        }
        XCTAssertEqual(Fmt.temperature(.greatestFiniteMagnitude, unit: .fahrenheit), "–")
    }
    func testTemperatureSensorsPureStatusDefensiveBoundaries() {
        let cases: [(Double,String,String)] = [(-100.01,"–","–"),(-100,"-100°C","-148°F"),
            (-50,"-50°C","-58°F"),(-0.5,"-1°C","31°F"),(-0.0,"0°C","32°F"),
            (65.25,"65°C","149°F"),(200,"200°C","392°F"),(200.01,"–","–"),(250,"–","–")]
        for (raw,c,f) in cases {
            XCTAssertEqual(SensorsModule.temperatureStatus(raw,unit: .celsius),c,"Raw Celsius: \(raw)")
            XCTAssertEqual(SensorsModule.temperatureStatus(raw,unit: .fahrenheit),f,"Raw Celsius: \(raw)")
        }
        for unit in TemperatureUnit.allCases {
            for raw in [Double?.none, Double.nan, Double.infinity, -Double.infinity,
                        Double.greatestFiniteMagnitude, -Double.greatestFiniteMagnitude] {
                XCTAssertEqual(SensorsModule.temperatureStatus(raw,unit: unit),"–")
            }
        }
    }
    func testTemperatureSensorsAcceptedDetailRenderWithinCoreLimits() throws {
        let spy = SpyDriver(), module = SensorsModule(driver: SpyDriver())
        let cases: [(Double,String,String,String)] = [(-39.99,"-40°C","-40°F","-40 °F"),
            (-0.5,"-1°C","31°F","31 °F"),(65.25,"65°C","149°F","149 °F"),
            (149.99,"150°C","302°F","302 °F")]
        for (raw,c,f,menu) in cases {
            let accepted = try XCTUnwrap(SensorsDetail(hidCapability: .available, cpuMaximum: finite(raw), cpuAverage: nil, ssd: nil, battery: nil, fans: []))
            let frames = [frame(.sensors,.sensors,.sensors(accepted))]
            XCTAssertEqual(module.render(frames, temperatureUnit: .celsius).barText,c)
            let rendered = module.render(frames, temperatureUnit: .fahrenheit)
            XCTAssertEqual(rendered.barText,f)
            XCTAssertTrue(rendered.menuRows.contains("CPU (max)\t" + menu))
            XCTAssertEqual(SensorsModule(driver: spy).renderAccepted(frames, temperatureUnit: .fahrenheit)?.barText,f)
        }
        XCTAssertTrue(spy.calls.isEmpty)
    }
    func testTemperatureSensorsCoreBoundaryRejectionIsUnchanged() {
        for raw in [-100.01,-100,-50,-40,150,200,200.01,250] {
            XCTAssertNil(SensorsDetail(hidCapability: .available, cpuMaximum: finite(raw), cpuAverage: nil, ssd: nil, battery: nil, fans: []),"Core strict (-40,150): \(raw)")
        }
    }
    func testTemperatureEverySensorRowStaleFanAndUnavailableSemantics() {
        let module = SensorsModule(driver: SpyDriver())
        let rendered = module.render([frame(.sensors,.sensors,state: .stale(sensorsPayload()))], temperatureUnit: .fahrenheit)
        XCTAssertEqual(rendered.barText,"149°F")
        XCTAssertEqual(rendered.menuRows,["Temperature:","CPU (max)\t149 °F","CPU (average)\t140 °F","SSD\t105 °F","Battery\t86 °F","-","Fans:","Fan 1\t0 / 6000 RPM","Fan 2\t2346 RPM","Status\tstale"])
        let unavailable = module.render([frame(.sensors,.sensors,sensorsPayload(hid: .unavailable))], temperatureUnit: .fahrenheit)
        XCTAssertEqual(unavailable.barText,"–")
        XCTAssertTrue(unavailable.menuRows.contains("Sensors\tunavailable"))
        XCTAssertTrue(unavailable.menuRows.contains("Fan 2\t2346 RPM"))
    }
    func testTemperatureActualWidgetFontCoversBothUnitEndpoints() {
        let widget = SensorsModule(driver: SpyDriver()).widget
        let width = WidgetStyle.width(for: widget) - WidgetStyle.padding
        for text in ["-100°C","-148°F","200°C","392°F"] {
            XCTAssertGreaterThanOrEqual(width, WidgetStyle.textWidth(text, WidgetStyle.valueFont), text)
        }
        if case .labeled(let label, let template) = widget { XCTAssertEqual(label,"TMP"); XCTAssertEqual(template,"-100°C") }
        else { XCTFail("Sensors must retain labeled widget") }
    }
}

// Issue48 prospective contracts: pure seams remain reachable without menu/command wiring.
extension ModuleDisplayTests {
    func testNetworkConverterFiniteNonnegativeAndOverflowPolicy() {
        XCTAssertEqual(NetworkUnit.allCases.map(\.rawValue), ["bytes", "bits"])
        XCTAssertEqual(NetworkUnit.bytes.spokenName, "Bytes per second")
        XCTAssertEqual(NetworkUnit.bits.spokenName, "Bits per second")
        for (raw, bits) in [(0.0,0.0),(125,1000),(124.9375,999.5),(1e18,8e18)] {
            XCTAssertEqual(NetworkUnit.bytes.value(fromBytesPerSecond: raw),raw)
            XCTAssertEqual(NetworkUnit.bits.value(fromBytesPerSecond: raw),bits)
        }
        for unit in NetworkUnit.allCases {
            for raw in [-1,Double.nan,Double.infinity,-Double.infinity] {
                XCTAssertNil(unit.value(fromBytesPerSecond: raw))
            }
        }
        XCTAssertNil(NetworkUnit.bits.value(fromBytesPerSecond: .greatestFiniteMagnitude))
        let safe = Double.greatestFiniteMagnitude / 16
        XCTAssertEqual(NetworkUnit.bits.value(fromBytesPerSecond: safe),Double.greatestFiniteMagnitude / 2)
        XCTAssertEqual(NetworkUnit.bytes.value(fromBytesPerSecond: .greatestFiniteMagnitude),.greatestFiniteMagnitude)
    }
    func testNetworkLiteralRatesPreserveDistinctModuleRoundingAndByteNegativeClamp() {
        let cases: [(Double,String,String)] = [(0,"0 B/s","0 b/s"),(125,"125 B/s","1 Kb/s"),
            (124.875,"124 B/s","999 b/s"),(124.9375,"124 B/s","999 b/s"),
            (1250,"1 KB/s","10 Kb/s"),(12500,"12 KB/s","0.1 Mb/s"),
            (125000,"0.1 MB/s","1.0 Mb/s"),(125000000,"125.0 MB/s","1.0 Gb/s"),
            // Rounding never spills into a fourth digit: 999.95 moves up a unit instead.
            (124_993_749,"125.0 MB/s","999.9 Mb/s"),(999_949_999,"999.9 MB/s","8.0 Gb/s"),(999_950_000,"1.0 GB/s","8.0 Gb/s"),
            (124_993_749_999,"125.0 GB/s","999.9 Gb/s"),(999_949_999_999,"999.9 GB/s","999+ Gb/s"),
            (999_950_000_000,"999+ GB/s","999+ Gb/s"),(1e18,"999+ GB/s","999+ Gb/s")]
        for (raw,bytes,bits) in cases {
            XCTAssertEqual(Fmt.rate(raw),bytes)
            XCTAssertEqual(Fmt.rate(raw,unit: .bytes),bytes)
            XCTAssertEqual(Fmt.rate(raw,unit: .bits),bits)
        }
        XCTAssertEqual(Fmt.rate(-1),"0 B/s"); XCTAssertEqual(Fmt.rate(-1,unit: .bytes),"0 B/s")
        XCTAssertEqual(Fmt.rate(-1,unit: .bits),"–")
        for unit in NetworkUnit.allCases {
            for raw in [Double.nan,.infinity,-.infinity] { XCTAssertEqual(Fmt.rate(raw,unit: unit),"–") }
        }
        XCTAssertEqual(Fmt.rate(.greatestFiniteMagnitude,unit: .bits),"–")
        XCTAssertEqual(Fmt.rate(.greatestFiniteMagnitude,unit: .bytes),Fmt.rate(.greatestFiniteMagnitude),"Existing huge finite byte text stays compatible")
    }
    func testNetworkAcceptedStaleRowsMetricFallbackTotalsAndDriverRemainRaw() throws {
        let spy = SpyDriver(), module = NetworkModule(driver: SpyDriver())
        let payload = try XCTUnwrap(NetworkTrafficDetail(downRate: finite(1250),upRate: finite(125000),totalIn: 1_000_000,totalOut: 2_000_000,coverage: .complete))
        let frames = [frame(.networkFast,.networkTraffic,state: .stale(.networkTraffic(payload))),frame(.networkDetail,.networkInterface,interface(),id: 2)]
        let rendered = module.render(frames,networkUnit: .bits)
        XCTAssertEqual(rendered.barLines,["↓ 10 Kb/s","↑ 1.0 Mb/s"])
        XCTAssertEqual(rendered.menuRows,["Network:","Interface\tWi-Fi (en0)","Local IP\t192.0.2.1","-","Download\t10 Kb/s","Upload\t1.0 Mb/s","Total in (since launch)\t1 MB","Total out (since launch)\t2 MB","Status\tstale"])
        XCTAssertEqual(NetworkModule(driver: spy).renderAccepted(frames,networkUnit: .bits)?.barLines,["↓ 10 Kb/s","↑ 1.0 Mb/s"])
        let missing = try XCTUnwrap(NetworkTrafficDetail(downRate: nil,upRate: nil,totalIn: 1_000_000,totalOut: 2_000_000,coverage: .complete))
        let fallback = module.render([frame(.networkFast,.networkTraffic,.networkTraffic(missing),metrics: [("network.download-rate",125),("network.upload-rate",12500)])],networkUnit: .bits)
        XCTAssertTrue(fallback.menuRows.contains("Download\t1 Kb/s")); XCTAssertTrue(fallback.menuRows.contains("Upload\t0.1 Mb/s"))
        XCTAssertEqual(fallback.barLines,["↓ –","↑ –"],"Missing detail rates retain status dashes even with metric fallback")
        for state in [DetailState<ModuleDetail>.measuring,.unavailable(.failed)] {
            XCTAssertEqual(module.render([frame(.networkFast,.networkTraffic,state: state)],networkUnit: .bits).barLines,["↓ –","↑ –"])
        }
        XCTAssertEqual(frames.first?.details.first?.state,.stale(.networkTraffic(payload)))
        XCTAssertTrue(spy.calls.isEmpty)
    }
    /// The item is sized for real readings, and every text the formatter can produce fits it.
    func testNetworkItemIsCompactAndFitsEveryPossibleRate() {
        let widget = NetworkModule(driver: SpyDriver()).widget
        guard case .stacked = widget else { return XCTFail("Network retains stacked widget") }
        let content = WidgetStyle.width(for: widget) - WidgetStyle.padding
        let realistic = WidgetStyle.textWidth("↓ 888.8 MB/s", WidgetStyle.valueFont)
        XCTAssertLessThanOrEqual(content, realistic + 4, "No room reserved for impossible rates")
        var values: [Double] = [0, 999, 999.9, 1_000, 99_999, 100_000, .greatestFiniteMagnitude / 16, 1e18]
        for scale in [1e6, 1e9, 1e12] {
            for mantissa in [0.1, 0.88888, 0.99994, 0.99995, 0.999999, 1, 1.25, 8.8888, 88.888, 99.99, 124.99, 888.88, 999.94, 999.95] {
                values.append(mantissa * scale)
            }
        }
        for unit in NetworkUnit.allCases {
            for value in values {
                let text = Fmt.rate(value, unit: unit)
                for arrow in ["↓", "↑"] {
                    XCTAssertLessThanOrEqual(WidgetStyle.textWidth(arrow + " " + text, WidgetStyle.valueFont), content,
                                             "\(unit) \(value) -> \(text) is clipped")
                }
            }
        }
    }
}

extension ModuleDisplayTests {
    func testNetworkImpossibleRatesShowAsOverLimitAndTotalsStayExact() throws {
        let module = NetworkModule(driver: SpyDriver())
        for (raw,bytes,bits) in [(1e18,"999+ GB/s","999+ Gb/s"),
                                 (2e18,"999+ GB/s","999+ Gb/s")] {
            let payload = try XCTUnwrap(NetworkTrafficDetail(downRate: finite(raw),upRate: finite(0),totalIn: 1_000_000,totalOut: 2_000_000,coverage: .complete))
            let frames = [frame(.networkFast,.networkTraffic,.networkTraffic(payload))]
            XCTAssertEqual(module.render(frames,networkUnit: .bytes).barLines,["↓ " + bytes,"↑ 0 B/s"])
            let rendered = module.render(frames,networkUnit: .bits)
            XCTAssertEqual(rendered.barLines,["↓ " + bits,"↑ 0 b/s"])
            XCTAssertTrue(rendered.menuRows.contains("Total in (since launch)\t1 MB"))
            XCTAssertTrue(rendered.menuRows.contains("Total out (since launch)\t2 MB"))
        }
    }
}

private extension FakeSource {
    var starts: Int { startTimes.count }
}

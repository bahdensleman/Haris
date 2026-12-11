import XCTest
import Foundation
import Darwin
import BatteryBarCore
@testable import BatteryBarPlatform

// All input values below are synthetic. No default module initializer or live factory.
final class ModuleNativeReaderTests: XCTestCase {
    private let wall = Date(timeIntervalSince1970: 100)
    private func number(_ value: Double?) -> FiniteNumber? { value.flatMap(FiniteNumber.init) }
    private func n(_ value: Double) -> NativeValue { .number(NSNumber(value: value)) }
    private func bytes<T>(_ value: T) -> Data { var v = value; return withUnsafeBytes(of: &v) { Data($0) } }
    private func equal<T: Equatable>(_ actual: T, _ expected: T, _ id: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual, expected, id, file: file, line: line)
    }
    private func expected(_ fields: [(String, MetricUnit, SampleState)] = [],
                          kind: DetailKind? = nil, detail: ModuleDetail? = nil,
                          state: DetailState<ModuleDetail>? = nil, partial: Bool = false,
                          capture: Double = 2) -> SourceOutcome {
        let samples = fields.map { MetricSample(id: MetricCatalog.standard.resolve($0.0)!, unit: $0.1,
                                                state: $0.2, capturedAt: capture, displayTime: wall)! }
        let details = kind.map { [DetailSample(kind: $0, state: state ?? .available(detail!),
                                               capturedAt: capture, displayTime: wall,
                                               completeness: partial ? .partial : .complete)!] } ?? []
        return .result(MonitoringResult(samples: samples, details: details)!)
    }
    private func read(_ fixture: Fixture, _ source: SourceID, metrics: [String] = [],
                      detail: DetailKind? = nil, state: ModuleProposedState = .unchanged,
                      capture: Double = 2, cancelled: Bool = false) -> ModuleAcquisitionCandidate {
        let request = RichAcquisitionRequest(source: source, acquisitionID: 71, generation: 9,
            metrics: Set(metrics.map { MetricCatalog.standard.resolve($0)! }), details: Set(detail.map { [$0] } ?? []))!
        return fixture.reader.read(request, state: state, capture: capture, wall: wall, cancelled: { cancelled })
    }
    private func entry(_ fixture: Fixture, _ event: String, _ id: String) {
        equal(fixture.events.contains(event), true, id + ".body-entry")
    }
    private func cleanup(_ fixture: Fixture, acquired: String, expected: [String], _ id: String) {
        if fixture.events.contains(acquired) {
            equal(fixture.events.filter { $0.hasPrefix("release:") || $0.hasPrefix("free:") || $0.hasPrefix("close:") }.sorted(), expected.sorted(), id + ".cleanup")
        } else { XCTFail("Not reached: " + id + ".cleanup: no acquisition reached") }
    }

    private final class Fixture {
        var allowed: Set<String>
        var events: [String] = []
        var cpu = NativeCPUBuffer(token: 20, cpuCount: 1, cellCount: 4)
        var cpuCells: [UInt32] = [10,10,70,10]
        var vm = NativeVMStatistics(pageSize: 4, total: 100, internalPages: 10, purgeable: 2, wired: 3, compressed: 2, externalPages: 5, returnedBytes: MemoryLayout<vm_statistics64>.size)
        var loads: [Double] = [0, 2, 3]
        var scalars: [String: Data] = [:]
        var route = Data(); var routeSizes: [Int] = []; var routeReads: [NativeBufferRead] = []
        var diskIdentity: UInt64 = 501
        /// Per-entry registry identities; an entry not listed has `diskIdentity`.
        var identities: [UInt64: UInt64] = [:]
        var entries: [UInt64] = [11]
        var properties: [String: NativeValue] = [:]
        var powerSources: [UInt64]? = [31]
        var power: NativeValue? = .dictionary(["Type": .string("InternalBattery"), "Current Capacity": .number(50), "Max Capacity": .number(100)])
        var adapter: NativeValue?
        var volumeValues: NativeVolumeValues? = .init(total: 100, importantAvailable: 30, available: 20)
        var volumeImportant: [Bool] = []
        var fs: NativeStatFS? = .init(blocks: 25, availableBlocks: 5, blockSize: 4)
        var addresses: [NativeInterfaceAddress]? = []
        var global: NativeValue? = .dictionary([:]); var interfaces: [NativeSCInterface]? = []
        var hid: [UInt64] = []; var temperatures: [UInt64: Double] = [:]; var names: [UInt64: String] = [:]
        var hidClientOK = true; var smcOpenOK = true; var smcReplies: [NativeBufferRead] = []
        var shellData: Data? = Data()
        var shellArguments: [[String]] = []
        var shellOutput: (([String]) -> Data?)?
        var onCPUInfo: (() -> Void)?
        // Fault injection defaults preserve all earlier synthetic fixture behavior.
        var cpuInfoOK = true; var copyCPUOK = true; var vmInfoOK = true
        var powerItemOK = true; var hidLibraryOK = true; var hidServicesOK = true
        var smcServiceOK = true; var hidServiceOwners: [UInt64] = []
        var home: String? = "/Users/fixture"
        lazy var reader = ModuleNativeReaders(operations: operations(), home: home)
        init(_ allowed: Set<String>) { self.allowed = allowed }
        func call(_ name: String, _ event: String? = nil) {
            precondition(allowed.contains(name), "Unexpected synthetic primitive: " + name)
            events.append(event ?? name)
        }
        func operations() -> NativeOperations {
            NativeOperations(host: { self.call("host"); return 7 },
                releaseHost: { self.call("releaseHost", "release:host:\($0)") },
                cpuInfo: { _ in self.call("cpuInfo"); self.onCPUInfo?(); return self.cpuInfoOK ? self.cpu : nil },
                copyCPU: { _, count in self.call("copyCPU", "copyCPU:\(count)"); return self.copyCPUOK ? self.cpuCells : nil },
                releaseCPU: { self.call("releaseCPU", "release:vm:\($0):\($1)") },
                vmInfo: { _ in self.call("vmInfo"); return self.vmInfoOK ? self.vm : nil },
                loadAverage: { self.call("loadAverage"); return self.loads },
                sysctlSize: { key in self.call("sysctlSize", "size:" + key); return key == "route" ? (self.routeSizes.isEmpty ? self.route.count : self.routeSizes.removeFirst()) : self.scalars[key]?.count },
                sysctlRead: { key, count in self.call("sysctlRead", "read:" + key + ":\(count)"); if key == "route" { return self.routeReads.isEmpty ? .success(self.route, returnedLength: self.route.count) : self.routeReads.removeFirst() }; return self.scalars[key].map { .success($0, returnedLength: $0.count) } ?? .failure },
                ioEntry: { path in self.call("ioEntry", "entry:" + path); return 9 },
                ioChildren: { _, plane in self.call("ioChildren", "children:" + plane); return 10 },
                ioIterator: { name in self.call("ioIterator", "iterator:" + name); return 10 },
                ioNext: { _ in self.call("ioNext"); return self.entries.isEmpty ? nil : self.entries.removeFirst() },
                ioIdentity: { entry in self.call("ioIdentity"); return self.identities[entry] ?? self.diskIdentity },
                ioProperty: { entry, key in self.call("ioProperty", "property:\(entry):" + key); return self.properties["\(entry):" + key].map { NativeOwnedValue(1000000 + entry, $0) } },
                release: { self.call("release", "release:\($0)") },
                powerSnapshot: { self.call("powerSnapshot"); return 30 },
                powerList: { _ in self.call("powerList"); return self.powerSources.map { (32, $0.count) } },
                powerItem: { _, i in self.call("powerItem"); return self.powerItemOK ? self.powerSources?[i] : nil },
                powerDescription: { _, _ in self.call("powerDescription"); return self.power },
                powerAdapter: { self.call("powerAdapter"); return self.adapter },
                volume: { important in self.call("volume"); self.volumeImportant.append(important); return important ? self.volumeValues : self.volumeValues.map { .init(total: $0.total, importantAvailable: nil, available: $0.available, name: $0.name) } }, statFS: { self.call("statFS"); return self.fs },
                interfaceList: { self.call("interfaceList"); return self.addresses.map { (40, $0.isEmpty ? nil : UInt64(1)) } },
                interfaceRead: { cursor in self.call("interfaceRead"); return self.addresses?[Int(cursor)-1] },
                interfaceNext: { cursor in self.call("interfaceNext"); return Int(cursor) < (self.addresses?.count ?? 0) ? cursor+1 : nil },
                freeInterfaces: { self.call("freeInterfaces", "free:\($0)") },
                numericAddress: { _ in self.call("numericAddress"); return "192.0.2.1" },
                scGlobal: { self.call("scGlobal"); return self.global.map { NativeOwnedValue(41, $0) } },
                scInterfaces: { self.call("scInterfaces"); return self.interfaces.map { (42, $0.count) } },
                scInterface: { _, i in self.call("scInterface"); return self.interfaces?[i] },
                hidOpen: { self.call("hidOpen"); return self.hidLibraryOK ? 50 : nil },
                hidCreateClient: { _ in self.call("hidCreateClient"); return self.hidClientOK ? 51 : nil },
                hidServices: { _ in self.call("hidServices"); return self.hidServicesOK ? (self.hidServiceOwners.isEmpty ? 52 : self.hidServiceOwners.removeFirst(), self.hid.count) : nil },
                hidItem: { _, i in self.call("hidItem"); return self.hid[i] },
                hidName: { service in self.call("hidName"); return self.names[service].map { NativeOwnedValue(1000 + service, .string($0)) } },
                hidEvent: { service in self.call("hidEvent", "event:\(service)"); return service + 100 },
                hidTemperature: { event in self.call("hidTemperature"); return self.temperatures[event - 100] ?? .nan },
                hidCloseLibrary: { self.call("hidCloseLibrary", "close:library:\($0)") },
                smcService: { self.call("smcService"); return self.smcServiceOK ? 60 : nil },
                smcOpen: { _ in self.call("smcOpen"); return self.smcOpenOK ? 61 : nil },
                smcCall: { _, input in self.call("smcCall", "smcCall:\(input.count)"); return self.smcReplies.isEmpty ? .failure : self.smcReplies.removeFirst() },
                smcClose: { self.call("smcClose", "close:smc:\($0)") },
                shell: { path, args, timeout, cap in
                    self.call("shell", "shell:" + path + ":\(timeout):\(cap)")
                    self.shellArguments.append(args)
                    return self.shellOutput.map { $0(args) } ?? self.shellData
                })
        }
    }
    private let cpuOps: Set<String> = ["host", "releaseHost", "cpuInfo", "copyCPU", "releaseCPU", "loadAverage", "ioEntry", "ioChildren", "sysctlSize", "sysctlRead", "ioIterator", "ioNext", "ioIdentity", "ioProperty", "release"]
    private let ioOps: Set<String> = ["ioIterator", "ioNext", "ioIdentity", "ioProperty", "release"]
    private let memOps: Set<String> = ["host", "releaseHost", "vmInfo", "sysctlSize", "sysctlRead"]
    private let sensorOps: Set<String> = ["hidOpen", "hidCreateClient", "hidServices", "hidItem", "hidName", "hidEvent", "hidTemperature", "hidCloseLibrary", "release", "smcService", "smcOpen", "smcCall", "smcClose"]
    private func healthFallbackFixture() -> Fixture {
        let f = Fixture(ioOps.union(["shell", "powerSnapshot", "powerList", "powerItem", "powerDescription"]))
        f.properties["11:NominalChargeCapacity"] = .number(4700)
        f.properties["11:DesignCapacity"] = .number(5000)
        f.properties["11:BatteryInstalled"] = .number(NSNumber(value: true))
        f.properties["11:IsPresent"] = .number(NSNumber(value: true))
        return f
    }
    private func assertHealthFallback(_ f: Fixture, condition: String?, _ id: String,
                                      file: StaticString = #filePath, line: UInt = #line) {
        let outcome = read(f, .batteryHealth, metrics: ["battery.health", "battery.cycles"], detail: .batteryHealth).outcome
        guard case .result(let result) = outcome else {
            XCTFail("\(id): expected a field-level fallback result, got \(outcome)", file: file, line: line)
            return
        }
        XCTAssertEqual(result.samples.first { $0.id.rawValue == "battery.health" }?.state,
                       .available(number(94)!), id + ".fallback-capacity", file: file, line: line)
        XCTAssertEqual(result.samples.first { $0.id.rawValue == "battery.cycles" }?.state,
                       .unavailable(.failed), id + ".cycles-unavailable", file: file, line: line)
        if case .available(.batteryHealth(let health))? = result.details.first?.state {
            XCTAssertNil(health.cycles, id, file: file, line: line)
            XCTAssertEqual(health.rawCondition, condition, id + ".condition", file: file, line: line)
        } else { XCTFail(id + ".missing-health-detail", file: file, line: line) }
    }
    private func gpu(_ device: NativeValue?, renderer: NativeValue? = .number(25), tiler: NativeValue? = .number(30), cores: NativeValue? = .number(8), memory: NativeValue? = .number(0), model: String = "Fixture GPU") -> Fixture {
        let f = Fixture(ioOps)
        var perf: [String: NativeValue] = [:]
        perf["Device Utilization %"] = device; perf["Renderer Utilization %"] = renderer
        perf["Tiler Utilization %"] = tiler; perf["In use system memory"] = memory
        f.properties = ["11:PerformanceStatistics": .dictionary(perf), "11:model": .string(model)]
        f.properties["11:gpu-core-count"] = cores
        return f
    }
    private func gpuExpected(_ device: Double?, renderer: Double? = 25, tiler: Double? = 30,
                             cores: UInt32? = 8, memory: UInt64? = 0, model: String? = "Fixture GPU", partial: Bool = false) -> SourceOutcome {
        expected([("gpu.usage", .percent, device.map { .available(number($0)!) } ?? .unavailable(.failed))],
                 kind: .gpu, detail: .gpu(GPUDetail(model: model, cores: cores, devicePercent: number(device),
                    rendererPercent: number(renderer), tilerPercent: number(tiler), memoryBytes: memory)!), partial: partial)
    }

    func testInjectedScalarDomainsGPUAndUnsignedBridges() {
        let cases: [(String, Double, Double?)] = [("zero",0,0),("hundred",100,100),("fraction",12.75,12.75),("negative",-Double.leastNonzeroMagnitude,nil),("above",100.nextUp,nil),("nan",.nan,nil),("infinity",.infinity,nil)]
        for (name, raw, valid) in cases {
            for field in ["device", "renderer", "tiler"] {
                let f = gpu(field == "device" ? n(raw) : n(20), renderer: field == "renderer" ? n(raw) : n(25), tiler: field == "tiler" ? n(raw) : n(30))
                let actual = read(f, .gpuFast, metrics: ["gpu.usage"], detail: .gpu)
                equal(actual.outcome, gpuExpected(field == "device" ? valid : 20, renderer: field == "renderer" ? valid : 25, tiler: field == "tiler" ? valid : 30), "NR04b.gpu.\(field).\(name)")
                entry(f, "iterator:IOAccelerator", "NR04b.gpu.\(field).\(name)")
            }
        }
        let unsigned: [(String, NSNumber, UInt64?)] = [("max",NSNumber(value: UInt64.max),UInt64.max),("negative",-1,nil),("fraction",1.5,nil),("boolean",NSNumber(value:true),nil),("nan",NSNumber(value:Double.nan),nil),("infinity",NSNumber(value:Double.infinity),nil),("2pow64",NSNumber(value:18446744073709551616.0),nil),("zero",0,0)]
        for (name, raw, valid) in unsigned {
            let f = gpu(nil, memory: .number(raw))
            equal(read(f,.gpuFast,metrics:["gpu.usage"],detail:.gpu).outcome,gpuExpected(nil,memory:valid),"NR04b.unsigned.memory.\(name)")
            entry(f,"iterator:IOAccelerator","NR04b.unsigned.memory.\(name)")
        }
        for (name, raw, valid) in [("zero",NSNumber(value:0),nil),("max",NSNumber(value:UInt32.max),UInt32.max),("overflow",NSNumber(value:UInt64(UInt32.max)+1),nil),("fraction",NSNumber(value:1.5),nil),("bool",NSNumber(value:true),nil)] as [(String,NSNumber,UInt32?)] {
            let f=gpu(n(20),cores:.number(raw))
            equal(read(f,.gpuFast,metrics:["gpu.usage"],detail:.gpu).outcome,gpuExpected(20,cores:valid),"NR04b.gpu.cores.\(name)")
        }
        let missing=gpu(nil)
        equal(read(missing,.gpuFast,metrics:["gpu.usage"],detail:.gpu).outcome,gpuExpected(nil),"NR04.gpu.independent-model")
        let absent=gpu(nil); absent.entries=[]
        equal(read(absent,.gpuFast,metrics:["gpu.usage"],detail:.gpu).outcome,.failed(.readFailed),"NR04.gpu.no-accelerator.control")
        entry(absent,"iterator:IOAccelerator","NR04.gpu.no-accelerator")
    }

    func testInjectedScalarDomainsChargeAndHealth() {
        let ops:Set<String>=["powerSnapshot","powerList","powerItem","powerDescription","release","powerAdapter","ioIterator","ioNext","ioProperty"]
        let cases:[(String,Int64?,Int64?,Double?)]=[("zero",0,100,0),("round",99,200,50),("100point4",1004,1000,100),("150",150,100,100),("200",200,100,100),("200point01",20001,10000,nil),("negative",-1,100,nil),("maxzero",1,0,nil),("maxnegative",1,-1,nil),("missing",nil,100,nil)]
        for (name,cur,max,pct) in cases {
            let f=Fixture(ops)
            var desc:[String:NativeValue]=["Type":.string("InternalBattery")]
            desc["Current Capacity"]=cur.map{.number(NSNumber(value:$0))}; desc["Max Capacity"]=max.map{.number(NSNumber(value:$0))}
            f.power = .dictionary(desc)
            let actual=read(f,.batteryCharge,metrics:["battery.charge"],detail:.batteryCharge)
            equal(actual.outcome,expected([("battery.charge",.percent,pct.map{.available(number($0)!)} ?? .unavailable(.failed))],kind:.batteryCharge,detail:.batteryCharge(BatteryChargeDetail(presence:.present,chargePercent:number(pct),charging:nil)!)),"NR04b.charge.\(name)")
            entry(f,"powerSnapshot","NR04b.charge.\(name)")
            cleanup(f,acquired:"powerSnapshot",expected:["release:32","release:30","release:10","release:11"],"NR03.iops.\(name)")
        }
        for (name,sources,desc,presence) in [("absent",[UInt64](),Optional<NativeValue>.none,BatteryPresence.absent),("description-failed",[31],nil,.unknown),("enumeration-failed",nil,nil,.unknown)] as [(String,[UInt64]?,NativeValue?,BatteryPresence)] {
            let f=Fixture(ops); f.powerSources=sources; f.power=desc
            equal(read(f,.batteryCharge,metrics:["battery.charge"],detail:.batteryCharge).outcome,expected([("battery.charge",.percent,.unavailable(.failed))],kind:.batteryCharge,detail:.batteryCharge(BatteryChargeDetail(presence:presence,chargePercent:nil,charging:nil)!)),"NR04.charge.\(name)")
            cleanup(f,acquired:"powerSnapshot",expected:sources == nil ? ["release:30"] : ["release:32","release:30"],"LC.iops.\(name)")
        }
        for (name,raw,valid) in [("zero","0",UInt32(0)),("max","100000",100000),("negative","-1",nil),("overflow","100001",nil),("fraction","1.5",nil),("wrong-type","\"4\"",nil),("null","null",nil)] as [(String,String,UInt32?)] {
            let f=Fixture(["shell","powerSnapshot","powerList","powerItem","powerDescription","release","ioIterator","ioNext","ioProperty"])
            f.shellData=Data("{\"SPPowerDataType\":[{\"_name\":\"spbattery_information\",\"sppower_battery_health_info\":{\"sppower_battery_cycle_count\":\(raw),\"sppower_battery_health\":\"Good\",\"sppower_battery_health_maximum_capacity\":\"100%\"}}]}".utf8)
            equal(read(f,.batteryHealth,metrics:["battery.cycles","battery.health"],detail:.batteryHealth).outcome,expected([("battery.cycles",.count,valid.map{.available(number(Double($0))!)} ?? .unavailable(.failed)),("battery.health",.percent,.available(number(100)!))],kind:.batteryHealth,detail:.batteryHealth(BatteryHealthDetail(presence:.present,cycles:valid,rawCondition:"Good",rawMaximumCapacity:"100%",capacitySource:.macOS)!)),"NR04b.health.\(name)")
            entry(f,"shell:/usr/sbin/system_profiler:10.0:1048576","NR04b.health.\(name)")
        }
        for (name,data) in [("nan",Data("{\"SPPowerDataType\":[NaN]}".utf8)),("infinity",Data("{\"SPPowerDataType\":[Infinity]}".utf8)),("missing-section",Data("{}".utf8)),("tool",nil)] as [(String,Data?)] {
            let f=healthFallbackFixture();f.shellData=data
            assertHealthFallback(f, condition: nil, "NR04.health.\(name).control")
            entry(f,"shell:/usr/sbin/system_profiler:10.0:1048576","NR04.health.\(name)")
        }
    }

    // 1.1.1 T8: macOS 27 keeps the battery capacities only under BatteryData.
    func testHealthFallbackReadsCapacitiesFromBatteryDataWhenTheTopLevelLacksThem() {
        let f = healthFallbackFixture()
        f.properties["11:NominalChargeCapacity"] = nil; f.properties["11:DesignCapacity"] = nil
        f.properties["11:BatteryData"] = .dictionary(["NominalChargeCapacity": .number(4700), "DesignCapacity": .number(5000)])
        f.shellData = nil
        assertHealthFallback(f, condition: nil, "T8.battery-data")
    }
    func testHealthFallbackStillPrefersTopLevelCapacities() {
        let f = healthFallbackFixture()
        f.properties["11:BatteryData"] = .dictionary(["NominalChargeCapacity": .number(1000), "DesignCapacity": .number(5000)])
        f.shellData = nil
        assertHealthFallback(f, condition: nil, "T8.top-level-wins")
    }
    func testOnlyTheFourCapacityValuesLeaveBatteryData() {
        XCTAssertEqual(NativePropertyKeys.nested("BatteryData"), ["DesignCapacity", "NominalChargeCapacity", "FullChargeCapacity", "RemainingCapacity"],
                       "BatteryData can hold a serial number; only these four capacities are bridged")
        XCTAssertEqual(NativePropertyKeys.nested("PowerTelemetryData"), ["SystemPowerIn"], "B9: only the Mac's power use")
        XCTAssertEqual(NativePropertyKeys.powerAdapter, ["Watts", "AdapterVoltage", "Current"], "B9 Q3-A: the charger's rating, volts and amps")
        XCTAssertEqual(NativePropertyKeys.nested("Statistics"), ["Bytes (Read)", "Bytes (Write)", "Operations (Read)", "Operations (Write)",
                                                                 "Errors (Read)", "Errors (Write)", "Retries (Read)", "Retries (Write)"],
                       "1.2 disk popover (Issue #353): the operation, error and retry counters join the bytes; nothing else is bridged")
        XCTAssertEqual(NativePropertyKeys.nested("Serial"), [])
    }
    func testTheBatteryDataFilterNeverBridgesTheSerial() {
        let battery: NSDictionary = ["DesignCapacity": NSNumber(value: 5000), "NominalChargeCapacity": NSNumber(value: 4700),
                                     "Serial": "FIXTURE-SERIAL-NOT-REAL", "ManufactureDate": NSNumber(value: 12345)]
        var bridged: [String] = []
        let picked = NativePropertyKeys.pick(battery as CFDictionary, keys: NativePropertyKeys.nested("BatteryData")) { object in
            bridged.append(String(describing: object)); return (object as? NSNumber).map { .number($0) }
        }
        XCTAssertEqual(Set(picked.keys), ["DesignCapacity", "NominalChargeCapacity"])
        XCTAssertEqual(bridged.count, 2, "Only the two capacities are bridged")
        XCTAssertFalse(bridged.contains { $0.contains("SERIAL") }, "The serial is never even bridged")
    }
    /// B9: none of the battery or charger allow-lists reaches an identifier or a free-text label.
    func testNoBatteryOrChargerAllowListBridgesIdentifiers() {
        let hostile = ["Serial", "SerialNumber", "ManufacturerData", "ManufactureDate", "AdapterID", "FamilyCode", "Description", "Name"]
        var registry: [String: Any] = Dictionary(uniqueKeysWithValues: hostile.map { ($0, "FIXTURE-ID-NOT-REAL") })
        for key in ["DesignCapacity", "NominalChargeCapacity", "FullChargeCapacity", "RemainingCapacity", "SystemPowerIn",
                    "Watts", "AdapterVoltage", "Current"] { registry[key] = NSNumber(value: 1) }
        for keys in [NativePropertyKeys.nested("BatteryData"), NativePropertyKeys.nested("PowerTelemetryData"), NativePropertyKeys.powerAdapter] {
            var bridged: [String] = []
            let picked = NativePropertyKeys.pick(registry as NSDictionary as CFDictionary, keys: keys) { object in
                bridged.append(String(describing: object)); return (object as? NSNumber).map { .number($0) }
            }
            XCTAssertEqual(Set(picked.keys), Set(keys), "Every allowed value comes through")
            XCTAssertTrue(Set(picked.keys).isDisjoint(with: hostile), "\(keys)")
            XCTAssertFalse(bridged.contains { $0.contains("FIXTURE-ID") }, "An identifier is never even bridged")
        }
    }

    func testCPUWrapLoadsTopologyAndMachOwnership() {
        let observations: [(String,[UInt32],[UInt32],Double,Double,Double)] = [
            ("idle",[0,0,100,0],[0,0,0,0],0,0,100),
            ("busy",[80,10,0,10],[0,0,0,0],90,10,0),
            ("nice",[10,20,60,10],[0,0,0,0],20,20,60),
            ("wrap",[5,0,5,0],[UInt32.max-4,0,0,0],100.0*10/15,0,100.0*5/15)]
        for (name,current,previous,user,system,idle) in observations {
            let f=Fixture(cpuOps); f.cpu = .init(token:20,cpuCount:1,cellCount:4); f.cpuCells=current
            let actual=read(f,.cpuFast,metrics:["cpu.usage"],detail:.cpu,state:.cpu(ticks:previous,capturedAt:1,topology:[]))
            equal(actual.outcome,expected([("cpu.usage",.percent,.available(number(user+system)!))],kind:.cpu,detail:.cpu(CPUDetail(userPercent:number(user)!,systemPercent:number(system)!,idlePercent:number(idle)!,loadAverages:[number(0),number(2),number(3)],topologyVerified:false,levels:[CPULevel(name:"Cores",cpuIndices:[0],busyPercent:number(user+system),coreBusyPercents:[number(user+system)])!])!)),"NR02.cpu.\(name)")
            equal(actual.proposedState,.nativeCPU(ticks:current,capturedAt:2,topology:[],topologyVerified:false,cachedCPUCount:1),"NR02.cpu.\(name).candidate")
            entry(f,"host","NR02.cpu.\(name)")
            cleanup(f,acquired:"cpuInfo",expected:["release:vm:20:4","release:host:7"],"NR03.mach.\(name)")
        }
        for (name,loads,valid) in [("large",[0,1e200,2],[number(0),number(1e200),number(2)]),("invalid",[-1,.nan,.infinity],[nil,nil,nil]),("short",[1,2],[nil,nil,nil])] as [(String,[Double],[FiniteNumber?])] {
            let f=Fixture(cpuOps);f.loads=loads
            let actual=read(f,.cpuFast,metrics:["cpu.usage"],detail:.cpu,state:.cpu(ticks:[0,0,0,0],capturedAt:1,topology:[]))
            equal(actual.outcome,expected([("cpu.usage",.percent,.available(number(30)!))],kind:.cpu,detail:.cpu(CPUDetail(userPercent:number(20)!,systemPercent:number(10)!,idlePercent:number(70)!,loadAverages:valid,topologyVerified:false,levels:[CPULevel(name:"Cores",cpuIndices:[0],busyPercent:number(30),coreBusyPercents:[number(30)])!])!)),"NR04b.cpu.load.\(name)")
        }
        for (name,count,cells,cellCount) in [("first",UInt32(1),[UInt32](repeating:0,count:4),UInt32(4)),("topology-change",2,[UInt32](repeating:1,count:8),8),("zero-delta",1,[10,10,70,10],4)] {
            let f=Fixture(cpuOps);f.cpu = .init(token:20,cpuCount:count,cellCount:cellCount); f.cpuCells=cells
            let baseline:ModuleProposedState = name == "first" ? .unchanged : .cpu(ticks:[10,10,70,10],capturedAt:1,topology:[])
            let actual=read(f,.cpuFast,metrics:["cpu.usage"],detail:.cpu,state:baseline)
            equal(actual.outcome,expected([("cpu.usage",.percent,.measuring)],kind:.cpu,state:.measuring),"NR02.cpu.\(name).measuring")
            equal(actual.proposedState,.nativeCPU(ticks:cells,capturedAt:2,topology:[],topologyVerified:false,cachedCPUCount:count),"NR02.cpu.\(name).baseline")
        }
        for (name,count,cells,expectedFailure) in [("short",UInt32(2),UInt32(7),SourceFailure.readFailed),("oversize",1025,4100,.oversized)] {
            let f=Fixture(cpuOps);f.cpu = .init(token:20,cpuCount:count,cellCount:cells); f.cpuCells=[]
            equal(read(f,.cpuFast,metrics:["cpu.usage"]).outcome,.failed(expectedFailure),"NR03.mach.\(name).control")
            entry(f,"cpuInfo","NR03.mach.\(name)")
            cleanup(f,acquired:"cpuInfo",expected:["release:vm:20:\(cells)","release:host:7"],"NR03.mach.\(name)")
            if f.events.contains("cpuInfo") { equal(f.events.filter{$0.hasPrefix("copyCPU:")}.count,0,"NR03.mach.\(name).no-copy") }
            else { XCTFail("Not reached: NR03.mach.\(name).no-copy: no owned CPU metadata") }
        }
    }

    func testMemoryScalarLayoutsAndVolumeFallback() {
        for (name,total,free,valid) in [("free-zero",UInt64(100),Int32(0),0.0),("free-hundred",100,100,100),("free-negative",100,-1,nil),("free-above",100,101,nil),("used-over-total",10,50,50)] as [(String,UInt64,Int32,Double?)] {
            let f=Fixture(memOps);f.vm.total=total
            f.scalars["kern.memorystatus_level"]=bytes(free)
            f.scalars["kern.memorystatus_vm_pressure_level"]=bytes(Int32(99))
            var swap=xsw_usage();swap.xsu_used=0;swap.xsu_total=0;f.scalars["vm.swapusage"]=bytes(swap)
            let actual=read(f,.memoryFast,metrics:["memory.used","memory.total"],detail:.memory)
            equal(actual.outcome,expected([("memory.used",.bytes,.available(number(52)!)),("memory.total",.bytes,.available(number(Double(total))!))],kind:.memory,detail:.memory(MemoryDetail(total:total,app:32,wired:12,compressed:8,cached:28,used:52,swap:MemorySwap(used:0,total:0),pressureLevel:99,freePercent:number(valid))!)),"NR04b.memory.\(name)")
            entry(f,"vmInfo","NR04.memory.\(name)")
            cleanup(f,acquired:"host",expected:["release:host:7"],"NR03.memory.\(name)")
        }
        for name in ["zero-total","multiply-overflow","sum-overflow","layout-short"] {
            let f=Fixture(memOps)
            switch name {
            case "zero-total":f.vm.total=0
            case "multiply-overflow":f.vm.pageSize=UInt64.max
            case "sum-overflow":f.vm.pageSize=1;f.vm.internalPages=UInt64.max;f.vm.purgeable=0
            default:f.vm.returnedBytes=1
            }
            equal(read(f,.memoryFast,detail:.memory).outcome,.failed(.readFailed),"NR04.memory.\(name).control")
            entry(f,"vmInfo","NR04.memory.\(name)")
            cleanup(f,acquired:"host",expected:["release:host:7"],"LC.memory.\(name)")
        }
        for name in ["swap-used-above","swap-size-short","free-size-short"] {
            let f=Fixture(memOps);var swap=xsw_usage();swap.xsu_used=2;swap.xsu_total=1
            f.scalars["vm.swapusage"] = name == "swap-size-short" ? Data([0]) : bytes(swap)
            f.scalars["kern.memorystatus_level"] = Data([0])
            equal(read(f,.memoryFast,detail:.memory).outcome,expected(kind:.memory,detail:.memory(MemoryDetail(total:100,app:32,wired:12,compressed:8,cached:28,used:52,swap:nil,pressureLevel:nil,freePercent:nil)!)),"NR04.memory.optional.\(name)")
        }
        let cases:[(String,NativeVolumeValues?,NativeStatFS?,UInt64,UInt64)] = [
            ("important",.init(total:100,importantAvailable:30,available:20),.init(blocks:25,availableBlocks:5,blockSize:4),100,30),
            ("ordinary",.init(total:100,importantAvailable:0,available:20),nil,100,20),
            ("statfs-zero",.init(total:0,importantAvailable:0,available:0),.init(blocks:25,availableBlocks:0,blockSize:4),100,0),
            ("free-clamped",.init(total:100,importantAvailable:200,available:20),nil,100,100)]
        for (name,volume,fs,total,free) in cases {
            let f=Fixture(["volume","statFS"]);f.volumeValues=volume;f.fs=fs
            equal(read(f,.diskCapacity,metrics:["disk.used"],detail:.diskCapacity).outcome,expected([("disk.used",.bytes,.available(number(Double(total-free))!))],kind:.diskCapacity,detail:.diskCapacity(DiskCapacityDetail(used:total-free,total:total,free:free)!)),"NR04b.volume.\(name)")
            entry(f,"volume","NR04.volume.\(name)")
        }
        let bad=Fixture(["volume","statFS"]);bad.volumeValues=nil;bad.fs = .init(blocks:UInt64.max,availableBlocks:0,blockSize:2)
        equal(read(bad,.diskCapacity,detail:.diskCapacity).outcome,.failed(.readFailed),"NR04.volume.overflow.control")
        entry(bad,"statFS","NR04.volume.overflow")
    }

    /// 1.2.0 memory popover: the pressure % is 100 minus the free level macOS reports,
    /// read with the used and total sizes; without a valid free level it is unavailable, never guessed.
    func testMemoryPressureIsOneHundredMinusTheFreeLevel() {
        let all = ["memory.used","memory.total","memory.pressure"]
        func pressure(_ outcome: SourceOutcome) -> SampleState? {
            guard case .result(let batch) = outcome else { return nil }
            return batch.samples.first { $0.id.rawValue == "memory.pressure" }?.state
        }
        for (name,free,expected) in [("free-28",Int32(28),72.0),("free-zero",0,100),("free-hundred",100,0)] as [(String,Int32,Double)] {
            let f=Fixture(memOps)
            f.scalars["kern.memorystatus_level"]=bytes(free)
            f.scalars["kern.memorystatus_vm_pressure_level"]=bytes(Int32(1))
            let actual=read(f,.memoryFast,metrics:all,detail:.memory)
            XCTAssertEqual(pressure(actual.outcome), .available(number(expected)!), "PRESSURE.\(name)")
            guard case .result(let batch) = actual.outcome else { XCTFail("PRESSURE.\(name).result"); continue }
            XCTAssertEqual(batch.samples.first { $0.id.rawValue == "memory.pressure" }?.unit, .percent, "PRESSURE.\(name).unit")
            XCTAssertEqual(batch.samples.first { $0.id.rawValue == "memory.used" }?.state, .available(number(52)!), "PRESSURE.\(name).used")
        }
        for (name,data) in [("free-missing",Data([0])),("free-above",bytes(Int32(101))),("free-negative",bytes(Int32(-1)))] {
            let f=Fixture(memOps)
            f.scalars["kern.memorystatus_level"]=data
            let actual=read(f,.memoryFast,metrics:all,detail:.memory)
            guard case .unavailable? = pressure(actual.outcome) else {
                XCTFail("PRESSURE.\(name): unavailable without a valid free level, got \(String(describing: pressure(actual.outcome)))"); continue
            }
        }
        // A request without the pressure still gets exactly the used and total sizes.
        let f=Fixture(memOps); f.scalars["kern.memorystatus_level"]=bytes(Int32(28))
        guard case .result(let batch) = read(f,.memoryFast,metrics:["memory.used","memory.total"],detail:.memory).outcome else {
            return XCTFail("PRESSURE.not-requested.result")
        }
        XCTAssertEqual(Set(batch.samples.map(\.id.rawValue)), ["memory.used","memory.total"], "PRESSURE.not-requested")
    }

    private func disk(_ read: NSNumber?, _ write: NSNumber?) -> Fixture {
        let f=Fixture(ioOps);var stats:[String:NativeValue]=[:]
        stats["Bytes (Read)"]=read.map{.number($0)};stats["Bytes (Write)"]=write.map{.number($0)}
        f.properties=["11:Statistics":.dictionary(stats)];return f
    }
    func testDiskCheckedCountersAndRecovery() {
        for (name,r,w,at,expectedRead,expectedWrite) in [
            ("finite",UInt64(110),UInt64(240),2.0,SampleState.available(number(10)!),SampleState.available(number(40)!)),
            ("zero",100,200,2,.available(number(0)!),.available(number(0)!)),
            ("backwards",99,240,2,.unavailable(.failed),.available(number(40)!)),
            ("elapsed-zero",110,240,1,.unavailable(.failed),.unavailable(.failed)),
            ("elapsed-nan",110,240,Double.nan,.unavailable(.failed),.unavailable(.failed)),
            ("elapsed-inf",110,240,Double.infinity,.unavailable(.failed),.unavailable(.failed))] {
            let f=disk(NSNumber(value:r),NSNumber(value:w))
            let actual=read(f,.diskFast,metrics:["disk.read-rate","disk.write-rate"],state:.disk(read:100,written:200,capturedAt:at.isFinite ? 1:at),capture:at.isFinite ? at:2)
            // Nonfinite capture cannot construct a valid batch and must fail as a whole.
            if at.isFinite {
                equal(actual.outcome,expected([("disk.read-rate",.bytesPerSecond,expectedRead),("disk.write-rate",.bytesPerSecond,expectedWrite)],capture:at),"NR02.disk.\(name)")
            } else { equal(actual.outcome,expected([("disk.read-rate",.bytesPerSecond,.unavailable(.failed)),("disk.write-rate",.bytesPerSecond,.unavailable(.failed))]),"NR02.disk.\(name)") }
            entry(f,"iterator:IOBlockStorageDriver","NR02.disk.\(name)")
        }
        let first=disk(100,200)
        let candidate=read(first,.diskFast,metrics:["disk.read-rate","disk.write-rate"])
        equal(candidate.outcome,expected([("disk.read-rate",.bytesPerSecond,.measuring),("disk.write-rate",.bytesPerSecond,.measuring)]),"NR02.disk.first")
        equal(candidate.proposedState,.nativeDisk(devices:[.init(identity:501,read:100,written:200)],capturedAt:2),"NR02.disk.first.baseline")
        // Always pass the returned candidate onward; inert readers cannot prove the deeper identity transitions yet.
        if candidate.proposedState == .unchanged { XCTFail("Not reached: NR02.disk.first-chain.stable-zero: first read returned no native disk baseline") }
        let stable=disk(100,200)
        let stableCandidate=read(stable,.diskFast,metrics:["disk.read-rate","disk.write-rate"],state:candidate.proposedState,capture:3)
        equal(stableCandidate.outcome,expected([("disk.read-rate",.bytesPerSecond,.available(number(0)!)),("disk.write-rate",.bytesPerSecond,.available(number(0)!))],capture:3),"NR02.disk.first-chain.stable-zero")
        equal(stableCandidate.proposedState,.nativeDisk(devices:[.init(identity:501,read:100,written:200)],capturedAt:3),"NR02.disk.first-chain.stable-candidate")
        if stableCandidate.proposedState == .unchanged { XCTFail("Not reached: NR02.disk.first-chain.changed-measuring: stable read returned no native disk baseline") }
        let changed=disk(100,200);changed.diskIdentity=502
        let changedCandidate=read(changed,.diskFast,metrics:["disk.read-rate","disk.write-rate"],state:stableCandidate.proposedState,capture:4)
        equal(changedCandidate.outcome,expected([("disk.read-rate",.bytesPerSecond,.measuring),("disk.write-rate",.bytesPerSecond,.measuring)],capture:4),"NR02.disk.first-chain.changed-measuring")
        equal(changedCandidate.proposedState,.nativeDisk(devices:[.init(identity:502,read:100,written:200)],capturedAt:4),"NR02.disk.first-chain.changed-candidate")
        if changedCandidate.proposedState == .unchanged { XCTFail("Not reached: NR02.disk.first-chain.changed-zero: changed read returned no native disk baseline") }
        let sameChanged=disk(100,200);sameChanged.diskIdentity=502
        let sameChangedCandidate=read(sameChanged,.diskFast,metrics:["disk.read-rate","disk.write-rate"],state:changedCandidate.proposedState,capture:5)
        equal(sameChangedCandidate.outcome,expected([("disk.read-rate",.bytesPerSecond,.available(number(0)!)),("disk.write-rate",.bytesPerSecond,.available(number(0)!))],capture:5),"NR02.disk.first-chain.changed-zero")
        equal(sameChangedCandidate.proposedState,.nativeDisk(devices:[.init(identity:502,read:100,written:200)],capturedAt:5),"NR02.disk.first-chain.changed-zero-candidate")
        for (name,raw) in [("missing",nil),("negative",NSNumber(value:-1)),("fraction",NSNumber(value:1.5)),("bool",NSNumber(value:true)),("nan",NSNumber(value:Double.nan)),("inf",NSNumber(value:Double.infinity)),("2pow64",NSNumber(value:18446744073709551616.0))] as [(String,NSNumber?)] {
            let f=disk(raw,0)
            equal(read(f,.diskFast,metrics:["disk.read-rate"]).outcome,.failed(.readFailed),"NR04b.disk.counter.\(name).control")
            entry(f,"iterator:IOBlockStorageDriver","NR04b.disk.counter.\(name)")
        }
        let max=disk(NSNumber(value:UInt64.max),0)
        equal(read(max,.diskFast,metrics:["disk.read-rate"]).proposedState,.nativeDisk(devices:[.init(identity:501,read:UInt64.max,written:0)],capturedAt:2),"NR04b.disk.exact-max")
        let overflow=disk(NSNumber(value:UInt64.max),0);overflow.entries=[11,12];overflow.properties["12:Statistics"] = .dictionary(["Bytes (Read)":.number(1),"Bytes (Write)":.number(0)])
        equal(read(overflow,.diskFast,metrics:["disk.read-rate"]).outcome,.failed(.readFailed),"NR02.disk.aggregate-overflow.control")
        entry(overflow,"iterator:IOBlockStorageDriver","NR02.disk.aggregate-overflow")
        for (name,count) in [("cap",1024),("cap-plus-one",1025)] {
            let f=disk(0,0);f.entries=Array(11..<(11+UInt64(count)))
            for handle in f.entries { f.properties["\(handle):Statistics"] = .dictionary(["Bytes (Read)":.number(0),"Bytes (Write)":.number(0)]) }
            let actual=read(f,.diskFast,metrics:["disk.read-rate"])
            if count>1024 { equal(actual.outcome,.failed(.oversized),"NR03.iokit.\(name)") }
            else { equal(actual.outcome,expected([("disk.read-rate",.bytesPerSecond,.measuring)]),"NR03.iokit.cap.accepted") }
            entry(f,"iterator:IOBlockStorageDriver","NR03.iokit.\(name)")
            if f.events.contains("iterator:IOBlockStorageDriver") {
                let serviceReleases=f.events.filter { event in (11..<(11+UInt64(count))).contains { event == "release:\($0)" } }
                equal(serviceReleases.count,count,"NR03.iokit.\(name).entries")
                let propertyOwners=Set((11..<(11+UInt64(min(count,1024)))).map { "release:\(1000000+$0)" })
                equal(f.events.filter{propertyOwners.contains($0)}.count,min(count,1024),"NR03.iokit.\(name).properties")
                equal(f.events.filter{$0 == "release:10"}.count,1,"NR03.iokit.\(name).iterator")
            } else { XCTFail("Not reached: NR03.iokit.\(name).cleanup: no iterator") }
        }
    }

    /// 1.2 disk popover (Issue #353): one device's Statistics with the operation, error and retry counters.
    private func statistics(read: UInt64, written: UInt64, ops: (UInt64, UInt64), errors: (UInt64, UInt64), retries: (UInt64, UInt64)) -> NativeValue {
        .dictionary(["Bytes (Read)": .number(NSNumber(value: read)), "Bytes (Write)": .number(NSNumber(value: written)),
                     "Operations (Read)": .number(NSNumber(value: ops.0)), "Operations (Write)": .number(NSNumber(value: ops.1)),
                     "Errors (Read)": .number(NSNumber(value: errors.0)), "Errors (Write)": .number(NSNumber(value: errors.1)),
                     "Retries (Read)": .number(NSNumber(value: retries.0)), "Retries (Write)": .number(NSNumber(value: retries.1))])
    }
    /// Two devices (registry identities 501 and 502) with the given operation counters.
    /// `grow` adds the same number of bytes read and written to each device.
    private func activityFixture(_ first: (UInt64, UInt64), _ second: (UInt64, UInt64), grow: UInt64 = 0) -> Fixture {
        let f = Fixture(ioOps); f.entries = [11, 12]; f.identities = [11: 501, 12: 502]
        f.properties["11:Statistics"] = statistics(read: 1_000 + grow, written: 2_000 + grow, ops: first, errors: (1, 0), retries: (2, 0))
        f.properties["12:Statistics"] = statistics(read: 3_000 + grow, written: 4_000 + grow, ops: second, errors: (1, 1), retries: (0, 1))
        return f
    }
    private func activity(_ candidate: ModuleAcquisitionCandidate) -> DiskActivityDetail? {
        guard case .result(let result) = candidate.outcome,
              case .available(.diskActivity(let detail))? = result.details.first(where: { $0.kind == .diskActivity })?.state else { return nil }
        return detail
    }
    func testDiskActivityReadsOperationsErrorsAndRetries() {
        let rates = ["disk.read-rate", "disk.write-rate"]
        let first = read(activityFixture((1_000, 500), (200, 100)), .diskFast, metrics: rates, detail: .diskActivity, capture: 2)
        XCTAssertEqual(activity(first), DiskActivityDetail(readOps: nil, writeOps: nil, readErrors: 2, writeErrors: 1, readRetries: 2, writeRetries: 1),
                       "DISK.activity.first: no operations rate before two reads; the counters are summed over the devices at once")
        if case .result(let result) = first.outcome {
            XCTAssertEqual(result.samples.map(\.state), [.measuring, .measuring], "DISK.activity.first.rates-unchanged")
        } else { XCTFail("DISK.activity.first: expected a result, got \(first.outcome)") }
        let second = read(activityFixture((1_400, 600), (400, 300)), .diskFast, metrics: rates, detail: .diskActivity,
                          state: first.proposedState, capture: 4)
        XCTAssertEqual(activity(second), DiskActivityDetail(readOps: FiniteNumber(300), writeOps: FiniteNumber(150), readErrors: 2, writeErrors: 1,
                                                            readRetries: 2, writeRetries: 1),
                       "DISK.activity.second: (1,800 − 1,200) / 2 s read and (900 − 600) / 2 s write operations")
        let reset = read(activityFixture((1_500, 700), (0, 300)), .diskFast, metrics: rates, detail: .diskActivity,
                         state: second.proposedState, capture: 6)
        XCTAssertEqual(activity(reset)?.readOps, nil, "DISK.activity.reset: a device whose read counter went back has no read rate")
        XCTAssertEqual(activity(reset)?.writeOps, FiniteNumber(50), "DISK.activity.reset: the write side still has one")
        // One device's read counter goes back while the other's rises enough that the sum still grows.
        let masked = read(activityFixture((1_000, 700), (2_000, 300), grow: 200), .diskFast, metrics: rates, detail: .diskActivity,
                          state: second.proposedState, capture: 6)
        XCTAssertEqual(activity(masked)?.readOps, nil, "DISK.activity.masked-reset: a per-device reset has no read rate, even when the sum rises")
        XCTAssertEqual(activity(masked)?.writeOps, FiniteNumber(50), "DISK.activity.masked-reset: (1,000 − 900) / 2 s write operations")
        if case .result(let result) = masked.outcome {
            XCTAssertEqual(result.samples.map(\.state), [.available(FiniteNumber(200)!), .available(FiniteNumber(200)!)],
                           "DISK.activity.masked-reset: the byte rates are unchanged, 400 more bytes each way over 2 s")
        } else { XCTFail("DISK.activity.masked-reset: expected a result, got \(masked.outcome)") }
        let without = read(disk(110, 240), .diskFast, metrics: rates, detail: .diskActivity, state: .disk(read: 100, written: 200, capturedAt: 1))
        XCTAssertEqual(activity(without), DiskActivityDetail(readOps: nil, writeOps: nil, readErrors: nil, writeErrors: nil, readRetries: nil, writeRetries: nil),
                       "DISK.activity.missing-counters: a driver without the counters reports them as unknown, never zero and never a failed read")
        // A device without the error and retry counters makes every sum unknown; the other device's counts are not shown as the whole.
        let partial = activityFixture((1_000, 500), (200, 100))
        partial.properties["12:Statistics"] = .dictionary(["Bytes (Read)": .number(3_000), "Bytes (Write)": .number(4_000),
                                                           "Operations (Read)": .number(200), "Operations (Write)": .number(100)])
        XCTAssertEqual(activity(read(partial, .diskFast, metrics: rates, detail: .diskActivity, capture: 2)),
                       DiskActivityDetail(readOps: nil, writeOps: nil, readErrors: nil, writeErrors: nil, readRetries: nil, writeRetries: nil),
                       "DISK.activity.device-without-counters: nil counters, never a partial sum")
        equal(read(disk(110, 240), .diskFast, metrics: rates, state: .disk(read: 100, written: 200, capturedAt: 1)).outcome,
              expected([("disk.read-rate", .bytesPerSecond, .available(number(10)!)), ("disk.write-rate", .bytesPerSecond, .available(number(40)!))]),
              "DISK.activity.not-requested: rates alone are unchanged")
    }
    func testTheVolumeNameTravelsWithTheCapacity() {
        let named = Fixture(["volume", "statFS"]); named.volumeValues = .init(total: 100, importantAvailable: 30, available: 20, name: "Macintosh HD")
        equal(read(named, .diskCapacity, metrics: ["disk.used"], detail: .diskCapacity).outcome,
              expected([("disk.used", .bytes, .available(number(70)!))], kind: .diskCapacity,
                       detail: .diskCapacity(DiskCapacityDetail(used: 70, total: 100, free: 30, volumeName: "Macintosh HD")!)), "VOLUME.name")
        equal(read(named, .diskCapacity, metrics: ["disk.used"], detail: .diskCapacity, capture: 3).outcome,
              expected([("disk.used", .bytes, .available(number(70)!))], kind: .diskCapacity,
                       detail: .diskCapacity(DiskCapacityDetail(used: 70, total: 100, free: 30, volumeName: "Macintosh HD")!), capture: 3),
              "VOLUME.name.cheap-read")
        let unnamed = Fixture(["volume", "statFS"])
        equal(read(unnamed, .diskCapacity, detail: .diskCapacity).outcome,
              expected(kind: .diskCapacity, detail: .diskCapacity(DiskCapacityDetail(used: 70, total: 100, free: 30)!)), "VOLUME.name.missing")
        let long = Fixture(["volume", "statFS"]); long.volumeValues = .init(total: 100, importantAvailable: 30, available: 20, name: String(repeating: "x", count: 257))
        equal(read(long, .diskCapacity, detail: .diskCapacity).outcome,
              expected(kind: .diskCapacity, detail: .diskCapacity(DiskCapacityDetail(used: 70, total: 100, free: 30)!)),
              "VOLUME.name.over-long: dropped, and the space still reads")
    }

    // Native Darwin header/sockaddr layout, not a test-side route parser.
    private func route(index: UInt16 = 1, name: String = "en0", rx: UInt64 = 110, tx: UInt64 = 240) -> Data {
        var header=if_msghdr2(); let label=Array(name.utf8); let saSize=(8+label.count+3) & ~3
        header.ifm_msglen=UInt16(MemoryLayout<if_msghdr2>.size+saSize)
        header.ifm_version=UInt8(RTM_VERSION);header.ifm_type=UInt8(RTM_IFINFO2)
        header.ifm_addrs=1 << Int32(RTAX_IFP);header.ifm_index=index
        header.ifm_data.ifi_ibytes=rx;header.ifm_data.ifi_obytes=tx
        var result=bytes(header);var sa=[UInt8](repeating:0,count:saSize)
        sa[0]=UInt8(8+label.count);sa[1]=UInt8(AF_LINK);sa[5]=UInt8(label.count)
        sa.replaceSubrange(8..<(8+label.count),with:label);result.append(contentsOf:sa);return result
    }
    private func traffic(_ down: Double?,_ up: Double?,_ tin: UInt64?,_ tout: UInt64?,coverage: CounterCoverage = .complete,measuring:Bool=false) -> SourceOutcome {
        expected([("network.download-rate",.bytesPerSecond,measuring ? .measuring : down.map{.available(number($0)!)} ?? .unavailable(.failed)),("network.upload-rate",.bytesPerSecond,measuring ? .measuring : up.map{.available(number($0)!)} ?? .unavailable(.failed))],kind:.networkTraffic,detail:.networkTraffic(NetworkTrafficDetail(downRate:number(down),upRate:number(up),totalIn:tin,totalOut:tout,coverage:coverage)!))
    }
    func testRoutesMalformedRetryBoundsAndNetworkDeltas() {
        let ops:Set<String>=["sysctlSize","sysctlRead"]
        let base=ModuleProposedState.network(interfaces:[.init(name:"en0",index:1,received:100,sent:200)],capturedAt:1,totalIn:5,totalOut:7)
        for (name,index,rx,tx,expectedOutcome) in [
            ("finite",UInt16(1),UInt64(110),UInt64(240),traffic(10,40,15,47)),
            ("zero",1,100,200,traffic(0,0,5,7)),
            ("rx-reset",1,99,240,traffic(nil,40,5,47,coverage:.unavailable)),
            ("index-reset",2,110,240,traffic(nil,nil,5,7,coverage:.unavailable))] {
            let f=Fixture(ops);f.route=route(index:index,rx:rx,tx:tx)
            equal(read(f,.networkFast,metrics:["network.download-rate","network.upload-rate"],detail:.networkTraffic,state:base).outcome,expectedOutcome,"NR02.network.\(name)")
            entry(f,"size:route","NR01.network.\(name)")
        }
        let first=Fixture(ops);first.route=route()
        let firstResult=read(first,.networkFast,metrics:["network.download-rate","network.upload-rate"],detail:.networkTraffic)
        equal(firstResult.outcome,traffic(nil,nil,0,0,measuring:true),"NR02.network.first")
        equal(firstResult.proposedState,.network(interfaces:[.init(name:"en0",index:1,received:110,sent:240)],capturedAt:2,totalIn:0,totalOut:0),"NR02.network.first.baseline")
        for name in ["truncated","zero-msglen","short-msglen","sockaddr-zero","sockaddr-overrun","wrong-family","trailing-byte"] {
            let f=Fixture(ops);f.route=route()
            let offset=MemoryLayout<if_msghdr2>.size
            switch name {
            case "truncated":f.route.removeLast()
            case "zero-msglen":f.route[0]=0;f.route[1]=0
            case "short-msglen":f.route[0]=3;f.route[1]=0
            case "sockaddr-zero":f.route[offset]=0
            case "sockaddr-overrun":f.route[offset]=255
            case "wrong-family":f.route[offset+1]=UInt8(AF_INET)
            default:f.route.append(0)
            }
            equal(read(f,.networkFast,detail:.networkTraffic).outcome,.failed(.readFailed),"NR01.route.\(name).control")
            entry(f,"size:route","NR01.route.\(name)")
        }
        for (name,size,reads,failure) in [
            ("oversize-slack",1<<20,[NativeBufferRead](),SourceFailure.oversized),
            ("three-enomem",64,[.noMemory,.noMemory,.noMemory],.readFailed),
            ("length-over-allocation",64,[.success(Data(repeating:0,count:4),returnedLength:1000)],.readFailed)] {
            let f=Fixture(ops);f.routeSizes=[size,size,size];f.routeReads=reads
            equal(read(f,.networkFast,detail:.networkTraffic).outcome,.failed(failure),"NR01.route.\(name)")
            entry(f,"size:route","NR01.route.\(name)")
            if f.events.contains("size:route") {
                equal(f.events.filter{$0.hasPrefix("read:route:")}.count,name == "oversize-slack" ? 0 : name == "three-enomem" ? 3 : 1,"NR01.route.\(name).read-count")
            } else { XCTFail("Not reached: NR01.route.\(name).bounds-retry: no size query") }
        }
        let retry=Fixture(ops);retry.route=route();retry.routeSizes=[retry.route.count,retry.route.count];retry.routeReads=[.noMemory,.success(retry.route,returnedLength:retry.route.count)]
        equal(read(retry,.networkFast,metrics:["network.download-rate","network.upload-rate"],detail:.networkTraffic,state:base).outcome,traffic(10,40,15,47),"NR01.route.retry-success")
        let overflow=Fixture(ops);overflow.route=route(rx:UInt64.max,tx:240)
        let overflowState=ModuleProposedState.network(interfaces:[.init(name:"en0",index:1,received:0,sent:200)],capturedAt:1,totalIn:1,totalOut:7)
        equal(read(overflow,.networkFast,metrics:["network.download-rate","network.upload-rate"],detail:.networkTraffic,state:overflowState).outcome,traffic(Double(UInt64.max),40,nil,47,coverage:.unavailable),"NR02.network.total-overflow")
        for oldTime in [2.0,Double.nan,Double.infinity] {
            let f=Fixture(ops);f.route=route()
            let invalid=ModuleProposedState.network(interfaces:[.init(name:"en0",index:1,received:100,sent:200)],capturedAt:oldTime,totalIn:5,totalOut:7)
            equal(read(f,.networkFast,metrics:["network.download-rate","network.upload-rate"],detail:.networkTraffic,state:invalid).outcome,traffic(nil,nil,5,7,coverage:.unavailable),"NR02.network.elapsed.\(oldTime)")
        }
    }

    func testNetworkInterfaceOwnershipAndCaps() {
        let ops:Set<String>=["interfaceList","interfaceRead","interfaceNext","freeInterfaces","numericAddress","scGlobal","scInterfaces","scInterface","release"]
        for count in [0,1,1024,1025] {
            let f=Fixture(ops);f.addresses=(0..<count).map{.init(name:"en\($0)",family:UInt8(AF_INET),address:Data([1]))}
            let actual=read(f,.networkDetail,detail:.networkInterface)
            if count==1025 { equal(actual.outcome,.failed(.oversized),"NR03.ifaddrs.cap-plus-one") }
            else {
                equal(actual.outcome,expected(kind:.networkInterface,detail:.networkInterface(NetworkInterfaceDetail(bsdName:count==0 ? nil : "en0",displayName:nil,ipv4:count==0 ? nil : "192.0.2.1")!)),"NR04.interface.count-\(count)")
            }
            entry(f,"interfaceList","NR03.ifaddrs.\(count)")
            if f.events.contains("interfaceList") { equal(f.events.filter{$0 == "free:40"}.count,1,"NR03.ifaddrs.\(count).free") }
            else { XCTFail("Not reached: NR03.ifaddrs.\(count).free: no list") }
        }
    }

    private func sensors(_ cpu:Double?,_ average:Double?,_ ssd:Double?=nil,_ battery:Double?=nil,_ fans:[FanRecord]=[],partial:Bool=false) -> SourceOutcome {
        expected([("sensors.temperature",.celsius,cpu.map{.available(number($0)!)} ?? .unavailable(.failed)),("sensors.fan-speed",.count,fans.first.map{.available($0.rpm)} ?? .unavailable(.failed))],kind:.sensors,detail:.sensors(SensorsDetail(hidCapability:.available,cpuMaximum:number(cpu),cpuAverage:number(average),ssd:number(ssd),battery:number(battery),fans:fans)!),partial:partial)
    }
    private func smcReply(_ type:String,_ data:Data) -> [NativeBufferRead] {
        var info=Data(repeating:0,count:80);info.replaceSubrange(28..<32,with:bytes(UInt32(data.count)))
        let code=type.utf8.reduce(UInt32(0)){($0<<8)|UInt32($1)}
        info.replaceSubrange(32..<36,with:bytes(code))
        var body=Data(repeating:0,count:80);body.replaceSubrange(48..<(48+data.count),with:data)
        return [.success(info,returnedLength:80),.success(body,returnedLength:80)]
    }
    private func smcNumber(_ value:Double) -> [NativeBufferRead] { smcReply("flt ",bytes(Float(value))) }
    func testInjectedScalarDomainsHIDAndSMC() {
        for (name,value,valid) in [("low",-40.0,nil),("low-next",(-40.0).nextUp,(-40.0).nextUp),("high",150.0,nil),("high-prev",150.0.nextDown,150.0.nextDown),("nan",Double.nan,nil),("inf",Double.infinity,nil)] as [(String,Double,Double?)] {
            let f=Fixture(sensorOps);f.hid=[1,2,3,4];f.names=[1:"PMU tdie0",2:"PMU tcal0",3:"NAND0",4:"battery"]
            f.temperatures=[1:value,2:99,3:40,4:30];f.smcOpenOK=false
            equal(read(f,.sensors,metrics:["sensors.temperature","sensors.fan-speed"],detail:.sensors).outcome,sensors(valid,valid,40,30),"NR04b.hid.\(name)")
            entry(f,"hidOpen","NR04b.hid.\(name)")
            f.reader.close()
            if f.events.contains("hidOpen") {
                for token in [101,102,103,104] { equal(f.events.filter{$0 == "release:\(token)"}.count,1,"NR03.hid.\(name).event-\(token)") }
                equal(f.events.filter{$0 == "close:library:50"}.count,1,"NR03.hid.\(name).library")
            } else { XCTFail("Not reached: NR03.hid.\(name).releases: no HID open") }
        }
        for (name,rpm,valid) in [("zero",0.0,0.0),("max",100000,100000),("negative",-1,nil),("above",100000.0.nextUp,nil),("nan",Double.nan,nil),("inf",Double.infinity,nil)] as [(String,Double,Double?)] {
            let f=Fixture(sensorOps);f.smcReplies=smcNumber(1)+smcNumber(rpm)+smcNumber(500)
            // Float representation cannot represent Double.nextUp(100000). Use an exact
            // fpe2/ui32 payload for integer boundaries; this above case remains raw Float.nextUp.
            if name == "above" { f.smcReplies=smcNumber(1)+smcNumber(Double(Float(100000).nextUp))+smcNumber(500) }
            let fans=valid.map{[FanRecord(rpm:number($0)!,maximum:number(500))!]} ?? []
            equal(read(f,.sensors,metrics:["sensors.temperature","sensors.fan-speed"],detail:.sensors).outcome,sensors(nil,nil,nil,nil,fans),"NR04b.fan.rpm.\(name)")
            entry(f,"smcOpen","NR04b.fan.rpm.\(name)")
            f.reader.close();cleanup(f,acquired:"smcOpen",expected:["release:60","release:52","release:51","close:library:50","close:smc:61"],"NR03.smc.\(name)")
        }
        for (name,count,accepted) in [("one",1.0,1),("nine",9.0,9),("zero",0.0,0),("ten",10.0,0),("rounded",1.5,2)] {
            let f=Fixture(sensorOps);f.smcReplies=smcNumber(count)+(0..<accepted).flatMap{_ in smcNumber(0)+smcNumber(100000)}
            let fans=(0..<accepted).map{_ in FanRecord(rpm:number(0)!,maximum:number(100000))!}
            equal(read(f,.sensors,metrics:["sensors.temperature","sensors.fan-speed"],detail:.sensors).outcome,sensors(nil,nil,nil,nil,fans),"NR04b.fan.count.\(name)")
        }
        for name in ["call-failed","size-short","result-error","payload33","type-unknown"] {
            let f=Fixture(sensorOps)
            switch name {
            case "call-failed":f.smcReplies=[.failure]
            case "size-short":f.smcReplies=[.success(Data(repeating:0,count:79),returnedLength:79)]
            case "result-error":var d=Data(repeating:0,count:80);d[40]=1;f.smcReplies=[.success(d,returnedLength:80)]
            case "payload33":var d=Data(repeating:0,count:80);d.replaceSubrange(28..<32,with:bytes(UInt32(33)));f.smcReplies=[.success(d,returnedLength:80)]
            default:f.smcReplies=smcReply("????",Data([1]))
            }
            equal(read(f,.sensors,metrics:["sensors.temperature","sensors.fan-speed"],detail:.sensors).outcome,sensors(nil,nil),"NR03.smc.\(name)")
            entry(f,"smcOpen","NR03.smc.\(name)")
            equal(f.events.filter{$0 == "release:60"}.count,1,"LC.smc.\(name).service-before-return")
            f.reader.close(); f.reader.close()
            equal(f.events.filter{$0 == "close:smc:61"}.count,1,"LC.smc.\(name).connection-once")
            equal(f.events.filter{$0 == "release:60"}.count,1,"LC.smc.\(name).service-once")
        }
        let cap=Fixture(sensorOps);cap.hid=Array(1...1025)
        equal(read(cap,.sensors,detail:.sensors).outcome,.failed(.oversized),"NR03.hid.cap-plus-one")
        entry(cap,"hidServices","NR03.hid.cap-plus-one")
        if cap.events.contains("hidServices") { equal(cap.events.filter{$0 == "hidItem"}.count,0,"NR03.hid.cap-plus-one.no-item-copy") }
        else { XCTFail("Not reached: NR03.hid.cap-plus-one.no-item-copy: no array acquired") }
        let reload=Fixture(sensorOps);_ = read(reload,.sensors,detail:.sensors);reload.reader.reloadSensors();reload.reader.close();reload.reader.close()
        entry(reload,"hidOpen","NR03.hid.reload")
        if reload.events.contains("hidOpen") {
            equal(reload.events.filter{$0 == "hidServices"}.count,2,"NR03.hid.reload.services")
            equal(reload.events.filter{$0 == "release:52"}.count,2,"NR03.hid.reload.release-owner")
            equal(reload.events.filter{$0 == "close:library:50"}.count,1,"NR03.hid.reload.close-idempotent")
        } else { XCTFail("Not reached: NR03.hid.reload.cleanup: no HID acquisition") }
    }

    /// Issue #382: the SSD and battery groups report their hottest valid sensor,
    /// not the mean. The CPU keeps its hottest-die maximum and its mean.
    /// Every multi-sensor group has a mean that differs from its maximum, and the
    /// hottest sensor sits in the middle of its group so service order cannot help.
    func testSensorGroupsReportHottestSSDAndBattery() {
        typealias Sensor = (name: String, celsius: Double)
        let cases: [(id: String, sensors: [Sensor], cpu: Double?, average: Double?, ssd: Double?, battery: Double?)] = [
            ("hottest-of-several",
             [("NAND CH0 temp",40),("PMU tdie0",50),("NAND CH1 temp",47),("gas gauge battery",31),
              ("NAND CH2 temp",43),("Battery 2",35),("PMU tdie1",60),("battery",33)],
             60, 55, 47, 35),
            ("ssd-invalid-ignored.battery-all-invalid",
             [("PMU tdie0",45),("NAND CH0 temp",40),("NAND CH1 temp",150),("NAND CH2 temp",44),
              ("battery",.nan),("Battery 2",150)],
             45, 45, 44, nil),
            ("battery-invalid-ignored.ssd-all-invalid",
             [("PMU tdie0",45),("gas gauge battery",30),("Battery 2",36),("battery",150),
              ("NAND CH0 temp",.nan),("NAND CH1 temp",150)],
             45, 45, nil, 36),
            ("single-sensor-groups",
             [("PMU tdie0",52),("NAND0",41),("battery",29)],
             52, 52, 41, 29),
        ]
        for c in cases {
            let f=Fixture(sensorOps);f.smcOpenOK=false
            f.hid=c.sensors.indices.map{UInt64($0+1)}
            for (i,s) in c.sensors.enumerated() { f.names[UInt64(i+1)]=s.name; f.temperatures[UInt64(i+1)]=s.celsius }
            equal(read(f,.sensors,metrics:["sensors.temperature","sensors.fan-speed"],detail:.sensors).outcome,
                  sensors(c.cpu,c.average,c.ssd,c.battery),"HOT.\(c.id)")
            entry(f,"hidOpen","HOT.\(c.id)")
            f.reader.close()
        }
    }

    func testProcessAndJSONBoundsAndLabels() {
        let f=Fixture(["shell"])
        // Preserve the original bounds/label/CPU contract with either command
        // shape. Dedicated RSS tests below require the new three-column shape.
        let fixtureRows = [("150", "/fixture/multicore"), ("-1", "bad"), ("nan", "bad"), ("inf", "bad"),
                           ("5", String(repeating: "x", count: 257)), ("4", "/fixture/fourth"),
                           ("3", "/fixture/third"), ("2", "/fixture/second"), ("0", "/fixture/zero"), ("0", "/fixture/zz-sixth")]
        f.shellOutput = { args in
            let rss = args.contains { $0.split(separator: ",").contains("rss") }
            return Data(((rss ? "%CPU RSS COMM" : "%CPU COMM") + "\n" + fixtureRows.map {
                $0.0 + (rss ? " 1024 " : " ") + $0.1
            }.joined(separator: "\n")).utf8)
        }
        let result = read(f, .processDetail, detail: .processes).outcome
        if case .result(let result) = result, case .available(.processes(let detail))? = result.details.first?.state {
            XCTAssertEqual(detail.records.map(\.rawExecutableName), ["multicore", "fourth", "third", "second", "zero"], "CPU list remains bounded with invalid labels excluded; a path shows its file name (B7)")
            XCTAssertEqual(detail.records.map { $0.cpuPercent.value }, [150, 4, 3, 2, 0], "Multicore and zero CPU are preserved")
            XCTAssertEqual(result.details.first?.completeness, .partial, "An invalid long label still marks the receipt partial")
        } else { XCTFail("Expected process detail for bounded label fixture") }
        entry(f,"shell:/bin/ps:10.0:1048576","NR04.ps")
        for length in [256,257] {
            let label=String(repeating:"x",count:length);let g=gpu(n(0),model:label)
            equal(read(g,.gpuFast,metrics:["gpu.usage"],detail:.gpu).outcome,gpuExpected(0,model:length==256 ? label:nil,partial:length>256),"NR04.label.\(length)")
        }
        for (name,data,failure) in [
            ("stdout-cap",Data(repeating:65,count:(1<<20)+1),SourceFailure.oversized),
            ("json-depth",Data((String(repeating:"[",count:33)+"0"+String(repeating:"]",count:33)).utf8),.oversized),
            ("json-entries",Data(("["+Array(repeating:"0",count:4097).joined(separator:",")+"]").utf8),.oversized)] {
            let h=Fixture(["shell"]);h.shellData=data
            equal(read(h,.batteryHealth,detail:.batteryHealth).outcome,.failed(failure),"NR04.health.\(name)")
            entry(h,"shell:/usr/sbin/system_profiler:10.0:1048576","NR04.health.\(name)")
        }
    }

    private func rssRead(_ text: String, file: StaticString = #filePath, line: UInt = #line) throws -> (ProcessDetail, Fixture) {
        let f = Fixture(["shell"]); f.shellData = Data(text.utf8)
        let outcome = read(f, .processDetail, detail: .processes).outcome
        XCTAssertEqual(f.shellArguments.count, 1, "CPU and RSS must use one process command", file: file, line: line)
        let columns = f.shellArguments.first?.flatMap { $0.split(separator: ",").map(String.init) } ?? []
        XCTAssertTrue(columns.contains("pcpu") && columns.contains("rss") && columns.contains("comm"),
                      "Shared ps command must request CPU, RSS and name", file: file, line: line)
        XCTAssertEqual(f.events.filter { $0 == "shell:/bin/ps:10.0:1048576" }.count, 1,
                       "Process acquisition retains its 10-second / 1 MiB bound", file: file, line: line)
        guard case .result(let result) = outcome, case .available(.processes(let detail))? = result.details.first?.state else {
            XCTFail("Expected parsed process detail from synthetic shell", file: file, line: line)
            throw NSError(domain: "RSSFixture", code: 1)
        }
        return (detail, f)
    }

    // MARK: - 1.1.1 T4a: the important-usage figure every 5 minutes

    private func capacityRead(_ f: Fixture, at capture: Double) -> DiskCapacityDetail? {
        guard case .result(let result) = read(f, .diskCapacity, detail: .diskCapacity, capture: capture).outcome,
              case .available(.diskCapacity(let detail))? = result.details.first?.state else { return nil }
        return detail
    }

    func testTheImportantUsageFigureIsAskedForEveryFiveMinutesNotEveryRead() {
        let f = Fixture(["volume", "statFS"])
        for step in 0..<20 { _ = capacityRead(f, at: Double(step) * 30) }
        XCTAssertEqual(f.volumeImportant.filter { $0 }.count, 2, "20 reads 30 s apart ask CacheDelete twice, not 20 times")
        XCTAssertEqual(f.volumeImportant.count, 20, "The cheap figure is still read every 30 s")
        XCTAssertEqual(f.volumeImportant.enumerated().filter(\.element).map(\.offset), [0, 10], "At launch, then 300 s later")
    }

    func testBetweenImportantReadsFreeIsAvailablePlusTheLastPurgeable() throws {
        let f = Fixture(["volume", "statFS"])
        f.volumeValues = .init(total: 100, importantAvailable: 30, available: 20)
        XCTAssertEqual(try XCTUnwrap(capacityRead(f, at: 0)).free, 30, "The important figure itself; purgeable is 10")
        f.volumeValues = .init(total: 100, importantAvailable: 40, available: 15)
        XCTAssertEqual(try XCTUnwrap(capacityRead(f, at: 30)).free, 25, "Cheap read: 15 available + 10 purgeable")
        f.volumeValues = .init(total: 100, importantAvailable: 40, available: 95)
        XCTAssertEqual(try XCTUnwrap(capacityRead(f, at: 60)).free, 100, "Never more than the total")
        f.volumeValues = .init(total: 100, importantAvailable: 40, available: 15)
        XCTAssertEqual(try XCTUnwrap(capacityRead(f, at: 300)).free, 40, "Five minutes on: the important figure again")
        XCTAssertEqual(f.volumeImportant, [true, false, false, true])
    }

    /// Codex r1 on PR #316: a full disk has 0 available, and the purgeable space still counts.
    func testZeroAvailableStillCountsThePurgeableSpace() throws {
        let f = Fixture(["volume", "statFS"])
        f.volumeValues = .init(total: 100, importantAvailable: 30, available: 20)
        _ = capacityRead(f, at: 0)
        f.volumeValues = .init(total: 100, importantAvailable: nil, available: 0)
        f.fs = nil
        XCTAssertEqual(try XCTUnwrap(capacityRead(f, at: 30)).free, 10, "0 available + 10 purgeable")
        XCTAssertFalse(f.events.contains("statFS"), "A real 0 isn't a missing figure")
    }

    func testAFailedImportantReadIsRetriedAtTheNextRead() {
        let f = Fixture(["volume", "statFS"])
        f.volumeValues = .init(total: 100, importantAvailable: nil, available: 20)
        _ = capacityRead(f, at: 0)
        f.volumeValues = .init(total: 100, importantAvailable: 30, available: 20)
        _ = capacityRead(f, at: 30)
        _ = capacityRead(f, at: 60)
        XCTAssertEqual(f.volumeImportant, [true, true, false], "No purgeable was measured, so the next read asks again")
    }

    // MARK: - 1.1.1 T4b (owner decision B): live CPU % from ps's CPU time

    private func liveRead(_ f: Fixture, _ text: String, capture: Double) -> ProcessDetail? {
        f.shellData = Data(text.utf8)
        guard case .result(let result) = read(f, .processDetail, detail: .processes, capture: capture).outcome,
              case .available(.processes(let detail))? = result.details.first?.state else { return nil }
        return detail
    }

    func testTheOverviewShowsTheLiveRateBetweenTwoReads() throws {
        let f = Fixture(["shell"])
        let first = try XCTUnwrap(liveRead(f, """
          PID  %CPU      TIME    RSS COMM
           10  90.0   0:10.00   1024 Decaying
           11   1.0   0:04.00   2048 Busy now
        """, capture: 100))
        XCTAssertEqual(first.records.map(\.rawExecutableName), ["Decaying", "Busy now"], "The first read uses ps's own estimate")
        XCTAssertEqual(first.records.map { $0.cpuPercent.value }, [90, 1])
        let columns = f.shellArguments.last?.flatMap { $0.split(separator: ",").map(String.init) } ?? []
        XCTAssertTrue(columns.contains("pid") && columns.contains("time"), "ps is asked for the pid and the CPU time: \(columns)")
        let second = try XCTUnwrap(liveRead(f, """
          PID  %CPU      TIME    RSS COMM
           10  80.0   0:10.00   1024 Decaying
           11   2.0   0:06.50   2048 Busy now
           12  70.0   0:01.00   4096 Started
        """, capture: 105))
        XCTAssertEqual(second.records.map(\.rawExecutableName), ["Started", "Busy now", "Decaying"])
        XCTAssertEqual(second.records.map { $0.cpuPercent.value }, [70, 50, 0], "Live: 2.5 s in 5 s is 50 %; idle is 0 %; a new process uses ps's estimate")
        XCTAssertEqual(second.memoryRecords.map(\.rssBytes), [4096, 2048, 1024].map { UInt64($0 * 1024) }, "Memory is still RSS")
    }

    /// 1.2 CPU popover: each record keeps ps's pid, so a trend line follows one process.
    func testEachProcessKeepsItsPid() throws {
        let f = Fixture(["shell"])
        let detail = try XCTUnwrap(liveRead(f, "  PID %CPU TIME RSS COMM\n 20 5.0 0:01.00 1 First\n 21 4.0 0:01.00 2 Second\n", capture: 100))
        XCTAssertEqual(detail.records.map(\.pid), [20, 21])
        XCTAssertEqual(detail.memoryRecords.map(\.pid), [21, 20])
        let bare = try XCTUnwrap(liveRead(Fixture(["shell"]), "%CPU RSS COMM\n5.0 1 First\n", capture: 100))
        XCTAssertEqual(bare.records.map(\.pid), [nil], "No PID column: none is made up")
    }

    func testAReusedPidOrALongGapIsNotGivenALiveRate() throws {
        let f = Fixture(["shell"])
        _ = liveRead(f, "  PID %CPU TIME RSS COMM\n 20 5.0 0:01.00 1 First\n 21 5.0 0:01.00 1 Waits\n", capture: 100)
        let reused = try XCTUnwrap(liveRead(f, "  PID %CPU TIME RSS COMM\n 20 7.0 0:03.00 1 Other\n 21 5.0 0:02.00 1 Waits\n", capture: 105))
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: reused.records.map { ($0.rawExecutableName, $0.cpuPercent.value) }),
                       ["Other": 7, "Waits": 20], "Pid 20 now runs another program: ps's estimate, not a delta")
        let late = try XCTUnwrap(liveRead(f, "  PID %CPU TIME RSS COMM\n 21 3.0 0:30.00 1 Waits\n", capture: 400))
        XCTAssertEqual(late.records.map { $0.cpuPercent.value }, [3], "Minutes later: ps's estimate, not an average over the gap")
    }

    func testRSSRankingUsesWholeListBeforeIndependentTopFive() throws {
        let (detail, _) = try rssRead("""
        %CPU RSS COMM
        240 100 CPU leader
        80 200 Second
        40 300 Third
        20 400 Fourth
        10 500 Fifth
        2 600 Sixth
        0 900 Low CPU memory leader
        """)
        XCTAssertEqual(detail.records.map(\.rawExecutableName), ["CPU leader", "Second", "Third", "Fourth", "Fifth"], "CPU top five remains CPU-ranked")
        XCTAssertEqual(detail.records.map { $0.cpuPercent.value }, [240, 80, 40, 20, 10], "CPU remains unclamped")
        XCTAssertEqual(detail.memoryRecords.map(\.rawExecutableName), ["Low CPU memory leader", "Sixth", "Fifth", "Fourth", "Third"], "RSS ranking must read beyond the CPU top five")
        XCTAssertEqual(detail.memoryRecords.map(\.rssBytes), [900, 600, 500, 400, 300].map { UInt64($0 * 1024) }, "RSS descending with KiB converted by 1024")
    }

    func testRSSParserRejectsMalformedNegativeAndOverflowingRows() throws {
        let (detail, _) = try rssRead("""
        %CPU RSS COMM
        90 nope Malformed
        80 -1 Negative
        70 18446744073709551616 Integer overflow
        60 18014398509481984 Byte multiplication overflow
        50 1.5 Fractional RSS
        40 nan NaN RSS
        30 inf Infinite RSS
        20 1024 Good
        10 0 Zero
        """)
        XCTAssertEqual(detail.memoryRecords.map(\.rawExecutableName), ["Good", "Zero"], "Only valid nonnegative integral RSS rows survive")
        XCTAssertEqual(detail.memoryRecords.map(\.rssBytes), [1_048_576, 0], "1024 KiB is 1048576 bytes and zero is valid")
    }

    func testRSSParserPreservesUnicodeSpacesDuplicatesAndDeterministicTies() throws {
        let input = """
        %CPU RSS COMM
        5 4096 Zulu worker
        4 4096 Twin
        3 4096 عامل 🧪 処理
        2 4096 Twin
        1 1024 Café helper with spaces
        0 0 Last
        """
        let (first, _) = try rssRead(input)
        let (again, _) = try rssRead(input)
        let names = first.memoryRecords.map(\.rawExecutableName)
        XCTAssertEqual(names.count, 5, "RSS output is independently capped at five")
        XCTAssertEqual(names.filter { $0 == "Twin" }.count, 1, "B7: two processes of one program are one row")
        XCTAssertEqual(first.memoryRecords.first { $0.rawExecutableName == "Twin" }?.processCount, 2)
        XCTAssertTrue(names.contains("عامل 🧪 処理"), "Unicode name survives parsing")
        XCTAssertEqual(names[3], "Café helper with spaces", "Spaces are part of the process name")
        XCTAssertEqual(first.memoryRecords.map(\.rssBytes), [8_388_608, 4_194_304, 4_194_304, 1_048_576, 0], "The program's total leads; equal RSS values precede lower RSS")
        XCTAssertEqual(again.memoryRecords.map(\.rawExecutableName), names, "Same input has deterministic tie order without specifying a tie algorithm")
    }

    func testProcessPayloadKeepsIndependentBoundedRankingsAndRSSBytes() throws {
        let cpu = (1...5).map { ProcessRecord(rawExecutableName: "CPU \($0)", cpuPercent: number(Double(6 - $0))!, rssBytes: 1024)! }
        let memory = (1...5).map { ProcessRecord(rawExecutableName: "RSS \($0)", cpuPercent: number(0)!, rssBytes: UInt64(6 - $0) * 1_048_576)! }
        let detail = try XCTUnwrap(ProcessDetail(records: cpu, memoryRecords: memory), "Two independent top-five lists are valid even with ten distinct processes")
        XCTAssertEqual(detail.records.map(\.rawExecutableName), cpu.map(\.rawExecutableName), "CPU records retain their own ranking")
        XCTAssertEqual(detail.memoryRecords.map(\.rawExecutableName), memory.map(\.rawExecutableName), "Memory records retain an independent ranking")
        XCTAssertEqual(detail.memoryRecords.map(\.rssBytes), [5, 4, 3, 2, 1].map { UInt64($0) * 1_048_576 }, "Payload preserves RSS byte counts")
        XCTAssertNil(ProcessDetail(records: cpu + [cpu[0]], memoryRecords: memory), "CPU result is still capped at five")
        XCTAssertNil(ProcessDetail(records: cpu, memoryRecords: memory + [memory[0]]), "Memory result is independently capped at five")
        let legacy = ProcessRecord(rawExecutableName: "CPU-only", cpuPercent: number(1)!)!
        XCTAssertNil(legacy.rssBytes, "Legacy CPU-only data must not invent zero RSS")
        XCTAssertTrue(ProcessDetail(records: [legacy])!.memoryRecords.isEmpty, "Legacy CPU-only list is not a memory ranking")
    }

    func testRSSProcessOutputBoundAndFailedShellNeverProduceACompleteRanking() {
        for data in [nil, Data(repeating: 65, count: (1 << 20) + 1), Data([0xff, 0xfe])] as [Data?] {
            let f = Fixture(["shell"]); f.shellData = data
            let outcome = read(f, .processDetail, detail: .processes).outcome
            if case .result(let result) = outcome {
                XCTFail("Failed, oversized or invalid UTF-8 process output must not become a complete ranking: \(result.details.count) details")
            }
            XCTAssertEqual(f.shellArguments.count, 1, "No retry or unbounded second process read")
        }
    }

    // MARK: - B7 step 3 (Issue #463): processes grouped by app before ranking

    private func groupedRead(_ text: String, _ f: Fixture = Fixture(["shell"]), capture: Double = 2,
                             file: StaticString = #filePath, line: UInt = #line) throws -> (ProcessDetail, DetailCompleteness?) {
        f.shellData = Data(text.utf8)
        let outcome = read(f, .processDetail, detail: .processes, capture: capture).outcome
        guard case .result(let result) = outcome, case .available(.processes(let detail))? = result.details.first?.state else {
            XCTFail("Expected process detail", file: file, line: line)
            throw NSError(domain: "GroupedFixture", code: 1)
        }
        return (detail, result.details.first?.completeness)
    }

    private let scenario = """
      PID  %CPU      TIME    RSS COMM
      101  30.0   0:01.00   1000 /Applications/Claude.app/Contents/MacOS/Claude
      102  25.0   0:01.00   2000 /Applications/Claude.app/Contents/Frameworks/Claude Helper (Renderer).app/Contents/MacOS/Claude Helper (Renderer)
      201  22.0   0:01.00    500 /System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/Resources/WindowServer
      301  18.0   0:01.00   3000 /System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent
      302  16.0   0:01.00   3000 /System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent
      401  14.0   0:01.00    100 /Applications/zoom.us.app/Contents/Frameworks/cpthost.app/Contents/MacOS/cpthost
      501   9.0   0:01.00    200 /usr/sbin/somed
      103   8.0   0:01.00   4000 /Applications/Claude.app/Contents/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper
      601   2.0   0:01.00     50 /Users/fixture/.local/bin/claude
      701   1.0   0:01.00     10 kernel_task
    """

    func testPsIsAskedForFullPaths() throws {
        let f = Fixture(["shell"])
        _ = try groupedRead(scenario, f)
        XCTAssertEqual(f.shellArguments, [["-Aeo", "pid,pcpu,time,rss,comm", "-r"]], "no -c, so COMM is the full path")
        XCTAssertEqual(f.events.filter { $0 == "shell:/bin/ps:10.0:1048576" }.count, 1, "still one bounded ps call per reading")
    }

    func testAnAppsProcessesBecomeOneRowWithTheirSums() throws {
        let (detail, completeness) = try groupedRead(scenario)
        let claude = try XCTUnwrap(detail.records.first)
        XCTAssertEqual(claude.rawExecutableName, "Claude")
        XCTAssertEqual(claude.groupKey, "/Applications/Claude.app")
        XCTAssertEqual(claude.kind, .app)
        XCTAssertEqual(claude.processCount, 3)
        XCTAssertEqual(claude.cpuPercent.value, 63, "30 + 25 + 8")
        XCTAssertEqual(claude.rssBytes, 7000 * 1024)
        XCTAssertEqual(claude.pid, 101, "the busiest member's pid")
        XCTAssertEqual(detail.memoryRecords.first?.groupKey, "/Applications/Claude.app", "memory is ranked by the app's total too")
        XCTAssertEqual(completeness, .complete)
    }

    func testSystemProcessesGetTheirPlainGroup() throws {
        let (detail, _) = try groupedRead(scenario)
        XCTAssertEqual(detail.records.map(\.rawExecutableName), ["Claude", "Web pages", "Screen display", "zoom.us", "somed"])
        let pages = try XCTUnwrap(detail.records.first { $0.groupKey == "system:web-pages" })
        XCTAssertEqual(pages.kind, .webContent)
        XCTAssertEqual(pages.processCount, 2)
        XCTAssertEqual(pages.cpuPercent.value, 34)
        XCTAssertEqual(detail.records.first { $0.rawExecutableName == "Screen display" }?.groupKey, "system:window-server")
        let somed = try XCTUnwrap(detail.records.first { $0.rawExecutableName == "somed" })
        XCTAssertEqual(somed.groupKey, "process:/usr/sbin/somed")
        XCTAssertEqual(somed.kind, .system)
    }

    func testTheTopFiveAreChosenAfterGrouping() throws {
        // Each helper alone is below the fifth row; together their app leads.
        let (detail, _) = try groupedRead("""
          PID  %CPU      TIME    RSS COMM
           1  20.0   0:01.00     10 /usr/bin/a
           2  19.0   0:01.00     10 /usr/bin/b
           3  18.0   0:01.00     10 /usr/bin/c
           4  17.0   0:01.00     10 /usr/bin/d
           5  16.0   0:01.00     10 /usr/bin/e
          10   9.0   0:01.00   9000 /Applications/Busy.app/Contents/MacOS/Busy
          11   9.0   0:01.00   9000 /Applications/Busy.app/Contents/Frameworks/Busy Helper.app/Contents/MacOS/Busy Helper
          12   9.0   0:01.00   9000 /Applications/Busy.app/Contents/Frameworks/Busy Helper.app/Contents/MacOS/Busy Helper
        """)
        XCTAssertEqual(detail.records.first?.rawExecutableName, "Busy")
        XCTAssertEqual(detail.records.first?.cpuPercent.value, 27)
        XCTAssertEqual(detail.records.count, 5)
        XCTAssertEqual(detail.memoryRecords.first?.rssBytes, 27000 * 1024)
    }

    func testAToolInTheUsersOwnBinFolderIsMarkedAndABareNameIsLookedUp() throws {
        let (tools, _) = try groupedRead("  PID %CPU TIME RSS COMM\n 601 2.0 0:01.00 50 /Users/fixture/.local/bin/claude\n 701 1.0 0:01.00 10 kernel_task\n")
        XCTAssertEqual(tools.records.first?.kind, .tool)
        XCTAssertEqual(tools.records.first?.rawExecutableName, "claude")
        XCTAssertEqual(tools.records.last?.rawExecutableName, "macOS kernel", "a COMM without a path is still looked up")
    }

    func testTheLiveRateFollowsTheFullPathSoAReusedPidStartsOver() throws {
        let f = Fixture(["shell"])
        _ = try groupedRead("  PID %CPU TIME RSS COMM\n 20 5.0 0:01.00 1 /usr/bin/tool\n", f, capture: 100)
        let (same, _) = try groupedRead("  PID %CPU TIME RSS COMM\n 20 5.0 0:02.00 1 /usr/bin/tool\n", f, capture: 105)
        XCTAssertEqual(same.records.first?.cpuPercent.value, 20, "1 s in 5 s is 20 %")
        let (reused, _) = try groupedRead("  PID %CPU TIME RSS COMM\n 20 7.0 0:03.00 1 /opt/other/bin/tool\n", f, capture: 110)
        XCTAssertEqual(reused.records.first?.cpuPercent.value, 7, "the same pid and file name in another folder is another program: ps's estimate")
    }

    func testAGroupWhoseMemoryOverflowsIsDroppedAndTheReadingIsPartial() throws {
        let (detail, completeness) = try groupedRead("""
          PID  %CPU      TIME    RSS COMM
           1  10.0   0:01.00   9007199254740992 /Applications/Huge.app/Contents/MacOS/Huge
           2  10.0   0:01.00   9007199254740992 /Applications/Huge.app/Contents/MacOS/Huge Helper
           3   1.0   0:01.00   1 /usr/bin/fine
        """)
        XCTAssertEqual(detail.records.map(\.rawExecutableName), ["fine"])
        XCTAssertEqual(completeness, .partial)
    }

    func testALongPathIsKeptAndOnlyAnOverlongOneFallsBackToTheName() throws {
        let deep = "/usr/libexec/" + String(repeating: "folder/", count: 40) + "deepd"
        XCTAssertGreaterThan(deep.count, 256)
        let deeper = "/usr/libexec/" + String(repeating: "folder/", count: 160) + "deeperd"
        XCTAssertGreaterThan(deeper.utf8.count, 1024)
        let (detail, completeness) = try groupedRead("  PID %CPU TIME RSS COMM\n 1 5.0 0:01.00 1 \(deep)\n 2 4.0 0:01.00 1 \(deeper)\n")
        XCTAssertEqual(detail.records.map(\.rawExecutableName), ["deepd", "deeperd"])
        XCTAssertEqual(detail.records.map(\.groupKey), ["process:" + deep, "process:deeperd"])
        XCTAssertEqual(detail.records.map(\.kind), [.system, .system])
        XCTAssertEqual(completeness, .complete, "a long path is not an error")
    }

    func testAnOverlongPathOrAppNameIsLeftOutAndMarksTheReadingPartial() throws {
        let tooLong = "/usr/libexec/" + String(repeating: "folder/", count: 600) + "farawayd"
        XCTAssertGreaterThan(tooLong.utf8.count, 4096)
        let longest = "/usr/libexec/" + String(repeating: "f/", count: (4096 - 20) / 2) + "edged"
        XCTAssertLessThanOrEqual(longest.utf8.count, 4096)
        let (paths, pathsCompleteness) = try groupedRead("  PID %CPU TIME RSS COMM\n 1 5.0 0:01.00 1 \(tooLong)\n 2 4.0 0:01.00 1 \(longest)\n 3 3.0 0:01.00 1 /usr/bin/fine\n")
        XCTAssertEqual(paths.records.map(\.rawExecutableName), ["edged", "fine"], "a path at the limit is kept; one past it is left out")
        XCTAssertEqual(pathsCompleteness, .partial)
        let wide = "/Applications/" + String(repeating: "漢", count: 300) + ".app/Contents/MacOS/x"
        let (apps, appsCompleteness) = try groupedRead("  PID %CPU TIME RSS COMM\n 1 5.0 0:01.00 1 \(wide)\n 2 3.0 0:01.00 1 /usr/bin/fine\n")
        XCTAssertEqual(apps.records.map(\.rawExecutableName), ["fine"], "an app name too long to show is left out, never cut into a guess")
        XCTAssertEqual(appsCompleteness, .partial)
    }

    private final class FakeShell {
        var events:[String]=[];var polls:[Shell.PollResult]=[.ready]
        var reads:[Shell.ReadResult]=[.bytes(Data("ok".utf8)),.eof]
        var now:UInt64=0;var launchOK=true;var nonblockingOK=true;var live=false
        var normal=true;var code:Int32=0;var ignoresTERM=false
        func operations() -> Shell.Operations {
            .init(pipe:{self.events.append("pipe");return(70,71)},
                  launch:{_,_,_ in self.events.append("launch");return self.launchOK},
                  nonblocking:{_ in self.events.append("nonblocking");return self.nonblockingOK},
                  poll:{_,ms in self.events.append("poll:\(ms)");self.now += UInt64(ms)*1_000_000;return self.polls.isEmpty ? .timeout:self.polls.removeFirst()},
                  read:{_,cap in self.events.append("read:\(cap)");return self.reads.isEmpty ? .eof:self.reads.removeFirst()},
                  clock:{self.events.append("clock");return self.now},
                  running:{self.events.append("running");return self.live},
                  exitStatus:{self.events.append("status");return(self.normal,self.code)},
                  sleep:{us in self.events.append("sleep:\(us)");self.now += UInt64(us)*1000},
                  terminate:{self.events.append("TERM");if !self.ignoresTERM{self.live=false}},
                  kill:{self.events.append("KILL");self.live=false},
                  wait:{self.events.append("wait")},close:{self.events.append("close:\($0)")})
        }
    }
    func testShellInjectedLoopSuccessFailuresAndOwnership() {
        for name in ["success","launch","nonblocking","poll-error","poll-invalid","poll-eintr","read-error","read-eintr","read-again","nonzero","signal","exact-cap","cap-plus-one","deadline","eof-wait-deadline","term-kill"] {
            let f=FakeShell();var output:Data?=Data("ok".utf8)
            switch name {
            case "launch":f.launchOK=false;output=nil
            case "nonblocking":f.nonblockingOK=false;f.live=true;output=nil
            case "poll-error":f.polls=[.failure];output=nil
            case "poll-invalid":f.polls=[.invalid];output=nil
            case "poll-eintr":f.polls=[.interrupted,.ready]
            case "read-error":f.reads=[.bytes(Data("partial".utf8)),.failure];output=nil
            case "read-eintr":f.reads=[.interrupted,.bytes(Data("ok".utf8)),.eof]
            case "read-again":f.reads=[.wouldBlock,.bytes(Data("ok".utf8)),.eof];f.polls=[.ready,.ready]
            case "nonzero":f.code=1;output=nil
            case "signal":f.normal=false;output=nil
            case "exact-cap":output=Data(repeating:65,count:1<<20);f.reads=Array(repeating:.bytes(Data(repeating:65,count:65536)),count:16)+[.eof]
            case "cap-plus-one":f.reads=Array(repeating:.bytes(Data(repeating:65,count:65536)),count:16)+[.bytes(Data([65])),.eof];output=nil
            case "deadline":f.polls=[];f.live=true;output=nil
            case "eof-wait-deadline":f.live=true;output=nil
            case "term-kill":f.polls=[];f.live=true;f.ignoresTERM=true;output=nil
            default:break
            }
            let result=Shell.run("/fixture/tool",["synthetic"],timeout:0.3,operations:f.operations())
            f.events.append("terminal")
            if name == "success" || name == "term-kill" {
                for event in ["close:70","close:71","wait"] { ordered(f.events,event,"terminal","LC.shell.\(name).\(event)-before-return") }
                if name == "term-kill" {
                    ordered(f.events,"TERM","KILL","LC.shell.stop-order")
                    ordered(f.events,"KILL","wait","LC.shell.reap-after-kill")
                }
            }
            equal(result,output,"NR05.shell.\(name).output")
            equal(f.events.contains("pipe"),true,"NR05.shell.\(name).entry")
            if f.events.contains("pipe") {
                equal(f.events.filter{$0 == "close:70"}.count,1,"NR05.shell.\(name).read-close")
                equal(f.events.filter{$0 == "close:71"}.count,1,"NR05.shell.\(name).write-close")
                equal(f.events.filter{$0 == "wait"}.count,name == "launch" ? 0:1,"NR05.shell.\(name).wait")
                if name == "term-kill" {
                    equal(f.events.filter{$0 == "TERM"}.count,1,"NR05.shell.term-kill.term")
                    equal(f.events.filter{$0 == "KILL"}.count,1,"NR05.shell.term-kill.kill")
                    XCTAssertGreaterThanOrEqual(f.now,2_300_000_000)
                }
            } else { XCTFail("Not reached: NR05.shell.\(name).loop-cleanup: no pipe") }
        }
    }

    func testTopologyVerifiedMappingBoundsAndParentOwnership() {
        for name in ["verified","duplicate-id","missing-cluster","levels-nine","cpus-1025"] {
            let f=Fixture(cpuOps);f.entries=[11]
            f.scalars["hw.nperflevels"]=bytes(Int32(name == "levels-nine" ? 9:1))
            f.scalars["hw.perflevel0.logicalcpu"]=bytes(Int32(name == "cpus-1025" ? 1025:1))
            f.scalars["hw.perflevel0.name"]=Data("Fixture\0".utf8)
            f.properties["11:logical-cpu-id"] = .number(0)
            f.properties["11:cluster-type"] = .bytes(Data("P\0".utf8))
            if name == "duplicate-id" { f.entries=[11,12];f.properties["12:logical-cpu-id"] = .number(0);f.properties["12:cluster-type"] = .bytes(Data("P\0".utf8)) }
            if name == "missing-cluster" { f.properties.removeValue(forKey:"11:cluster-type") }
            let verified=name == "verified"
            let level=CPULevel(name:"Fixture",cpuIndices:[0],busyPercent:number(30),coreBusyPercents:[number(30)])!
            let baseline=CPULevel(name:"Fixture",cpuIndices:[0],busyPercent:nil)!
            let result=read(f,.cpuFast,metrics:["cpu.usage"],detail:.cpu,state:.cpu(ticks:[0,0,0,0],capturedAt:1,topology:[baseline]))
            if name == "levels-nine" || name == "cpus-1025" {
                equal(result.outcome,.failed(.oversized),"NR04.topology.\(name)")
            } else {
                equal(result.outcome,expected([("cpu.usage",.percent,.available(number(30)!))],kind:.cpu,detail:.cpu(CPUDetail(userPercent:number(20)!,systemPercent:number(10)!,idlePercent:number(70)!,loadAverages:[number(0),number(2),number(3)],topologyVerified:verified,levels:[level])!)),"NR04.topology.\(name)")
            }
            let oversized = name == "levels-nine" || name == "cpus-1025"
            entry(f,oversized ? "host":"entry:IODeviceTree:/cpus","NR03.topology.\(name)")
            // Oversized topology is refused before the device tree is opened, so there is nothing to clean up.
            equal(f.events.contains("entry:IODeviceTree:/cpus"),!oversized,"NR03.topology.\(name).parent-opened-only-within-bounds")
            if f.events.contains("entry:IODeviceTree:/cpus") {
                equal(f.events.filter{$0 == "release:9"}.count,1,"NR03.topology.\(name).parent")
                for token in name == "duplicate-id" ? [UInt64(11),12] : [11] {
                    equal(f.events.filter{$0 == "release:\(token)"}.count,1,"LC.topology.\(name).entry-\(token)")
                    equal(f.events.filter{$0 == "release:\(1000000+token)"}.count,name == "missing-cluster" ? 1:2,"LC.topology.\(name).properties-\(token)")
                }
                if f.events.contains("children:IODeviceTree") { equal(f.events.filter{$0 == "release:10"}.count,1,"NR03.topology.\(name).iterator") }
                else { XCTFail("Not reached: NR03.topology.\(name).child-cleanup: no child iterator") }
            }
        }
    }

    func testHIDClientFailureIOPSCapAndIndependentFanMaximum() {
        let failed=Fixture(sensorOps);failed.hidClientOK=false;failed.smcOpenOK=false
        equal(read(failed,.sensors,detail:.sensors).outcome,expected(kind:.sensors,detail:.sensors(SensorsDetail(hidCapability:.unavailable,cpuMaximum:nil,cpuAverage:nil,ssd:nil,battery:nil,fans:[])!)),"NR03.hid.client-failure.detail")
        entry(failed,"hidOpen","NR03.hid.client-failure")
        if failed.events.contains("hidOpen") {
            equal(failed.events.filter{$0 == "close:library:50"}.count,1,"NR03.hid.client-failure.library-close")
            equal(failed.events.filter{$0 == "hidServices"}.count,0,"NR03.hid.client-failure.no-services")
        } else { XCTFail("Not reached: NR03.hid.client-failure.cleanup: library not acquired") }
        let cap=Fixture(["powerSnapshot","powerList","powerItem","powerDescription","release","powerAdapter","ioIterator","ioNext","ioProperty"]);cap.powerSources=Array(1...1025)
        equal(read(cap,.batteryCharge,detail:.batteryCharge).outcome,.failed(.oversized),"NR03.iops.cap-plus-one")
        entry(cap,"powerList","NR03.iops.cap-plus-one")
        if cap.events.contains("powerList") {
            equal(cap.events.filter{$0 == "powerItem"}.count,0,"NR03.iops.cap-plus-one.no-item-copy")
            cleanup(cap,acquired:"powerList",expected:["release:32","release:30"],"NR03.iops.cap-plus-one")
        } else { XCTFail("Not reached: NR03.iops.cap-plus-one.no-item-copy-cleanup: no list acquired") }
        for (name,maximum,valid) in [("negative",-1.0,nil),("above",Double(Float(100000).nextUp),nil),("nan",Double.nan,nil),("inf",Double.infinity,nil),("zero",0.0,0.0)] as [(String,Double,Double?)] {
            let f=Fixture(sensorOps);f.smcReplies=smcNumber(1)+smcNumber(1000)+smcNumber(maximum)
            equal(read(f,.sensors,metrics:["sensors.temperature","sensors.fan-speed"],detail:.sensors).outcome,sensors(nil,nil,nil,nil,[FanRecord(rpm:number(1000)!,maximum:number(valid))!]),"NR04b.fan.maximum.\(name)")
        }
        for (name,raw) in [("fraction",NSNumber(value:1.5)),("boolean",NSNumber(value:true)),("unsigned-overflow",NSNumber(value:UInt64.max))] {
            let f=Fixture(["powerSnapshot","powerList","powerItem","powerDescription","release","powerAdapter","ioIterator","ioNext","ioProperty"])
            f.power = .dictionary(["Type":.string("InternalBattery"),"Current Capacity":.number(raw),"Max Capacity":.number(100),"Is Charging":.string("wrong")])
            equal(read(f,.batteryCharge,metrics:["battery.charge"],detail:.batteryCharge).outcome,expected([("battery.charge",.percent,.unavailable(.failed))],kind:.batteryCharge,detail:.batteryCharge(BatteryChargeDetail(presence:.present,chargePercent:nil,charging:nil)!)),"NR04b.charge.bridge.\(name)")
        }
    }
    func testNativeAcceptedStateIdentityRecoveryAndOverflowLatch() {
        let f=disk(110,240)
        let before=ModuleProposedState.nativeDisk(devices:[.init(identity:501,read:100,written:200)],capturedAt:1)
        equal(read(f,.diskFast,metrics:["disk.read-rate","disk.write-rate"],state:before).outcome,expected([("disk.read-rate",.bytesPerSecond,.available(number(10)!)),("disk.write-rate",.bytesPerSecond,.available(number(40)!))]),"NR02.disk.stable-id-rate")
        let changed=disk(110,240);changed.diskIdentity=502
        let reset=read(changed,.diskFast,metrics:["disk.read-rate","disk.write-rate"],state:before)
        equal(reset.outcome,expected([("disk.read-rate",.bytesPerSecond,.measuring),("disk.write-rate",.bytesPerSecond,.measuring)]),"NR02.disk.identity-change")
        equal(reset.proposedState,.nativeDisk(devices:[.init(identity:502,read:110,written:240)],capturedAt:2),"NR02.disk.identity-change.baseline")
        let recovered=disk(110,240);recovered.diskIdentity=502
        if reset.proposedState == .unchanged { XCTFail("Not reached: NR02.disk.actual-candidate-zero-recovery: identity-change read returned no native disk baseline") }
        let recovery=read(recovered,.diskFast,metrics:["disk.read-rate","disk.write-rate"],state:reset.proposedState,capture:3)
        equal(recovery.outcome,expected([("disk.read-rate",.bytesPerSecond,.available(number(0)!)),("disk.write-rate",.bytesPerSecond,.available(number(0)!))],capture:3),"NR02.disk.actual-candidate-zero-recovery")
        equal(recovery.proposedState,.nativeDisk(devices:[.init(identity:502,read:110,written:240)],capturedAt:3),"NR02.disk.actual-candidate-zero-recovery.baseline")
        if recovery.proposedState == .unchanged { XCTFail("Not reached: NR02.disk.identity-return-501: recovery read returned no identity-502 baseline") }
        let returned=disk(110,240)
        let reprime=read(returned,.diskFast,metrics:["disk.read-rate","disk.write-rate"],state:recovery.proposedState,capture:4)
        equal(reprime.outcome,expected([("disk.read-rate",.bytesPerSecond,.measuring),("disk.write-rate",.bytesPerSecond,.measuring)],capture:4),"NR02.disk.identity-return-501")
        equal(reprime.proposedState,.nativeDisk(devices:[.init(identity:501,read:110,written:240)],capturedAt:4),"NR02.disk.identity-return-501.baseline")
        let network=Fixture(["sysctlSize","sysctlRead"]);network.route=route()
        let latched=ModuleProposedState.nativeNetwork(interfaces:[.init(name:"en0",index:1,received:100,sent:200)],capturedAt:1,totalIn:nil,totalOut:7)
        let actual=read(network,.networkFast,metrics:["network.download-rate","network.upload-rate"],detail:.networkTraffic,state:latched)
        equal(actual.outcome,traffic(10,40,nil,47,coverage:.unavailable),"NR02.network.overflow-latch-preserved")
        equal(actual.proposedState,.nativeNetwork(interfaces:[.init(name:"en0",index:1,received:110,sent:240)],capturedAt:2,totalIn:nil,totalOut:47),"NR02.network.overflow-latch-candidate")
        let rename=Fixture(["sysctlSize","sysctlRead"]);rename.route=route(name:"en1")
        equal(read(rename,.networkFast,metrics:["network.download-rate","network.upload-rate"],detail:.networkTraffic,state:latched).outcome,traffic(nil,nil,nil,7,coverage:.unavailable),"NR01.network.name-change-no-fake-zero")
        let large=disk(NSNumber(value:UInt64.max),NSNumber(value:UInt64.max))
        equal(read(large,.diskFast,metrics:["disk.read-rate","disk.write-rate"],state:.disk(read:0,written:0,capturedAt:1)).outcome,expected([("disk.read-rate",.bytesPerSecond,.available(number(Double(UInt64.max))!)),("disk.write-rate",.bytesPerSecond,.available(number(Double(UInt64.max))!))]),"NR04b.rates.large-finite")
        let tiny=disk(1,1)
        equal(read(tiny,.diskFast,metrics:["disk.read-rate"],state:.disk(read:0,written:0,capturedAt:0),capture:Double.leastNonzeroMagnitude).outcome,expected([("disk.read-rate",.bytesPerSecond,.unavailable(.failed))],capture:Double.leastNonzeroMagnitude),"NR04b.rates.division-infinity")
    }
    func testNativeReaderDeinitOwnsResources() {
        // Do not access f.reader: that intentionally retained fixture reader would form a
        // fixture->reader->closure cycle. This reader has only the local strong owner.
        let f=Fixture(sensorOps);f.hid=[1];f.names=[1:"PMU tdie0"];f.temperatures=[1:42]
        var reader:ModuleNativeReaders?=ModuleNativeReaders(operations:f.operations())
        weak var weakReader=reader
        let request=RichAcquisitionRequest(source:.sensors,acquisitionID:71,generation:9,metrics:[],details:[.sensors])!
        let actual=reader?.read(request,state:.unchanged,capture:2,wall:wall,cancelled:{false})
        equal(actual?.outcome,expected(kind:.sensors,detail:.sensors(SensorsDetail(hidCapability:.available,cpuMaximum:number(42),cpuAverage:number(42),ssd:nil,battery:nil,fans:[])!)),"NR03.deinit.body-result")
        reader=nil
        equal(weakReader == nil,true,"NR03.deinit.reader-released.control")
        entry(f,"hidOpen","NR03.deinit")
        if f.events.contains("hidOpen") {
            for token in ["release:101","release:52","release:51","close:library:50","release:60","close:smc:61"] {
                equal(f.events.filter{$0 == token}.count,1,"NR03.deinit.\(token)")
            }
            XCTAssertLessThan(f.events.firstIndex(of:"release:51") ?? Int.max,f.events.firstIndex(of:"close:library:50") ?? Int.min)
        } else { XCTFail("Not reached: NR03.deinit.cleanup: no native ownership acquired") }
    }

    func testNetworkAggregateOverflowRateOverflowAndActualCandidateRecovery() {
        let ops:Set<String>=["sysctlSize","sysctlRead"]
        let initial:[ModuleInterfaceCounters]=[.init(name:"en0",index:1,received:0,sent:0),.init(name:"en1",index:2,received:0,sent:0)]
        let f=Fixture(ops);f.route=route(rx:.max,tx:3)+route(index:2,name:"en1",rx:1,tx:4)
        let first=read(f,.networkFast,metrics:["network.download-rate","network.upload-rate"],detail:.networkTraffic,state:.nativeNetwork(interfaces:initial,capturedAt:1,totalIn:0,totalOut:0))
        equal(first.outcome,traffic(nil,7,0,7,coverage:.unavailable),"R2.network.aggregate-delta-overflow")
        equal(first.proposedState,.nativeNetwork(interfaces:[],capturedAt:2,totalIn:0,totalOut:7),"R2.network.aggregate-overflow-clears-baseline")
        let upload=Fixture(ops);upload.route=route(rx:3,tx:.max)+route(index:2,name:"en1",rx:4,tx:1)
        let uploadResult=read(upload,.networkFast,metrics:["network.download-rate","network.upload-rate"],detail:.networkTraffic,state:.nativeNetwork(interfaces:initial,capturedAt:1,totalIn:0,totalOut:0))
        equal(uploadResult.outcome,traffic(7,nil,7,0,coverage:.unavailable),"R2.network.upload-aggregate-delta-overflow")
        equal(uploadResult.proposedState,.nativeNetwork(interfaces:[],capturedAt:2,totalIn:7,totalOut:0),"R2.network.upload-aggregate-clears")
        entry(upload,"size:route","R2.network.upload-aggregate")
        let r=Fixture(ops);r.route=route(rx:5,tx:6)
        let next=read(r,.networkFast,metrics:["network.download-rate","network.upload-rate"],detail:.networkTraffic,state:first.proposedState,capture:3)
        equal(next.outcome,expected([("network.download-rate",.bytesPerSecond,.measuring),("network.upload-rate",.bytesPerSecond,.measuring)],kind:.networkTraffic,detail:.networkTraffic(NetworkTrafficDetail(downRate:nil,upRate:nil,totalIn:0,totalOut:7,coverage:.complete)!),capture:3),"R2.network.aggregate-recovery-reprime")
        let zero=Fixture(ops);zero.route=r.route
        equal(read(zero,.networkFast,metrics:["network.download-rate","network.upload-rate"],detail:.networkTraffic,state:next.proposedState,capture:4).outcome,expected([("network.download-rate",.bytesPerSecond,.available(number(0)!)),("network.upload-rate",.bytesPerSecond,.available(number(0)!))],kind:.networkTraffic,detail:.networkTraffic(NetworkTrafficDetail(downRate:number(0),upRate:number(0),totalIn:0,totalOut:7,coverage:.complete)!),capture:4),"R2.network.aggregate-recovery-zero")
        let tiny=Fixture(ops);tiny.route=route(rx:1,tx:1)
        let before=ModuleProposedState.nativeNetwork(interfaces:[.init(name:"en0",index:1,received:0,sent:0)],capturedAt:0,totalIn:4,totalOut:8)
        let overflow=read(tiny,.networkFast,metrics:["network.download-rate","network.upload-rate"],detail:.networkTraffic,state:before,capture:Double.leastNonzeroMagnitude)
        equal(overflow.outcome,expected([("network.download-rate",.bytesPerSecond,.unavailable(.failed)),("network.upload-rate",.bytesPerSecond,.unavailable(.failed))],kind:.networkTraffic,detail:.networkTraffic(NetworkTrafficDetail(downRate:nil,upRate:nil,totalIn:4,totalOut:8,coverage:.unavailable)!),capture:Double.leastNonzeroMagnitude),"R2.network.rate-infinity")
        equal(overflow.proposedState,.nativeNetwork(interfaces:[],capturedAt:Double.leastNonzeroMagnitude,totalIn:4,totalOut:8),"R2.network.rate-infinity-clears")
        let prime=Fixture(ops);prime.route=tiny.route
        let primed=read(prime,.networkFast,metrics:["network.download-rate","network.upload-rate"],detail:.networkTraffic,state:overflow.proposedState)
        equal(primed.proposedState,.nativeNetwork(interfaces:[.init(name:"en0",index:1,received:1,sent:1)],capturedAt:2,totalIn:4,totalOut:8),"R2.network.rate-recovery-prime")
        let stable=Fixture(ops);stable.route=tiny.route
        equal(read(stable,.networkFast,metrics:["network.download-rate","network.upload-rate"],detail:.networkTraffic,state:primed.proposedState,capture:3).outcome,expected([("network.download-rate",.bytesPerSecond,.available(number(0)!)),("network.upload-rate",.bytesPerSecond,.available(number(0)!))],kind:.networkTraffic,detail:.networkTraffic(NetworkTrafficDetail(downRate:number(0),upRate:number(0),totalIn:4,totalOut:8,coverage:.complete)!),capture:3),"R2.network.rate-recovery-zero")
        entry(f,"size:route","R2.network.aggregate");entry(tiny,"size:route","R2.network.rate")
    }

    func testNativeNetworkNilTotalsSurviveActualFamilyWake() {
        let lock=NSLock();var snapshots:[ModuleProposedState]=[];var count=0
        let metric=MetricCatalog.standard.resolve("network.download-rate")!
        let outcome=expected([("network.download-rate",.bytesPerSecond,.measuring)])
        let latched=ModuleProposedState.nativeNetwork(interfaces:[.init(name:"en0",index:1,received:1,sent:2)],capturedAt:2,totalIn:nil,totalOut:9)
        let set=ModuleSourceSet(clock:{2},wallClock:{self.wall},acquire:{ _, state, _, _, _ in
            lock.lock();snapshots.append(state);count += 1;let first=count==1;lock.unlock()
            return .init(outcome:outcome,proposedState:first ? latched:.unchanged)
        })
        for source in set.sources where source.source == .networkFast {
            func invoke(_ id:UInt64) {
                let done=DispatchSemaphore(value:0)
                let request=RichAcquisitionRequest(source:.networkFast,acquisitionID:id,generation:1,metrics:[metric],details:[])!
                var started=false
                for _ in 0..<2000 {
                    if case .started = source.beginResult(request,completion:{ _ in done.signal();return true }) { started=true;break }
                    usleep(1000)
                }
                equal(started,true,"R2.worker.wake.start-\(id)")
                if started { equal(done.wait(timeout:.now()+2),.success,"R2.worker.wake.terminal-\(id)") }
            }
            invoke(1);invoke(2) // Probe after accepted commit and release.
            set.invalidateAll(epoch:77);invoke(3)
            set.invalidateAll(epoch:77);invoke(4)
        }
        lock.lock();let observed=snapshots;lock.unlock()
        equal(observed,[.unchanged,latched,.nativeNetwork(interfaces:[],capturedAt:2,totalIn:nil,totalOut:9),.nativeNetwork(interfaces:[],capturedAt:2,totalIn:nil,totalOut:9)],"R2.worker.wake.nil-latch-preserved-real-worker")
    }

    func testSysctlExactGrowthSlackEdgeAndReturnedByteBounds() {
        // Original native policy adds floor(size/8). 932068 + 116508 == 1048576.
        for (name,size,returned,failure) in [("exact",932068,0,Optional<SourceFailure>.none),("over",932069,0,.oversized),("negative-return",64,-1,.readFailed),("beyond-data",64,32,.readFailed),("negative-size",-1,0,.readFailed),("int-max-size",Int.max,0,.oversized)] {
            let f=Fixture(["sysctlSize","sysctlRead"]);f.route=route();f.routeSizes=[size]
            f.routeReads=[.success(name == "beyond-data" ? Data(repeating:0,count:4):f.route,returnedLength:name == "exact" ? f.route.count:returned)]
            let result=read(f,.networkFast,metrics:["network.download-rate","network.upload-rate"],detail:.networkTraffic)
            equal(result.outcome,failure.map{.failed($0)} ?? traffic(nil,nil,0,0,measuring:true),"R2.sysctl.\(name).outcome")
            entry(f,"size:route","R2.sysctl.\(name)")
            if f.events.contains("size:route") {
                let reads=f.events.filter{$0.hasPrefix("read:route:")}
                equal(reads,name == "exact" ? ["read:route:1048576"] : (name == "negative-return" || name == "beyond-data" ? ["read:route:72"]:[]),"R2.sysctl.\(name).allocation")
            } else { XCTFail("Not reached: R2.sysctl.\(name).allocation: size not reached") }
        }
        let scalar=Fixture(memOps);scalar.scalars["kern.memorystatus_level"]=Data(repeating:0,count:3)
        scalar.scalars["vm.swapusage"]=Data(repeating:0,count:MemoryLayout<xsw_usage>.size+1)
        equal(read(scalar,.memoryFast,metrics:["memory.used","memory.total"],detail:.memory).outcome,expected([("memory.used",.bytes,.available(number(52)!)),("memory.total",.bytes,.available(number(100)!))],kind:.memory,detail:.memory(MemoryDetail(total:100,app:32,wired:12,compressed:8,cached:28,used:52,swap:nil,pressureLevel:nil,freePercent:nil)!)),"R2.sysctl.scalar-byte-bounds")
    }

    func testAlternateSMCNumericPayloadSuccess() {
        for (type,payload,rpm) in [("fpe2",Data([0x0f,0xa1]),1000.25),("ui8 ",Data([255]),255),("ui16",Data([0x03,0xe8]),1000),("ui32",Data([0,1,0x86,0xa0]),100000)] {
            let f=Fixture(sensorOps);f.smcReplies=smcReply("ui8 ",Data([1]))+smcReply(type,payload)+smcReply("ui16",Data([0x03,0xe8]))
            equal(read(f,.sensors,metrics:["sensors.temperature","sensors.fan-speed"],detail:.sensors).outcome,sensors(nil,nil,nil,nil,[FanRecord(rpm:number(rpm)!,maximum:number(1000))!]),"R2.smc.encoding.\(type)")
            entry(f,"smcOpen","R2.smc.encoding.\(type)")
            f.reader.close();cleanup(f,acquired:"smcOpen",expected:["release:60","release:52","release:51","close:library:50","close:smc:61"],"R2.smc.encoding.\(type)")
        }
    }

    func testSCCollectionCountBeforeBorrowedTraversalAndOwnerRelease() {
        let ops:Set<String>=["interfaceList","interfaceRead","interfaceNext","freeInterfaces","numericAddress","scGlobal","scInterfaces","scInterface","release"]
        for count in [0,1,1024,1025] {
            let f=Fixture(ops);f.addresses=[.init(name:"en0",family:UInt8(AF_INET),address:Data([1]))]
            f.interfaces=(0..<count).map{.init(bsdName:"en\($0)",displayName:"Fixture \($0)")}
            let result=read(f,.networkDetail,detail:.networkInterface)
            equal(result.outcome,count>1024 ? .failed(.oversized):expected(kind:.networkInterface,detail:.networkInterface(NetworkInterfaceDetail(bsdName:"en0",displayName:count==0 ? nil:"Fixture 0",ipv4:"192.0.2.1")!)),"R2.sc.collection.\(count).outcome")
            entry(f,"scInterfaces","R2.sc.collection.\(count)")
            if f.events.contains("scInterfaces") {
                equal(f.events.filter{$0 == "release:42"}.count,1,"R2.sc.collection.\(count).owner-once")
                if count>1024 { equal(f.events.filter{$0 == "scInterface"}.count,0,"R2.sc.collection.cap-before-item") }
                else if count==0 { equal(f.events.filter{$0 == "scInterface"}.count,0,"R2.sc.collection.empty-no-item") }
                else { equal(f.events.contains("scInterface"),true,"R2.sc.collection.borrowed-item") }
            } else { XCTFail("Not reached: R2.sc.collection.\(count).release-cap: no owner acquired") }
        }
    }

    func testSupplementaryUnicodeLabelEdgesAndHealthJSONRepresentation() {
        for count in [256,257] {
            let label=String(repeating:"\u{1F600}",count:count);let f=gpu(n(0),model:label)
            equal(read(f,.gpuFast,metrics:["gpu.usage"],detail:.gpu).outcome,gpuExpected(0,model:count==256 ? label:nil,partial:count>256),"R2.label.supplementary.\(count)")
            entry(f,"iterator:IOAccelerator","R2.label.supplementary.\(count)")
        }
        // JSON has no NaN/Infinity literals. Overflow exponents are syntactically valid
        // JSON numbers but Foundation may reject them during decode; never construct NaN
        // with JSONSerialization or claim that a malformed document reaches field checks.
        // On this Foundation toolchain -1e400 decodes to NSNumber(-infinity); the
        // other three fixtures reject at decode. Expectations are fixed, not parsed here.
        for raw in ["NaN","Infinity","1e400","-1e400"] {
            let f=healthFallbackFixture()
            f.shellData=Data("{\"SPPowerDataType\":[{\"_name\":\"spbattery_information\",\"sppower_battery_health_info\":{\"sppower_battery_cycle_count\":\(raw),\"sppower_battery_health\":\"Good\"}}]}".utf8)
            assertHealthFallback(f, condition: raw == "-1e400" ? "Good" : nil,
                                 "R2.health.raw-json.\(raw).\(raw == "-1e400" ? "field-nonfinite":"decode-rejection")")
            entry(f,"shell:/usr/sbin/system_profiler:10.0:1048576","R2.health.raw-json.\(raw)")
        }
    }


    /// 1.2 CPU popover: each core's busy % from the same tick deltas as its cluster.
    func testCPUReadsEachCoreBusyPercentInClusterOrder() {
        let a=CPULevel(name:"Super",cpuIndices:[1,0],busyPercent:nil)!, b=CPULevel(name:"Performance",cpuIndices:[2],busyPercent:nil)!
        let state=ModuleProposedState.nativeCPU(ticks:Array(repeating:0,count:12),capturedAt:1,topology:[a,b],topologyVerified:true,cachedCPUCount:3)
        let f=Fixture(["host","releaseHost","cpuInfo","copyCPU","releaseCPU","loadAverage"])
        f.cpu = .init(token:20,cpuCount:3,cellCount:12)
        // Core 0 is 20 % busy, core 1 is 40 % (nice counts as busy), core 2 did not tick.
        f.cpuCells=[10,10,80,0, 20,10,60,10, 0,0,0,0]
        let result=read(f,.cpuFast,metrics:["cpu.usage"],detail:.cpu,state:state)
        let super_=CPULevel(name:"Super",cpuIndices:[1,0],busyPercent:number(30),coreBusyPercents:[number(40),number(20)])!
        let performance=CPULevel(name:"Performance",cpuIndices:[2],busyPercent:nil,coreBusyPercents:[nil])!
        equal(result.outcome,expected([("cpu.usage",.percent,.available(number(30)!))],kind:.cpu,detail:.cpu(CPUDetail(userPercent:number(20)!,systemPercent:number(10)!,idlePercent:number(70)!,loadAverages:[number(0),number(2),number(3)],topologyVerified:true,levels:[super_,performance])!)),"CPU1.2.per-core")
    }

    func testCPUCacheReuseSameCountTopologyRefreshAndExtremeCountGuard() {
        let cached=CPULevel(name:"Old",cpuIndices:[0],busyPercent:nil)!
        let state=ModuleProposedState.nativeCPU(ticks:[0,0,0,0],capturedAt:1,topology:[cached],topologyVerified:true,cachedCPUCount:1)
        let f=Fixture(["host","releaseHost","cpuInfo","copyCPU","releaseCPU","loadAverage"])
        let result=read(f,.cpuFast,metrics:["cpu.usage"],detail:.cpu,state:state)
        let live=CPULevel(name:"Old",cpuIndices:[0],busyPercent:number(30),coreBusyPercents:[number(30)])!
        equal(result.outcome,expected([("cpu.usage",.percent,.available(number(30)!))],kind:.cpu,detail:.cpu(CPUDetail(userPercent:number(20)!,systemPercent:number(10)!,idlePercent:number(70)!,loadAverages:[number(0),number(2),number(3)],topologyVerified:true,levels:[live])!)),"R2.cpu.cache-reuse")
        equal(result.proposedState,.nativeCPU(ticks:f.cpuCells,capturedAt:2,topology:[cached],topologyVerified:true,cachedCPUCount:1),"R2.cpu.cached-state")
        entry(f,"host","R2.cpu.cache-reuse")
        if f.events.contains("cpuInfo") { equal(f.events.filter{$0.hasPrefix("size:") || $0.hasPrefix("entry:") || $0.hasPrefix("children:")}.count,0,"R2.cpu.cache-no-topology-read") }
        else { XCTFail("Not reached: R2.cpu.cache-no-topology-read: CPU metadata not reached") }
        // Force/wake explicitly clears accepted cache. Same count with a changed name
        // must prime a new baseline; it must not compare new ticks to old identity.
        let refreshed=Fixture(cpuOps);refreshed.scalars["hw.nperflevels"]=bytes(Int32(1))
        refreshed.scalars["hw.perflevel0.logicalcpu"]=bytes(Int32(1));refreshed.scalars["hw.perflevel0.name"]=Data("New\0".utf8)
        refreshed.properties["11:logical-cpu-id"] = .number(0);refreshed.properties["11:cluster-type"] = .bytes(Data("P\0".utf8))
        let newLevel=CPULevel(name:"New",cpuIndices:[0],busyPercent:nil)!
        let fresh=read(refreshed,.cpuFast,metrics:["cpu.usage"],detail:.cpu,state:.unchanged)
        equal(fresh.outcome,expected([("cpu.usage",.percent,.measuring)],kind:.cpu,state:.measuring),"R2.cpu.same-count-refresh-measuring")
        equal(fresh.proposedState,.nativeCPU(ticks:refreshed.cpuCells,capturedAt:2,topology:[newLevel],topologyVerified:true,cachedCPUCount:1),"R2.cpu.same-count-new-identity")
        entry(refreshed,"entry:IODeviceTree:/cpus","R2.cpu.same-count-refresh")
        for count in [UInt32(1025),UInt32.max] {
            let extreme=Fixture(cpuOps);extreme.cpu = .init(token:20,cpuCount:count,cellCount:UInt32.max)
            equal(read(extreme,.cpuFast,metrics:["cpu.usage"],state:state).outcome,.failed(.oversized),"R2.cpu.count.\(count)")
            entry(extreme,"cpuInfo","R2.cpu.count.\(count)")
            if extreme.events.contains("cpuInfo") {
                equal(extreme.events.filter{$0.hasPrefix("copyCPU:")}.count,0,"R2.cpu.count.\(count).before-copy")
                cleanup(extreme,acquired:"cpuInfo",expected:["release:vm:20:\(UInt32.max)","release:host:7"],"R2.cpu.count.\(count)")
            } else { XCTFail("Not reached: R2.cpu.count.\(count).no-copy-release: native metadata not reached") }
        }
    }

    func testCancellationDuringActualNativeBodyThroughSourceSet() {
        let entered=DispatchSemaphore(value:0), resume=DispatchSemaphore(value:0), terminal=DispatchSemaphore(value:0)
        let f=Fixture(cpuOps);f.onCPUInfo={entered.signal();_ = resume.wait(timeout:.now()+3)}
        let set=ModuleSourceSet(clock:{2},wallClock:{self.wall},acquire:{ request,state,now,wall,cancelled in
            f.reader.read(request,state:state,capture:now,wall:wall,cancelled:cancelled)
        })
        defer { resume.signal() }
        let request=RichAcquisitionRequest(source:.cpuFast,acquisitionID:80,generation:1,metrics:[MetricCatalog.standard.resolve("cpu.usage")!],details:[])!
        for source in set.sources where source.source == .cpuFast {
            let receipt=source.beginResult(request) { outcome in
                self.equal(outcome,.cancelled,"R2.cancel.actual-native-terminal")
                self.cleanup(f,acquired:"cpuInfo",expected:["release:vm:20:4","release:host:7"],"LC.cancel.before-callback")
                terminal.signal();return false
            }
            if case .started(let handle)=receipt {
                let reached=entered.wait(timeout:.now()+2) == .success
                equal(reached,true,"R2.cancel.actual-body-entry")
                if reached {
                    handle.requestCancellation();resume.signal()
                    equal(terminal.wait(timeout:.now()+2),.success,"R2.cancel.terminal-after-native-cleanup")
                    cleanup(f,acquired:"cpuInfo",expected:["release:vm:20:4","release:host:7"],"R2.cancel.native-resources")
                } else { XCTFail("Not reached: R2.cancel.mid-body: inert native reader did not reach controlled primitive; start alone is not cancellation proof") }
            } else { XCTFail("R2.cancel valid source must start") }
        }
    }


    private func ordered(_ events: [String], _ first: String, _ second: String, _ id: String) {
        let inOrder = events.firstIndex(of:first).flatMap { a in events.firstIndex(of:second).map { a < $0 } } ?? false
        equal(inOrder,true,id)
    }

    func testGPUScopedOwnersSuccessSkipAndEarlyReturn() {
        for name in ["success","skip-then-success","missing-statistics","wrong-statistics","empty"] {
            let f=gpu(n(20));f.entries = name == "empty" ? [] : [11,12]
            if name == "skip-then-success" {
                f.properties=["12:PerformanceStatistics":.dictionary(["Device Utilization %":n(20)]),"12:model":.string("Fixture GPU"),"12:gpu-core-count":.number(8)]
            } else if name == "missing-statistics" { f.properties=[:] }
            else if name == "wrong-statistics" { f.properties=["11:PerformanceStatistics":.string("invalid"),"12:PerformanceStatistics":.number(1)] }
            let actual=read(f,.gpuFast,metrics:["gpu.usage"],detail:.gpu)
            let succeeds = name == "success" || name == "skip-then-success"
            equal(actual.outcome,succeeds ? gpuExpected(20,renderer:name == "success" ? 25:nil,tiler:name == "success" ? 30:nil,memory:name == "success" ? 0:nil) : .failed(.readFailed),"LC.gpu.\(name).outcome-control")
            entry(f,"iterator:IOAccelerator","LC.gpu.\(name)")
            var owners=["release:10"]
            if name != "empty" { owners += ["release:11"] }
            if name != "empty" && name != "success" { owners += ["release:12"] }
            if name == "success" { owners += Array(repeating:"release:1000011",count:3) }
            if name == "skip-then-success" { owners += Array(repeating:"release:1000012",count:3) }
            if name == "wrong-statistics" { owners += ["release:1000011","release:1000012"] }
            cleanup(f,acquired:"iterator:IOAccelerator",expected:owners,"LC.gpu.\(name).before-return")
            equal(f.events.filter{$0 == "ioNext"}.count,name == "success" ? 1 : (name == "skip-then-success" ? 2 : (name == "empty" ? 1:3)),"LC.gpu.\(name).traversal-control")
            f.reader.close()
            cleanup(f,acquired:"iterator:IOAccelerator",expected:owners,"LC.gpu.\(name).after-close-once")
        }
    }

    func testMachEarlyFailureAndRepeatedReadsReleaseBeforeClose() {
        for name in ["nil-info","copy-failed","copy-short"] {
            let f=Fixture(cpuOps)
            f.cpuInfoOK = name != "nil-info"; f.copyCPUOK = name != "copy-failed"
            if name == "copy-short" { f.cpuCells=[1] }
            equal(read(f,.cpuFast,metrics:["cpu.usage"]).outcome,.failed(.readFailed),"LC.cpu.\(name).outcome-control")
            entry(f,"cpuInfo","LC.cpu.\(name)")
            let owners = name == "nil-info" ? ["release:host:7"] : ["release:vm:20:4","release:host:7"]
            cleanup(f,acquired:"host",expected:owners,"LC.cpu.\(name).before-return")
            f.reader.close();cleanup(f,acquired:"host",expected:owners,"LC.cpu.\(name).once")
        }
        let noVM=Fixture(memOps);noVM.vmInfoOK=false
        equal(read(noVM,.memoryFast,detail:.memory).outcome,.failed(.readFailed),"LC.memory.nil-info.outcome-control")
        cleanup(noVM,acquired:"host",expected:["release:host:7"],"LC.memory.nil-info")
        let repeated=Fixture(cpuOps)
        var state=ModuleProposedState.unchanged
        for i in 1...2 {
            state=read(repeated,.cpuFast,metrics:["cpu.usage"],state:state,capture:Double(i)).proposedState
            cleanup(repeated,acquired:"cpuInfo",expected:Array(repeating:["release:vm:20:4","release:host:7"],count:i).flatMap{$0},"LC.cpu.repeat-\(i).before-next-read")
        }
        repeated.reader.close()
        cleanup(repeated,acquired:"cpuInfo",expected:["release:vm:20:4","release:host:7","release:vm:20:4","release:host:7"],"LC.cpu.repeat.close-no-retained-ephemerals")
    }

    func testIOPSItemFailureAndSCGlobalEarlyFailureCleanup() {
        let power=Fixture(["powerSnapshot","powerList","powerItem","powerDescription","release","powerAdapter","ioIterator","ioNext","ioProperty"]);power.powerItemOK=false
        equal(read(power,.batteryCharge,detail:.batteryCharge).outcome,expected(kind:.batteryCharge,detail:.batteryCharge(BatteryChargeDetail(presence:.unknown,chargePercent:nil,charging:nil)!)),"LC.iops.item-failure.outcome-control")
        cleanup(power,acquired:"powerSnapshot",expected:["release:30","release:32"],"LC.iops.item-failure")
        let ops:Set<String>=["interfaceList","interfaceRead","interfaceNext","freeInterfaces","numericAddress","scGlobal","scInterfaces","scInterface","release"]
        for name in ["success","bad-address-name","bad-global-name","bad-sc-bsd"] {
            let f=Fixture(ops);f.addresses=[.init(name:name == "bad-address-name" ? String(repeating:"x",count:257):"en0",family:UInt8(AF_INET),address:Data([1]))]
            f.global = .dictionary(["PrimaryInterface":.string(name == "bad-global-name" ? String(repeating:"x",count:257):"en0")])
            f.interfaces=[.init(bsdName:name == "bad-sc-bsd" ? String(repeating:"x",count:257):"en0",displayName:"Fixture")]
            let actual=read(f,.networkDetail,detail:.networkInterface)
            equal(actual.outcome,name == "success" ? expected(kind:.networkInterface,detail:.networkInterface(NetworkInterfaceDetail(bsdName:"en0",displayName:"Fixture",ipv4:"192.0.2.1")!)) : .failed(.readFailed),"LC.interface.\(name).outcome-control")
            var owners=["free:40"]
            if name != "bad-address-name" { owners += ["release:41"] }
            if name == "success" || name == "bad-sc-bsd" { owners += ["release:42"] }
            cleanup(f,acquired:"interfaceList",expected:owners,"LC.interface.\(name).before-return")
            f.reader.close();cleanup(f,acquired:"interfaceList",expected:owners,"LC.interface.\(name).once")
        }
    }

    func testHIDScopedNamesEventsCachedOwnerReloadAndCloseOrder() {
        let f=Fixture(sensorOps);f.hid=[1,2];f.names=[1:"PMU tdie0",2:String(repeating:"x",count:257)];f.temperatures=[1:42]
        f.hidServiceOwners=[52,53]
        for i in 1...2 {
            _ = read(f,.sensors,detail:.sensors)
            equal(f.events.filter{$0 == "event:1"}.count,i,"LC.hid.read-\(i).event-acquired-control")
            equal(f.events.filter{$0 == "release:1"}.count,0,"LC.hid.read-\(i).borrowed-service-not-released-control")
            for token in [1001,1002] { equal(f.events.filter{$0 == "release:\(token)"}.count,1,"LC.hid.read-\(i).name-\(token)-scoped") }
            equal(f.events.filter{$0 == "release:101"}.count,i,"LC.hid.read-\(i).event-scoped")
            equal(f.events.filter{$0 == "hidServices"}.count,1,"LC.hid.read-\(i).cached-array-control")
            equal(f.events.filter{$0 == "release:52"}.count,0,"LC.hid.read-\(i).borrowed-services-owner-retained-control")
            equal(f.events.filter{$0 == "release:60"}.count,1,"LC.smc.service-scoped")
        }
        f.reader.reloadSensors()
        equal(f.events.filter{$0 == "release:52"}.count,1,"LC.hid.reload.old-owner-before-return")
        equal(f.events.filter{$0 == "hidServices"}.count,2,"LC.hid.reload.new-array")
        equal(f.events.filter{$0 == "release:53"}.count,0,"LC.hid.reload.new-owner-retained-control")
        equal(f.events.filter{$0 == "release:1001"}.count,2,"LC.hid.reload.new-name-scoped")
        equal(f.events.filter{$0 == "release:1002"}.count,2,"LC.hid.reload.bad-new-name-scoped")
        f.reader.close();let afterClose=f.events;f.reader.close()
        equal(f.events,afterClose,"LC.hid.close.idempotent")
        for token in ["release:52","release:53","release:51","close:library:50","release:60","close:smc:61"] {
            equal(f.events.filter{$0 == token}.count,1,"LC.hid.close.\(token)-once")
        }
        ordered(f.events,"release:53","release:51","LC.hid.close.services-before-client")
        ordered(f.events,"release:51","close:library:50","LC.hid.close.client-before-library")
    }

    func testSensorInitializationFailuresAndHIDCapRelease() {
        for name in ["library-failure","client-failure","services-failure","count-cap","smc-open-failure","smc-service-failure"] {
            let f=Fixture(sensorOps);f.hidLibraryOK = name != "library-failure";f.hidClientOK = name != "client-failure"
            f.hidServicesOK = name != "services-failure";f.smcOpenOK = name != "smc-open-failure";f.smcServiceOK = name != "smc-service-failure"
            if name == "count-cap" { f.hid=Array(1...1025) }
            let actual=read(f,.sensors,detail:.sensors)
            let unavailable = name == "library-failure" || name == "client-failure"
            equal(actual.outcome,name == "count-cap" ? .failed(.oversized) : expected(kind:.sensors,detail:.sensors(SensorsDetail(hidCapability:unavailable ? .unavailable:.available,cpuMaximum:nil,cpuAverage:nil,ssd:nil,battery:nil,fans:[])!)),"LC.sensor.\(name).outcome-control")
            if name == "count-cap" {
                equal(f.events.filter{$0 == "release:52"}.count,1,"LC.sensor.count-cap.owner-before-failed-return")
                equal(f.events.filter{$0 == "hidItem"}.count,0,"LC.sensor.count-cap.no-item-control")
            }
            if name == "smc-open-failure" { equal(f.events.filter{$0 == "release:60"}.count,1,"LC.sensor.failed-open.service-before-return") }
            f.reader.close();let closed=f.events;f.reader.close();equal(f.events,closed,"LC.sensor.\(name).idempotent")
            var owners:[String]=[]
            if name != "library-failure" { owners += ["close:library:50"] }
            if name != "library-failure" && name != "client-failure" { owners += ["release:51"] }
            if !["library-failure","client-failure","services-failure"].contains(name) { owners += ["release:52"] }
            if name != "count-cap" && name != "smc-service-failure" { owners += ["release:60"] }
            if !["count-cap","smc-open-failure","smc-service-failure"].contains(name) { owners += ["close:smc:61"] }
            cleanup(f,acquired:"hidOpen",expected:owners,"LC.sensor.\(name).all-owners-once")
            if name != "library-failure" && name != "client-failure" { ordered(f.events,"release:51","close:library:50","LC.sensor.\(name).client-before-library") }
        }
    }

}


// Prospective force/reload retry contracts. Existing assertions above are unchanged.
extension ModuleNativeReaderTests {
    func testForceReloadRetriesFailedHIDLibraryOrClient() {
        for failure in ["library", "client"] {
            let f = Fixture(sensorOps)
            f.hidLibraryOK = failure != "library"
            f.hidClientOK = failure != "client"
            f.smcOpenOK = false
            f.hid = [1]; f.names = [1:"PMU tdie0"]; f.temperatures = [1:42]
            let missing = SensorsDetail(hidCapability:.unavailable,cpuMaximum:nil,cpuAverage:nil,ssd:nil,battery:nil,fans:[])!
            equal(read(f,.sensors,detail:.sensors).outcome,expected(kind:.sensors,detail:.sensors(missing)),"RETRY.hid.\(failure).initial-unavailable-control")
            f.hidLibraryOK = true; f.hidClientOK = true
            f.reader.reloadSensors()
            let recovered = SensorsDetail(hidCapability:.available,cpuMaximum:number(42),cpuAverage:number(42),ssd:nil,battery:nil,fans:[])!
            equal(read(f,.sensors,detail:.sensors).outcome,expected(kind:.sensors,detail:.sensors(recovered)),"RETRY.hid.\(failure).whole-recovered-after-force")
            equal(f.events.filter{$0 == "hidOpen"}.count,2,"RETRY.hid.\(failure).library-retry")
            equal(f.events.filter{$0 == "hidCreateClient"}.count,failure == "library" ? 1:2,"RETRY.hid.\(failure).client-retry")
            equal(f.events.filter{$0 == "event:1"}.count,1,"RETRY.hid.\(failure).actual-event-read")
            f.reader.close()
            equal(f.events.filter{$0 == "release:51"}.count,1,"RETRY.hid.\(failure).recovered-client-released")
            equal(f.events.filter{$0 == "release:52"}.count,1,"RETRY.hid.\(failure).recovered-array-released")
        }
    }
    func testForceReloadRetriesFailedSMCOpenWithoutReplacingHealthyHIDClient() {
        let f = Fixture(sensorOps); f.smcOpenOK = false
        let empty = SensorsDetail(hidCapability:.available,cpuMaximum:nil,cpuAverage:nil,ssd:nil,battery:nil,fans:[])!
        equal(read(f,.sensors,detail:.sensors).outcome,expected(kind:.sensors,detail:.sensors(empty)),"RETRY.smc.initial-no-fans-control")
        f.smcOpenOK = true
        f.smcReplies = smcNumber(1)+smcNumber(2000)+smcNumber(6000)
        f.reader.reloadSensors()
        let recovered = SensorsDetail(hidCapability:.available,cpuMaximum:nil,cpuAverage:nil,ssd:nil,battery:nil,
            fans:[FanRecord(rpm:number(2000)!,maximum:number(6000))!])!
        equal(read(f,.sensors,detail:.sensors).outcome,expected(kind:.sensors,detail:.sensors(recovered)),"RETRY.smc.whole-recovered-after-force")
        equal(f.events.filter{$0 == "smcOpen"}.count,2,"RETRY.smc.open-retried")
        equal(f.events.filter{$0 == "hidCreateClient"}.count,1,"RETRY.smc.healthy-hid-client-preserved-control")
        f.reader.close()
        equal(f.events.filter{$0 == "release:60"}.count,2,"RETRY.smc.both-service-owners-released")
        equal(f.events.filter{$0 == "close:smc:61"}.count,1,"RETRY.smc.recovered-connection-closed")
    }
}

// Product-r1 review regressions. Original test prefix is frozen byte for byte.
extension ModuleNativeReaderTests {
    func testReviewR1MixedRouteRecordsAndTypeSpecificBounds() {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x010200c0).bigEndian
        var header = ifa_msghdr()
        header.ifam_msglen = UInt16(MemoryLayout<ifa_msghdr>.size + MemoryLayout<sockaddr_in>.size)
        header.ifam_version = UInt8(RTM_VERSION); header.ifam_type = UInt8(RTM_NEWADDR)
        header.ifam_addrs = 1 << Int32(RTAX_IFA); header.ifam_index = 1
        let newAddress = bytes(header) + bytes(address)
        equal(newAddress.count < MemoryLayout<if_msghdr2>.size, true, "R1.routes.native-short-address-layout-control")
        let a = route(), b = route(index:2,name:"en1",rx:310,tx:440)
        let interfaces: [ModuleInterfaceCounters] = [.init(name:"en0",index:1,received:110,sent:240),.init(name:"en1",index:2,received:310,sent:440)]
        let base = ModuleProposedState.network(interfaces:[.init(name:"en0",index:1,received:100,sent:200),.init(name:"en1",index:2,received:300,sent:400)],capturedAt:1,totalIn:5,totalOut:7)
        let plain = a + b
        let before = newAddress + plain
        let between = (a + newAddress) + b
        let after = plain + newAddress
        let all = (newAddress + a) + (newAddress + b) + newAddress
        let dumps: [(String,Data)] = [("before",before),("between",between),("after",after),("all",all)]
        for (position,dump) in dumps {
            let f = Fixture(["sysctlSize","sysctlRead"]); f.route = dump
            let actual = read(f,.networkFast,metrics:["network.download-rate","network.upload-rate"],detail:.networkTraffic,state:base)
            equal(actual.outcome,traffic(20,80,25,87),"R1.routes.\(position).whole-outcome")
            equal(actual.proposedState,.network(interfaces:interfaces,capturedAt:2,totalIn:25,totalOut:87),"R1.routes.\(position).whole-proposal")
            entry(f,"size:route","R1.routes.\(position)")
        }
        func declared(_ data: Data, _ length: Int) -> Data {
            var copy = data; var value = UInt16(length)
            withUnsafeBytes(of:&value) { copy.replaceSubrange(0..<2,with:$0) }; return copy
        }
        let shortAddress = declared(Data(newAddress.prefix(MemoryLayout<ifa_msghdr>.size-1)),MemoryLayout<ifa_msghdr>.size-1)
        let shortInterface = declared(Data(a.prefix(MemoryLayout<if_msghdr2>.size-1)),MemoryLayout<if_msghdr2>.size-1)
        let malformed: [(String,Data)] = [
            ("truncated-common",Data(newAddress.prefix(3))),
            ("undersized-common",declared(newAddress,3)),
            ("truncated-record",declared(newAddress,newAddress.count+1)),
            ("truncated-address-header",shortAddress),
            ("truncated-interface-header",shortInterface)]
        for (name,bad) in malformed {
            let f = Fixture(["sysctlSize","sysctlRead"]); f.route = a+bad
            let actual = read(f,.networkFast,metrics:["network.download-rate","network.upload-rate"],detail:.networkTraffic,state:base)
            equal(actual.outcome,.failed(.readFailed),"R1.routes.\(name).whole-rejection-control")
            equal(actual.proposedState,.unchanged,"R1.routes.\(name).no-proposal-control")
            entry(f,"size:route","R1.routes.\(name)")
        }
    }

    func testReviewR1SourceSetWorkerTeardownWiringControl() {
        // The real source set retains real inert native readers through work and terminal.
        // No native read is invoked, and close has no acquired handles to release.
        let lock = NSLock(), caller = DispatchQueue(label:"BatteryBar.test.review-r1-caller")
        let callerKey = DispatchSpecificKey<Bool>(); caller.setSpecific(key:callerKey,value:true)
        let entered = DispatchSemaphore(value:0), releaseBody = DispatchSemaphore(value:0)
        let terminalEntered = DispatchSemaphore(value:0), releaseTerminal = DispatchSemaphore(value:0)
        let teardownDone = DispatchSemaphore(value:0)
        var events: [String] = [], teardowns: [SourceID] = [], workerOnly: [Bool] = []
        func event(_ value:String) { lock.lock(); events.append(value); lock.unlock() }
        let familyKeys: [SourceID] = [.cpuFast,.gpuFast,.memoryFast,.diskFast,.networkFast,.sensors,.batteryCharge]
        let fixtures = familyKeys.map { _ in Fixture([]) }
        weak var readerWitness: ModuleNativeReaders?
        func startAndDropExternalOwners() {
            let readers = Dictionary(uniqueKeysWithValues:zip(familyKeys,fixtures).map { ($0.0,ModuleNativeReaders(operations:$0.1.operations())) })
            readerWitness = readers[.cpuFast]
            let set = ModuleSourceSet(clock:{2},wallClock:{self.wall},acquire:{ [readers] _,_,_,_,_ in
                event("body"); entered.signal(); _ = releaseBody.wait(timeout:.now()+3)
                withExtendedLifetime(readers) { event("cleanup") }
                return .init(outcome:.failed(.readFailed))
            },onWorkerTeardown:{ [readers] source in
                readers[source]!.close()
                lock.lock(); teardowns.append(source)
                workerOnly.append(!Thread.isMainThread && DispatchQueue.getSpecific(key:callerKey) == nil)
                events.append("teardown:"+source.rawValue); lock.unlock(); teardownDone.signal()
            })
            let request = RichAcquisitionRequest(source:.cpuFast,acquisitionID:77,generation:0,metrics:[],details:[.cpu])!
            let receipt = set.sources.first{$0.source == .cpuFast}!.beginResult(request) { outcome in
                self.equal(outcome,.failed(.readFailed),"R1.wiring.terminal-whole-outcome-control")
                event("terminal"); terminalEntered.signal(); _ = releaseTerminal.wait(timeout:.now()+3)
                event("terminal-return"); return false
            }
            if case .started = receipt { } else { XCTFail("synthetic worker must start") }
            equal(entered.wait(timeout:.now()+2) == .success,true,"R1.wiring.body-held-control")
        }
        defer { releaseBody.signal(); releaseTerminal.signal() }
        caller.sync { startAndDropExternalOwners() }
        lock.lock(); let duringBody = events; lock.unlock()
        equal(duringBody.filter{$0 == "teardown:cpu.fast"}.count,0,"R1.wiring.no-active-family-teardown-during-body")
        equal(readerWitness != nil,true,"R1.wiring.reader-retained-through-body")
        releaseBody.signal()
        equal(terminalEntered.wait(timeout:.now()+2) == .success,true,"R1.wiring.terminal-held-control")
        lock.lock(); let duringTerminal = teardowns; lock.unlock()
        equal(duringTerminal.contains(.cpuFast),false,"R1.wiring.no-active-family-teardown-during-terminal")
        equal(readerWitness != nil,true,"R1.wiring.reader-retained-through-terminal")
        releaseTerminal.signal()
        for index in 0..<familyKeys.count {
            equal(teardownDone.wait(timeout:.now()+2) == .success,true,"R1.wiring.teardown-completes.\(index)")
        }
        lock.lock(); let finalEvents = events, finalTeardowns = teardowns, finalWorkers = workerOnly; lock.unlock()
        equal(finalTeardowns.sorted{$0.rawValue < $1.rawValue},familyKeys.sorted{$0.rawValue < $1.rawValue},"R1.wiring.once-per-physical-family")
        equal(finalWorkers,Array(repeating:true,count:familyKeys.count),"R1.wiring.worker-not-caller-or-main")
        equal(finalEvents.filter{!$0.hasPrefix("teardown:")},["body","cleanup","terminal","terminal-return"],"R1.wiring.whole-body-cleanup-terminal-sequence")
        XCTAssertLessThan(finalEvents.firstIndex(of:"terminal-return") ?? Int.max,finalEvents.firstIndex(of:"teardown:"+SourceID.cpuFast.rawValue) ?? Int.min)
        for (index,fixture) in fixtures.enumerated() { equal(fixture.events,[],"R1.wiring.no-native-operations.\(index)") }
    }
}

// MARK: - US3 battery data: power source, macOS estimate, charger and live power

extension ModuleNativeReaderTests {
    private var chargeOps: Set<String> { ["powerSnapshot", "powerList", "powerItem", "powerDescription", "release", "powerAdapter", "ioIterator", "ioNext", "ioProperty"] }
    private func battery(_ keys: [String: NativeValue], voltage: Int64? = 12_000, amperage: Int64? = nil,
                         adapter: NativeValue? = nil) -> Fixture {
        let f = Fixture(chargeOps)
        var description: [String: NativeValue] = ["Type": .string("InternalBattery"), "Current Capacity": .number(80), "Max Capacity": .number(100)]
        for (key, value) in keys { description[key] = value }
        f.power = .dictionary(description)
        f.properties["11:Voltage"] = voltage.map { .number(NSNumber(value: $0)) }
        f.properties["11:Amperage"] = amperage.map { .number(NSNumber(value: $0)) }
        f.adapter = adapter
        return f
    }
    private func chargeDetail(_ f: Fixture) -> BatteryChargeDetail? {
        guard case .result(let result) = read(f, .batteryCharge, metrics: ["battery.charge"], detail: .batteryCharge).outcome,
              case .available(.batteryCharge(let detail))? = result.details.first?.state else { return nil }
        return detail
    }
    private func estimate(_ direction: BatteryTimeEstimate.Direction, _ minutes: UInt32?) -> BatteryTimeEstimate? {
        BatteryTimeEstimate(direction: direction, minutes: minutes)
    }

    func testChargeReadsPowerSourceEstimateChargerAndLivePower() {
        let onBattery = battery(["Power Source State": .string("Battery Power"), "Is Charging": .number(NSNumber(value: false)),
                                 "Time to Empty": .number(185)], amperage: -1_500)
        let draining = chargeDetail(onBattery)
        XCTAssertEqual(draining?.powerSource, .battery)
        XCTAssertEqual(draining?.timeRemaining, estimate(.untilEmpty, 185), "macOS time to empty")
        XCTAssertEqual(draining?.livePowerWatts?.value, -18, "12 V × −1.5 A flows out of the battery")
        XCTAssertNil(draining?.adapterWatts)
        XCTAssertFalse(onBattery.events.contains("powerAdapter"), "No charger is asked for on battery power")
        equal(onBattery.events.filter { $0.hasPrefix("release:") }.sorted(),
              ["release:10", "release:11", "release:1000011", "release:1000011", "release:30", "release:32"].sorted(), "BAT.cleanup")
        // The B9 dictionaries' releases are counted in testChargeReadsCapacitiesPowerUseAndChargerDetailInOneWalk.

        let charging = chargeDetail(battery(["Power Source State": .string("AC Power"), "Is Charging": .number(NSNumber(value: true)),
                                             "Time to Full Charge": .number(45), "Time to Empty": .number(0)],
                                            voltage: 12_500, amperage: 2_000, adapter: .dictionary(["Watts": .number(96)])))
        XCTAssertEqual(charging?.powerSource, .adapter)
        XCTAssertEqual(charging?.timeRemaining, estimate(.untilFull, 45), "macOS time to full while charging")
        XCTAssertEqual(charging?.adapterWatts, 96, "The charger's rated power")
        XCTAssertEqual(charging?.livePowerWatts?.value, 25, "Measured power into the battery, separate from the rating")

        let full = chargeDetail(battery(["Power Source State": .string("AC Power"), "Is Charging": .number(NSNumber(value: false)),
                                         "Time to Full Charge": .number(0)], amperage: 0, adapter: .dictionary(["Watts": .number(140)])))
        XCTAssertNil(full?.timeRemaining, "Plugged in and not charging has no estimate")
        XCTAssertEqual(full?.livePowerWatts?.value, 0)
        XCTAssertEqual(full?.adapterWatts, 140)
    }

    func testChargeShowsCalculatingAndNeverGuessesMissingOrInvalidValues() {
        let calculatingEmpty = chargeDetail(battery(["Power Source State": .string("Battery Power"), "Time to Empty": .number(-1)]))
        XCTAssertEqual(calculatingEmpty?.timeRemaining, estimate(.untilEmpty, nil), "macOS is still calculating")
        let calculatingFull = chargeDetail(battery(["Power Source State": .string("AC Power"), "Is Charging": .number(NSNumber(value: true)),
                                                    "Time to Full Charge": .number(-1)]))
        XCTAssertEqual(calculatingFull?.timeRemaining, estimate(.untilFull, nil))

        let bare = battery([:], voltage: nil); bare.entries = []
        let missing = chargeDetail(bare)
        XCTAssertNotNil(missing, "Charge still reads without the new fields")
        XCTAssertNil(missing?.powerSource); XCTAssertNil(missing?.timeRemaining)
        XCTAssertNil(missing?.adapterWatts); XCTAssertNil(missing?.livePowerWatts)

        let invalid: [(String, Fixture)] = [
            ("zero-watt charger", battery(["Power Source State": .string("AC Power")], amperage: 0, adapter: .dictionary(["Watts": .number(0)]))),
            ("huge charger", battery(["Power Source State": .string("AC Power")], amperage: 0, adapter: .dictionary(["Watts": .number(5_000)]))),
            ("text watts", battery(["Power Source State": .string("AC Power")], amperage: 0, adapter: .dictionary(["Watts": .string("96")])))]
        for (name, f) in invalid {
            let detail = chargeDetail(f)
            XCTAssertEqual(detail?.chargePercent?.value, 80, "\(name) drops only the charger, never the reading")
            XCTAssertNil(detail?.adapterWatts, name)
        }
        let surge = chargeDetail(battery([:], amperage: 1_000_000))
        XCTAssertEqual(surge?.chargePercent?.value, 80)
        XCTAssertNil(surge?.livePowerWatts, "12 kW is not a real reading")
        XCTAssertNil(chargeDetail(battery(["Power Source State": .string("Battery Power"), "Time to Empty": .number(100_000)]))?.timeRemaining,
                     "An unbelievable estimate is dropped")
        let unknownSource = chargeDetail(battery(["Power Source State": .string("UPS Power"), "Time to Empty": .number(30)]))
        XCTAssertNil(unknownSource?.powerSource); XCTAssertNil(unknownSource?.timeRemaining, "No estimate without a known power source")
    }

    func testNoBatteryAsksForNoBatteryOnlyReadings() {
        let f = Fixture(chargeOps); f.powerSources = []
        let detail = chargeDetail(f)
        XCTAssertEqual(detail?.presence, .absent)
        XCTAssertNil(detail?.timeRemaining); XCTAssertNil(detail?.livePowerWatts)
        XCTAssertFalse(f.events.contains { $0.hasPrefix("iterator:") }, "No smart-battery lookup without a battery")
    }

    /// The averaged Amperage lags several seconds behind a plug/unplug; the instant one does not.
    func testLivePowerUsesTheInstantCurrentAndFallsBackToTheAverage() {
        let unplugged = battery(["Power Source State": .string("AC Power")], amperage: -450)
        unplugged.properties["11:InstantAmperage"] = .number(NSNumber(value: 0))
        XCTAssertEqual(chargeDetail(unplugged)?.livePowerWatts?.value, 0, "Just plugged in: the instant current is already 0")
        let averageOnly = battery([:], amperage: -1_500)
        XCTAssertEqual(chargeDetail(averageOnly)?.livePowerWatts?.value, -18, "Without an instant value the average is used")
    }

    /// macOS can list an internal battery that is not physically there ("Is Present" false).
    func testListedButNotPresentBatteryCountsAsNoBattery() {
        let f = battery(["Is Present": .number(NSNumber(value: false)), "Power Source State": .string("AC Power"),
                         "Time to Full Charge": .number(30)], amperage: 1_000, adapter: .dictionary(["Watts": .number(60)]))
        let candidate = read(f, .batteryCharge, metrics: ["battery.charge"], detail: .batteryCharge)
        guard case .result(let result) = candidate.outcome,
              case .available(.batteryCharge(let detail))? = result.details.first?.state else { return XCTFail("No battery detail") }
        XCTAssertEqual(detail.presence, .absent)
        XCTAssertNil(detail.chargePercent); XCTAssertNil(detail.timeRemaining); XCTAssertNil(detail.livePowerWatts)
        XCTAssertFalse(f.events.contains { $0.hasPrefix("iterator:") }, "No smart-battery lookup")
        XCTAssertFalse(f.events.contains("powerAdapter"))
        guard case .battery(let absentCount) = candidate.proposedState else { return XCTFail("No absence state") }
        XCTAssertEqual(absentCount, 1, "The absence counter advances, so the health report can stop")

        let present = chargeDetail(battery(["Is Present": .number(NSNumber(value: true))]))
        XCTAssertEqual(present?.presence, .present, "A battery marked present still reads")
    }

    // MARK: B9 step 3: capacities, the Mac's power use, voltage, current and the charger's volts and amps

    private func detailedBattery(onCharger: Bool) -> Fixture {
        let f = battery(["Power Source State": .string(onCharger ? "AC Power" : "Battery Power"), "Is Charging": .number(NSNumber(value: onCharger))],
                        voltage: 12_650, amperage: -900,
                        adapter: .dictionary(["Watts": .number(60), "AdapterVoltage": .number(20_000), "Current": .number(3_000)]))
        f.properties["11:InstantAmperage"] = .number(NSNumber(value: onCharger ? 1_480 : -1_200))
        f.properties["11:BatteryData"] = .dictionary(["FullChargeCapacity": .number(5_000), "RemainingCapacity": .number(3_600),
                                                      "NominalChargeCapacity": .number(5_400), "DesignCapacity": .number(5_200)])
        f.properties["11:PowerTelemetryData"] = .dictionary(["SystemPowerIn": .number(24_500)])
        return f
    }
    private func healthDetail(_ f: Fixture) -> BatteryHealthDetail? {
        guard case .result(let result) = read(f, .batteryHealth, metrics: ["battery.health", "battery.cycles"], detail: .batteryHealth).outcome,
              case .available(.batteryHealth(let detail))? = result.details.first?.state else { return nil }
        return detail
    }

    func testChargeReadsCapacitiesPowerUseAndChargerDetailInOneWalk() {
        let f = detailedBattery(onCharger: true)
        let detail = chargeDetail(f)
        XCTAssertEqual(detail?.remainingCapacityMilliampHours, 3_600)
        XCTAssertEqual(detail?.fullChargeCapacityMilliampHours, 5_000)
        XCTAssertEqual(detail?.systemPowerMilliwatts, 24_500)
        XCTAssertEqual(detail?.voltageMillivolts, 12_650)
        XCTAssertEqual(detail?.currentMilliamps, 1_480, "The instant current, into the battery")
        XCTAssertEqual(detail?.adapterWatts, 60)
        XCTAssertEqual(detail?.adapterVoltageMillivolts, 20_000)
        XCTAssertEqual(detail?.adapterCurrentMilliamps, 3_000)
        // T009: one smart-battery walk; every property it reads is released on the same path.
        XCTAssertEqual(f.events.filter { $0 == "iterator:AppleSmartBattery" }.count, 1, "One registry walk for every value")
        equal(f.events.filter { $0.hasPrefix("release:") }.sorted(),
              (["release:10", "release:11", "release:30", "release:32"] + Array(repeating: "release:1000011", count: 4)).sorted(),
              "B9.charge.cleanup: Voltage, InstantAmperage, BatteryData and PowerTelemetryData")
    }

    func testOnBatteryTheChargerIsNeverAskedAndItsVoltsAndAmpsStayEmpty() {
        let f = detailedBattery(onCharger: false)
        let detail = chargeDetail(f)
        XCTAssertFalse(f.events.contains("powerAdapter"), "No charger is asked for on battery power")
        XCTAssertNil(detail?.adapterWatts); XCTAssertNil(detail?.adapterVoltageMillivolts); XCTAssertNil(detail?.adapterCurrentMilliamps)
        XCTAssertEqual(detail?.currentMilliamps, -1_200, "Out of the battery")
        XCTAssertEqual(detail?.remainingCapacityMilliampHours, 3_600)
        XCTAssertEqual(detail?.systemPowerMilliwatts, 24_500, "Read on battery too; the page decides what it shows (R8)")
    }

    func testChargeWithoutTheNewDictionariesStillReads() {
        let detail = chargeDetail(battery(["Power Source State": .string("AC Power")], amperage: -450, adapter: .dictionary(["Watts": .number(96)])))
        XCTAssertEqual(detail?.chargePercent?.value, 80)
        XCTAssertEqual(detail?.adapterWatts, 96)
        XCTAssertEqual(detail?.voltageMillivolts, 12_000)
        XCTAssertEqual(detail?.currentMilliamps, -450, "The averaged current when there is no instant one")
        XCTAssertNil(detail?.remainingCapacityMilliampHours); XCTAssertNil(detail?.fullChargeCapacityMilliampHours)
        XCTAssertNil(detail?.systemPowerMilliwatts)
        XCTAssertNil(detail?.adapterVoltageMillivolts); XCTAssertNil(detail?.adapterCurrentMilliamps)
    }

    func testOutOfRangeDetailIsDroppedAndTheReadingKept() {
        let f = detailedBattery(onCharger: true)
        f.properties["11:BatteryData"] = .dictionary(["FullChargeCapacity": .number(0), "RemainingCapacity": .number(3_600)])
        f.properties["11:PowerTelemetryData"] = .dictionary(["SystemPowerIn": .string("24500")])
        f.properties["11:Voltage"] = .number(NSNumber(value: 0))
        f.properties["11:InstantAmperage"] = .number(NSNumber(value: 200_000))
        f.adapter = .dictionary(["Watts": .number(60), "AdapterVoltage": .number(0), "Current": .number(100_001)])
        let detail = chargeDetail(f)
        XCTAssertEqual(detail?.chargePercent?.value, 80, "Bad detail never drops the reading")
        XCTAssertEqual(detail?.adapterWatts, 60)
        XCTAssertEqual(detail?.remainingCapacityMilliampHours, 3_600, "A good value beside a bad one is kept")
        XCTAssertNil(detail?.fullChargeCapacityMilliampHours, "0 mAh is not a full charge")
        XCTAssertNil(detail?.systemPowerMilliwatts, "Text is not a number")
        XCTAssertNil(detail?.voltageMillivolts, "0 mV is not a voltage")
        XCTAssertNil(detail?.currentMilliamps, "200 A is not a real current")
        XCTAssertNil(detail?.adapterVoltageMillivolts); XCTAssertNil(detail?.adapterCurrentMilliamps)
    }

    func testHealthNamesWhereTheCapacityFigureCameFromAndReadsTheDesignCapacity() {
        func fixture(profilerFigure: Bool, capacities: Bool) -> Fixture {
            let f = healthFallbackFixture()
            f.properties["11:NominalChargeCapacity"] = nil; f.properties["11:DesignCapacity"] = nil
            if capacities { f.properties["11:BatteryData"] = .dictionary(["NominalChargeCapacity": .number(5_000), "DesignCapacity": .number(5_200)]) }
            f.shellData = profilerFigure ? Data("{\"SPPowerDataType\":[{\"_name\":\"spbattery_information\",\"sppower_battery_health_info\":{\"sppower_battery_cycle_count\":42,\"sppower_battery_health\":\"Good\",\"sppower_battery_health_maximum_capacity\":\"98%\"}}]}".utf8) : nil
            return f
        }
        let appleFixture = fixture(profilerFigure: true, capacities: true)
        let apple = healthDetail(appleFixture)
        XCTAssertEqual(apple?.rawMaximumCapacity, "98%")
        XCTAssertEqual(apple?.capacitySource, .macOS)
        XCTAssertEqual(apple?.designCapacityMilliampHours, 5_200, "Read even when macOS gives the figure")
        XCTAssertEqual(appleFixture.events.filter { $0 == "iterator:AppleSmartBattery" }.count, 1, "One registry walk")

        let estimateFixture = fixture(profilerFigure: false, capacities: true)
        let estimate = healthDetail(estimateFixture)
        XCTAssertEqual(estimate?.rawMaximumCapacity, "96.15%")
        XCTAssertEqual(estimate?.capacitySource, .estimate)
        XCTAssertEqual(estimate?.designCapacityMilliampHours, 5_200)
        XCTAssertEqual(estimateFixture.events.filter { $0 == "iterator:AppleSmartBattery" }.count, 1, "The estimate and the design capacity share one walk")

        let neither = healthDetail(fixture(profilerFigure: false, capacities: false))
        XCTAssertNotNil(neither, "No figure is still a health reading")
        XCTAssertNil(neither?.rawMaximumCapacity); XCTAssertNil(neither?.capacitySource); XCTAssertNil(neither?.designCapacityMilliampHours)

        // An oversized power list fails the walk: with macOS's figure only the design capacity is lost; without one the reading fails as before.
        let oversized = fixture(profilerFigure: true, capacities: true); oversized.powerSources = Array(1...1025)
        let kept = healthDetail(oversized)
        XCTAssertEqual(kept?.capacitySource, .macOS)
        XCTAssertEqual(kept?.rawMaximumCapacity, "98%")
        XCTAssertNil(kept?.designCapacityMilliampHours)
        let failing = fixture(profilerFigure: false, capacities: true); failing.powerSources = Array(1...1025)
        equal(read(failing, .batteryHealth, metrics: ["battery.health", "battery.cycles"], detail: .batteryHealth).outcome, .failed(.oversized),
              "B9.health.oversized-without-figure")
    }
}

// MARK: - 1.2 network popover (Issue #359): the router address for "Latency to router"

extension ModuleNativeReaderTests {
    /// The default gateway sits beside PrimaryInterface in State:/Network/Global/IPv4; synthetic values only.
    private func routerRead(_ global: [String: NativeValue]) -> SourceOutcome {
        let f = Fixture(["interfaceList","interfaceRead","interfaceNext","freeInterfaces","numericAddress","scGlobal","scInterfaces","scInterface","release"])
        f.addresses = [.init(name:"en0",family:UInt8(AF_INET),address:Data([1]))]
        f.global = .dictionary(global)
        f.interfaces = [.init(bsdName:"en0",displayName:"Fixture")]
        return read(f,.networkDetail,detail:.networkInterface).outcome
    }
    private func interface(router: String?) -> SourceOutcome {
        expected(kind:.networkInterface,detail:.networkInterface(NetworkInterfaceDetail(bsdName:"en0",displayName:"Fixture",ipv4:"192.0.2.1",router:router)!))
    }

    func testTheInterfaceReadCarriesTheRouterAddress() {
        equal(routerRead(["PrimaryInterface":.string("en0"),"Router":.string("192.0.2.254")]),interface(router:"192.0.2.254"),"NET.router.present")
        equal(routerRead(["PrimaryInterface":.string("en0")]),interface(router:nil),"NET.router.absent")
        equal(routerRead(["PrimaryInterface":.string("en0"),"Router":.number(NSNumber(value:7))]),interface(router:nil),
              "NET.router.not-a-string: no router, the rest of the read is kept")
        equal(routerRead(["PrimaryInterface":.string("en0"),"Router":.string(String(repeating:"x",count:257))]),interface(router:nil),
              "NET.router.oversized: no router, the rest of the read is kept")
    }

    /// Issue #439: the connection kind comes from SCNetworkInterfaceGetInterfaceType of the primary interface.
    func testTheInterfaceReadCarriesTheConnectionKind() {
        func kindRead(_ type: String?, bsd: String = "en0") -> SourceOutcome {
            let f = Fixture(["interfaceList","interfaceRead","interfaceNext","freeInterfaces","numericAddress","scGlobal","scInterfaces","scInterface","release"])
            f.addresses = [.init(name:"en0",family:UInt8(AF_INET),address:Data([1]))]
            f.global = .dictionary(["PrimaryInterface":.string("en0")])
            f.interfaces = [.init(bsdName:bsd,displayName:"Fixture",interfaceType:type)]
            return read(f,.networkDetail,detail:.networkInterface).outcome
        }
        func expect(_ kind: NetworkConnectionKind?, display: String? = "Fixture") -> SourceOutcome {
            expected(kind:.networkInterface,detail:.networkInterface(NetworkInterfaceDetail(bsdName:"en0",displayName:display,ipv4:"192.0.2.1",kind:kind)!))
        }
        equal(kindRead("IEEE80211"),expect(.wifi),"NET.kind.wifi")
        equal(kindRead("Ethernet"),expect(.ethernet),"NET.kind.ethernet")
        equal(kindRead("Bridge"),expect(.other),"NET.kind.other")
        equal(kindRead(nil),expect(nil),"NET.kind.no-type: unknown")
        equal(kindRead("IEEE80211",bsd:"en1"),expect(nil,display:nil),"NET.kind.no-matching-interface: unknown")
    }
}

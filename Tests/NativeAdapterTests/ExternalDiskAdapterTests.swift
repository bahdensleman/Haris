import XCTest
import BatteryBarCore
import DiskArbitration
@testable import BatteryBarPlatform

final class ExternalDiskAdapterTests: XCTestCase {
    func testUnixBusyAndDiskArbitrationBusyHaveSameSanitizedReason() {
        for code in [DAReturn(truncatingIfNeeded:0xc010),DAReturn(kDAReturnBusy)] {
            let refusal=ExternalDiskRefusal(status:code,message:"/Volumes/sample")
            XCTAssertEqual(refusal.message,"In use by an app.");XCTAssertTrue(refusal.mayBeUnmounted)
        }
        XCTAssertEqual(ExternalDiskRefusal.changed.message,"The disk changed; try again.")
        XCTAssertFalse(ExternalDiskRefusal.changed.mayBeUnmounted);XCTAssertFalse(ExternalDiskRefusal.speedTest.mayBeUnmounted)
    }

    func testLateValidationKeepsRequestRelativeWaitingState() throws {
        var now=0.0, snapshot:((ExternalDiskSnapshot)->Void)?, unmounted:((Bool)->Void)?
        let disk=Fixture.make("disk9",9)
        let owner=ExternalDiskAdapter(operations:.init(snapshot:{snapshot=$0},unmount:{_,done in unmounted=done},eject:{_,_ in},clock:{now}))
        XCTAssertTrue(owner.start(try XCTUnwrap(ExternalDiskSnapshot(disks:[disk]).confirmation())))
        now=31;owner.updateWatchdog();snapshot?(.init(disks:[disk]));XCTAssertEqual(owner.statuses[disk.id],.awaitingSystem)
        unmounted?(true);XCTAssertEqual(owner.statuses[disk.id],.awaitingSystem)
    }

    func testRefusalReasonIsSanitizedAndReachesPresentation() throws {
        let disk = Fixture.make("disk9",9)
        let reason = ExternalDiskRefusal(status: Int32(kDAReturnBusy), message: "/Volumes/sample/private")
        let adapter = ExternalDiskAdapter(operations: .init(snapshot: { $0(.init(disks:[disk])) }, unmount: { _,done in done(false) }, eject: { _,_ in XCTFail("Refused") }, clock: { 0 }, refusalReason: { reason }))
        _ = adapter.start(try XCTUnwrap(ExternalDiskSnapshot(disks:[disk]).confirmation()))
        XCTAssertEqual(adapter.reasons[disk.id], "In use by an app.")
        XCTAssertFalse(adapter.reasons[disk.id]?.contains("/") ?? true)
    }

    func testWatchdogStartsBeforeAsynchronousValidation() throws {
        var now = 10.0
        let disk = Fixture.make("disk9", 9)
        let adapter = ExternalDiskAdapter(operations: .init(snapshot: { _ in }, unmount: { _,_ in XCTFail("Not validated") }, eject: { _,_ in XCTFail("Not validated") }, clock: { now }))
        XCTAssertTrue(adapter.start(try XCTUnwrap(ExternalDiskSnapshot(disks: [disk]).confirmation())))
        now = 39; adapter.updateWatchdog(); XCTAssertEqual(adapter.statuses[disk.id], .validating)
        now = 40; adapter.updateWatchdog(); XCTAssertEqual(adapter.statuses[disk.id], .awaitingSystem)
        XCTAssertTrue(adapter.isBusy)
    }

    final class Fixture {
        var now: TimeInterval = 0
        var disks = [make("disk9", 9), make("disk10", 10)]
        var events: [String] = []
        var unmountCallbacks: [(Bool) -> Void] = []
        var ejectCallbacks: [(Bool) -> Void] = []
        lazy var adapter = ExternalDiskAdapter(operations: .init(snapshot: { [unowned self] done in done(.init(disks: disks)) },
            unmount: { [unowned self] disk, done in events.append("unmount:"+disk.id); unmountCallbacks.append(done) },
            eject: { [unowned self] disk, done in events.append("eject:"+disk.id); ejectCallbacks.append(done) }, clock: { [unowned self] in now }))
        static func make(_ id: String, _ identity: UInt64) -> ExternalDisk {
            .init(id: id, identity: identity, name: "Fixture", volumes: [.init(id: id+"s1", name: "Data")],
                  external: true, physical: true, ejectable: true, containsStartup: false, volumesComplete: true)
        }
        func plan(_ all: Bool = false) throws -> ExternalDiskConfirmation { try XCTUnwrap(ExternalDiskSnapshot(disks: disks).confirmation(for: all ? nil : ["disk9"])) }
    }
    func testUnmountIsNotEjectSuccessAndCallbacksRunSerially() throws {
        let f = Fixture(); XCTAssertTrue(f.adapter.start(try f.plan(true)))
        XCTAssertEqual(f.events, ["unmount:disk9"]); XCTAssertTrue(f.adapter.isBusy)
        guard let unmount = f.unmountCallbacks.first else { return XCTFail("No unmount callback") }
        unmount(true); XCTAssertEqual(f.adapter.statuses["disk9"], .ejecting)
        XCTAssertEqual(f.events, ["unmount:disk9", "eject:disk9"])
        f.ejectCallbacks[0](true)
        XCTAssertEqual(f.adapter.statuses["disk9"], .ejected)
        XCTAssertEqual(f.events.last, "unmount:disk10")
        f.unmountCallbacks[1](false)
        XCTAssertEqual(f.adapter.statuses["disk10"], .failed); XCTAssertFalse(f.adapter.isBusy)
    }
    func testWatchdogRetainsOwnershipAndStopOnlySkipsUnsubmittedTargets() throws {
        let f = Fixture(); let plan = try f.plan(true); XCTAssertTrue(f.adapter.start(plan))
        f.now = 31; f.adapter.updateWatchdog()
        XCTAssertEqual(f.adapter.statuses["disk9"], .awaitingSystem)
        XCTAssertFalse(f.adapter.start(plan)); f.adapter.stopRemaining(); XCTAssertTrue(f.adapter.isBusy)
        guard let unmount = f.unmountCallbacks.first else { return XCTFail("No unmount callback") }
        unmount(true); f.ejectCallbacks[0](false)
        XCTAssertEqual(f.adapter.statuses["disk9"], .failed)
        XCTAssertEqual(f.adapter.statuses["disk10"], .skipped); XCTAssertFalse(f.adapter.isBusy)
        XCTAssertEqual(f.events, ["unmount:disk9", "eject:disk9"])
    }
    func testChangedIdentityOrVolumeSetMakesNoNativeCall() throws {
        for changeIdentity in [true, false] {
            let f = Fixture(); let plan = try f.plan()
            f.disks[0] = .init(id: "disk9", identity: changeIdentity ? 99 : 9, name: "Fixture",
                              volumes: [.init(id: "disk9s1", name: changeIdentity ? "Data" : "Changed")],
                              external: true, physical: true, ejectable: true, containsStartup: false, volumesComplete: true)
            XCTAssertTrue(f.adapter.start(plan)); XCTAssertTrue(f.events.isEmpty)
            XCTAssertEqual(f.adapter.statuses["disk9"], .changed); XCTAssertFalse(f.adapter.isBusy)
        }
    }
    func testDuplicateAndLateCallbacksCannotCompleteNewRun() throws {
        let f = Fixture(); XCTAssertTrue(f.adapter.start(try f.plan()))
        guard let oldUnmount = f.unmountCallbacks.first else { return XCTFail("No unmount callback") }
        oldUnmount(true); oldUnmount(true); XCTAssertEqual(f.ejectCallbacks.count, 1)
        let oldEject = f.ejectCallbacks[0]; oldEject(true)
        XCTAssertTrue(f.adapter.start(try f.plan())); oldEject(true); oldUnmount(true)
        XCTAssertTrue(f.adapter.isBusy); XCTAssertEqual(f.adapter.statuses["disk9"], .unmounting)
        XCTAssertEqual(f.events.filter { $0 == "eject:disk9" }.count, 1)
    }
    func testFailureToUnmountNeverSubmitsEject() throws {
        let f = Fixture(); XCTAssertTrue(f.adapter.start(try f.plan()))
        guard let callback = f.unmountCallbacks.first else { return XCTFail("No unmount callback") }
        callback(false); XCTAssertTrue(f.ejectCallbacks.isEmpty); XCTAssertFalse(f.adapter.isBusy)
        XCTAssertEqual(f.adapter.statuses["disk9"], .failed)
    }
}

final class ExternalDiskDiscoveryTests: XCTestCase {
    func testImageBackedDiskIsExplicitlyExcluded() {
        for evidence: [String:Any] in [["BusProtocol":"Disk Image"], ["VirtualOrPhysical":"Virtual"]] {
            var information = info
            information["disk9"]?.merge(evidence) { _,new in new }
            XCTAssertFalse(parse(information: information).disks.contains { $0.id == "disk9" })
        }
    }

    func testCommonMountedExternalFormatsAreEligible() {
        for format in ["Windows_NTFS", "Apple_HFS", "Apple_HFSX", "Apple_HFS+", "Apple_HFSJ", "Microsoft Basic Data", "Windows_FAT_32", "DOS_FAT_32", "DOS_FAT_32_LBA", "ExFAT"] {
            let listing: [String:Any] = ["AllDisksAndPartitions": [["DeviceIdentifier":"disk0","Content":"Apple_HFS","VolumeName":"System"], ["DeviceIdentifier":"disk9","Partitions":[["DeviceIdentifier":"disk9s1","Content":format,"VolumeName":"Data"]]]]]
            XCTAssertEqual(parse(listing).confirmation()?.disks.map(\.id), ["disk9"], format)
        }
    }

    private var list: [String: Any] { ["AllDisksAndPartitions": [
        ["DeviceIdentifier":"disk0","Partitions":[["DeviceIdentifier":"disk0s1","VolumeName":"System","Content":"Apple_HFS"]]],
        ["DeviceIdentifier":"disk9","Partitions":[["DeviceIdentifier":"disk9s1","VolumeName":"Fixture","Content":"Apple_HFS"]]]
    ]] }
    private var info: [String: [String: Any]] { [
        "disk0":["WholeDisk":true,"Internal":true,"VirtualOrPhysical":"Physical","Ejectable":false],
        "disk9":["WholeDisk":true,"Internal":false,"VirtualOrPhysical":"Physical","Ejectable":true,"MediaName":"Fixture"]
    ] }
    private func parse(_ listing: [String:Any]? = nil, apfs: [String:Any]? = nil, root: [String:Any]? = ["ParentWholeDisk":"disk0"], information: [String:[String:Any]]? = nil) -> ExternalDiskSnapshot {
        ExternalDiskDiscovery.parse(list: listing ?? list, apfs: apfs, root: root, info: information ?? info, identity: { $0 == "disk9" ? 9 : 1 })
    }
    func testClassicPhysicalFixtureHasCompleteAffectedVolumeList() throws {
        let snapshot = parse(); XCTAssertTrue(snapshot.available)
        let disk = try XCTUnwrap(snapshot.disks.first { $0.id == "disk9" })
        XCTAssertTrue(disk.canEject); XCTAssertEqual(disk.volumes.map(\.name), ["Fixture"])
        XCTAssertEqual(snapshot.confirmation()?.disks.map(\.id), ["disk9"])
    }
    func testMissingStartupOrPhysicalProofCannotAuthorize() {
        XCTAssertNil(parse(root:nil).confirmation())
        var information = info; information["disk9"]?.removeValue(forKey: "VirtualOrPhysical")
        XCTAssertNil(parse(information:information).confirmation())
        XCTAssertNil(parse(root:["ParentWholeDisk":"disk9"]).confirmation())
    }
    func testAPFSPhysicalStoreMapsEveryVolumeAndStartupContainer() throws {
        let listing: [String:Any] = ["AllDisksAndPartitions": [
            ["DeviceIdentifier":"disk0","Partitions":[["DeviceIdentifier":"disk0s1","Content":"Apple_HFS","VolumeName":"System"]]],
            ["DeviceIdentifier":"disk9","Partitions":[["DeviceIdentifier":"disk9s2","Content":"Apple_APFS"]]]]]
        let apfs: [String:Any] = ["Containers":[["ContainerReference":"disk12", "PhysicalStores":[["DeviceIdentifier":"disk9s2"]],
            "Volumes":[["DeviceIdentifier":"disk12s1","Name":"First"],["DeviceIdentifier":"disk12s2","Name":"Second"]]]]]
        let snapshot = parse(listing,apfs:apfs)
        let disk = try XCTUnwrap(snapshot.disks.first { $0.id == "disk9" })
        XCTAssertTrue(disk.canEject); XCTAssertEqual(disk.volumes.map(\.name), ["First","Second"])
        XCTAssertNil(parse(listing,apfs:apfs,root:["APFSContainerReference":"disk12"]).confirmation())
        XCTAssertNil(parse(listing,apfs:nil).confirmation())
    }
    func testAmbiguousMultiStoreOrMalformedPartitionsAreIncomplete() {
        let bad: [String:Any] = ["AllDisksAndPartitions":[["DeviceIdentifier":"disk9","Partitions":"bad"]]]
        XCTAssertNil(parse(bad,root:["ParentWholeDisk":"disk9"]).confirmation())
        let apfs: [String:Any] = ["Containers":[["ContainerReference":"disk12", "PhysicalStores":[["DeviceIdentifier":"disk9s1"],["DeviceIdentifier":"disk0s1"]],"Volumes":[]]]]
        XCTAssertNil(parse(apfs:apfs,root:["APFSContainerReference":"disk12"]).confirmation())
    }

    // Apple silicon internal disk0: ISC, main and Recovery partitions, each the single physical store of its own APFS container.
    private func internalDisk(_ contents: [String] = ["Apple_APFS_ISC","Apple_APFS","Apple_APFS_Recovery"]) -> [String:Any] {
        ["AllDisksAndPartitions":[["DeviceIdentifier":"disk0","Content":"GUID_partition_scheme",
            "Partitions":contents.enumerated().map { part -> [String:Any] in ["DeviceIdentifier":"disk0s\(part.offset + 1)","Content":part.element] }]]]
    }
    private func container(_ reference: String, stores: [String], volumes: [String]) -> [String:Any] {
        ["ContainerReference":reference, "PhysicalStores":stores.map { store -> [String:Any] in ["DeviceIdentifier":store] },
         "Volumes":volumes.enumerated().map { volume -> [String:Any] in ["DeviceIdentifier":"\(reference)s\(volume.offset + 1)","Name":volume.element] }]
    }
    private func internalAPFS(_ edit: (inout [String:[String:Any]]) -> Void = { _ in }) -> [String:Any] {
        var byStore = ["disk0s1":container("disk1",stores:["disk0s1"],volumes:["iSCPreboot","xART","Hardware","Recovery"]),
                       "disk0s2":container("disk3",stores:["disk0s2"],volumes:["Fixture System","Preboot","Recovery","Update","Fixture Data","VM"]),
                       "disk0s3":container("disk2",stores:["disk0s3"],volumes:["Recovery","Update"])]
        edit(&byStore)
        return ["Containers":byStore.keys.sorted().compactMap { byStore[$0] }]
    }
    private func internalDisk0(_ listing: [String:Any], _ apfs: [String:Any], information: [String:[String:Any]]? = nil) throws -> ExternalDisk {
        try XCTUnwrap(parse(listing,apfs:apfs,root:["APFSContainerReference":"disk3"],information:information).disks.first { $0.id == "disk0" })
    }
    // What diskutil info reports for Apple silicon's internal SSD: listed as physical, described as "Unknown".
    private var appleFabric: [String:Any] { ["WholeDisk":true,"Internal":true,"VirtualOrPhysical":"Unknown","BusProtocol":"Apple Fabric","Ejectable":false] }
    private func appleFabric(_ edit: (inout [String:Any]) -> Void) -> [String:[String:Any]] { var disk0 = appleFabric; edit(&disk0); return ["disk0":disk0] }
    func testInternalISCAndRecoveryStoresMapThroughTheirOwnContainers() throws {
        let disk = try internalDisk0(internalDisk(), internalAPFS())
        XCTAssertTrue(disk.volumesComplete, "Apple_APFS_ISC and Apple_APFS_Recovery are APFS physical stores")
        XCTAssertEqual(disk.physical, true); XCTAssertEqual(disk.containsStartup, true)
        XCTAssertEqual(disk.volumes.count, 12)
        XCTAssertEqual(Set(disk.volumes.map(\.id)), Set((1...4).map { "disk1s\($0)" } + (1...6).map { "disk3s\($0)" } + (1...2).map { "disk2s\($0)" }))
    }
    func testInternalISCOrRecoveryStoreFollowsTheAPFSContainerRules() throws {
        for (store, reference) in [("disk0s1","disk1"),("disk0s3","disk2")] {
            let broken: [(String, (inout [String:[String:Any]]) -> Void)] = [
                ("missing container", { $0[store] = nil }),
                ("no volumes", { $0[store] = self.container(reference,stores:[store],volumes:[]) }),
                ("second physical store", { $0[store] = self.container(reference,stores:[store,"disk7s2"],volumes:["Recovery"]) }),
                ("two containers claim it", { $0[store+" copy"] = self.container("disk8",stores:[store],volumes:["Copy"]) })]
            for (label, edit) in broken {
                XCTAssertFalse(try internalDisk0(internalDisk(), internalAPFS(edit)).volumesComplete, "\(store): \(label)")
            }
        }
    }
    func testUnknownStorageContentStillMakesTheDiskIncomplete() throws {
        for unknown in ["Apple_Unknown_Store","Apple_APFS_Unknown"] {
            // disk0s3 keeps its matching container; only its content type is unknown.
            let disk = try internalDisk0(internalDisk(["Apple_APFS_ISC","Apple_APFS",unknown]), internalAPFS())
            XCTAssertFalse(disk.volumesComplete, unknown)
        }
    }
    func testAppleSiliconInternalDiskReportedAsUnknownIsPhysicalButNeverEjectable() throws {
        let disk = try internalDisk0(internalDisk(), internalAPFS(), information: ["disk0":appleFabric])
        XCTAssertEqual(disk.physical, true, "an internal whole disk described as Unknown is physical")
        XCTAssertTrue(disk.volumesComplete); XCTAssertEqual(disk.external, false)
        XCTAssertFalse(disk.canEject); XCTAssertNotNil(disk.unavailableReason)
    }
    func testUnknownPhysicalEvidenceStaysUnverifiedOutsideAnInternalWholeDisk() throws {
        for isInternal: Bool? in [false, nil] {
            var information = info; information["disk9"]?["VirtualOrPhysical"] = "Unknown"
            if let isInternal { information["disk9"]?["Internal"] = isInternal } else { information["disk9"]?["Internal"] = nil }
            let snapshot = parse(information: information)
            let disk = try XCTUnwrap(snapshot.disks.first { $0.id == "disk9" })
            XCTAssertEqual(disk.physical, false, "external disk, Internal: \(String(describing: isInternal))")
            XCTAssertFalse(disk.canEject); XCTAssertNil(snapshot.confirmation())
        }
        let missing = try internalDisk0(internalDisk(), internalAPFS(), information: appleFabric { $0["VirtualOrPhysical"] = nil })
        XCTAssertNil(missing.physical, "internal disk without VirtualOrPhysical")
        let other = try internalDisk0(internalDisk(), internalAPFS(), information: appleFabric { $0["VirtualOrPhysical"] = "Other" })
        XCTAssertEqual(other.physical, false, "only Physical, or Unknown on an internal disk, counts")
        let partial = try internalDisk0(internalDisk(), internalAPFS(), information: appleFabric { $0["WholeDisk"] = false })
        XCTAssertNil(partial.physical, "a non-whole disk is never physical evidence")
        for (label, evidence): (String, [String:Any]) in [("Virtual", ["VirtualOrPhysical":"Virtual"]), ("Disk Image", ["BusProtocol":"Disk Image"])] {
            let snapshot = parse(internalDisk(), apfs: internalAPFS(), root: ["APFSContainerReference":"disk3"],
                                 information: appleFabric { $0.merge(evidence) { _,new in new } })
            XCTAssertFalse(snapshot.disks.contains { $0.id == "disk0" }, "internal \(label) disk is still excluded")
        }
    }
}

final class ExternalDiskSystemTests: XCTestCase {
    func testPossibleUsersEmptyExitOneFlowsThroughValidatedAdapter() throws {
        var calls=0
        let reader=ExternalDiskSystem(command:{path,args,_,_ in
            XCTAssertEqual(path,"/usr/sbin/diskutil")
            if args == ["list","-plist","physical"] { return self.bytes(["AllDisksAndPartitions":[["DeviceIdentifier":"disk0","Content":"Apple_HFS","VolumeName":"System"],["DeviceIdentifier":"disk9","Partitions":[["DeviceIdentifier":"disk9s1","Content":"Apple_HFS","VolumeName":"Sample Disk"]]]]]) }
            if args == ["info","-plist","/"] {return self.bytes(["ParentWholeDisk":"disk0"])}
            if args == ["info","-plist","disk0"] {return self.bytes(["WholeDisk":true,"Internal":true,"VirtualOrPhysical":"Physical","Ejectable":false])}
            if args == ["info","-plist","disk9"] {return self.bytes(["WholeDisk":true,"Internal":false,"VirtualOrPhysical":"Physical","Ejectable":true])}
            if args == ["info","-plist","disk9s1"] {return self.bytes(["MountPoint":"/Volumes/Sample Disk"])}
            return self.bytes([:])
        },identity:{$0 == "disk9" ? 9:1},clock:{0},statusCommand:{path,args,_,_ in
            calls += 1;XCTAssertEqual(path,"/usr/sbin/lsof");XCTAssertEqual(args,["-n","-P","-Fpc","+f","--","/Volumes/Sample Disk"]);return (Data(),1)
        })
        let disk=try XCTUnwrap(reader.snapshot().disks.first {$0.id == "disk9"})
        let evidence=reader.users(of:disk);XCTAssertEqual(calls,1);XCTAssertTrue(evidence.available);XCTAssertTrue(evidence.users.isEmpty)
    }

    func testStatusRunnerKeepsEmptyExitOneWithoutChangingRunContract() {
        let ops = Shell.Operations(pipe: { (10,11) }, launch: { _,_,_ in true }, nonblocking: { _ in true }, poll: { _,_ in .ready }, read: { _,_ in .eof }, clock: { 0 }, running: { false }, exitStatus: { (true,1) }, sleep: { _ in }, terminate: {}, kill: {}, wait: {}, close: { _ in })
        XCTAssertEqual(Shell.runWithStatus("fixture", [], operations: ops)?.status, 1)
        XCTAssertEqual(Shell.runWithStatus("fixture", [], operations: ops)?.data, Data())
        XCTAssertNil(Shell.run("fixture", [], operations: ops))
        XCTAssertTrue(ExternalDiskSystem.usageOutput(data: Data(), status: 1).available)
        XCTAssertTrue(ExternalDiskSystem.usageOutput(data: Data(), status: 1).users.isEmpty)
        XCTAssertFalse(ExternalDiskSystem.usageOutput(data: Data("warning".utf8), status: 1).available)
        XCTAssertFalse(ExternalDiskSystem.usageOutput(data: Data(), status: 2).available)
    }

    private func bytes(_ value: [String:Any]) -> Data { try! PropertyListSerialization.data(fromPropertyList:value,format:.xml,options:0) }
    func testDiscoveryUsesOnlyFixedReadCommandsAndBoundedOutputs() {
        var calls: [[String]] = []
        let reader = ExternalDiskSystem(command: { path,args,timeout,cap in
            XCTAssertEqual(path,"/usr/sbin/diskutil"); XCTAssertGreaterThan(timeout,0); XCTAssertLessThanOrEqual(timeout,10)
            XCTAssertLessThanOrEqual(cap,1 << 20); calls.append(args)
            if args == ["list","-plist","physical"] { return self.bytes(["AllDisksAndPartitions":[]]) }
            return self.bytes([:])
        }, identity:{ _ in XCTFail("No disk identity expected");return 0 }, clock:{0})
        XCTAssertTrue(reader.snapshot().available)
        XCTAssertEqual(calls,[["list","-plist","physical"],["apfs","list","-plist"],["info","-plist","/"]])
    }
    func testOversizeOrInvalidPlistFailsClosedWithoutMoreCalls() {
        for data in [Data(repeating:65,count:(1 << 20)+1),Data("not plist".utf8)] {
            var calls = 0
            let reader=ExternalDiskSystem(command:{_,_,_,_ in calls += 1;return data},identity:{_ in 9})
            XCTAssertFalse(reader.snapshot().available);XCTAssertEqual(calls,1)
        }
    }
    func testUnknownOrForgedTargetNeverRunsAttribution() {
        var calls = 0
        let reader=ExternalDiskSystem(command:{_,_,_,_ in calls += 1;return nil},identity:{_ in 0})
        let disk=ExternalDisk(id:"--bad",identity:0,name:"Fixture",volumes:[],external:nil,physical:nil,ejectable:nil,containsStartup:nil,volumesComplete:false)
        XCTAssertFalse(reader.users(of:disk).available);XCTAssertEqual(calls,0)
    }
}

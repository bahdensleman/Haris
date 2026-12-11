import XCTest
import Foundation
import BatteryBarCore
@testable import BatteryBarPlatform

/// Only synthetic plist data enters the production reader. No native shell fallback.
final class DiskHealthReaderTests: XCTestCase {
    private final class Port {
        struct Call { let path: String; let args: [String]; let timeout: Double; let maxBytes: Int }
        var replies: [String: Data] = [:]
        var calls: [Call] = []
        lazy var reader = DiskHealthReader { [unowned self] path, args, timeout, maxBytes in
            calls.append(Call(path: path, args: args, timeout: timeout, maxBytes: maxBytes))
            return replies[args.last ?? ""]
        }
        func plist(_ target: String, _ fields: [String: Any]) throws {
            replies[target] = try PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
        }
    }
    private func root(_ status: String? = "Verified", stores: [String]? = ["disk4s2", "disk7s3"], apfs: Bool = true) -> [String: Any] {
        var fields: [String: Any] = ["FilesystemType": apfs ? "apfs" : "hfs", "Type (Bundle)": apfs ? "apfs" : "hfs"]
        fields["SMARTStatus"] = status
        fields["APFSPhysicalStores"] = stores.map { $0.map { ["APFSPhysicalStore": $0] } }
        return fields
    }
    private func store(_ status: String?) -> [String: Any] {
        var fields: [String: Any] = ["ParentWholeDisk": "disk4", "SolidState": true, "Internal": true]
        fields["SMARTStatus"] = status
        return fields
    }
    func testAPFSHealthReadsEveryValidatedPhysicalStore() throws {
        for rootStatus in ["Verified", nil] as [String?] {
            let f = Port()
            try f.plist("/", root(rootStatus)); try f.plist("disk4s2", store("Verified")); try f.plist("disk7s3", store("Failing"))
            let result = f.reader.read()
            XCTAssertEqual(f.calls.map(\.args), [["info", "-plist", "/"], ["info", "-plist", "disk4s2"], ["info", "-plist", "disk7s3"],
                                                  ["info", "-plist", "disk4"]],
                           "Read root and every physical store once, including when root SMARTStatus is absent, then the first store's whole disk once")
            XCTAssertEqual(result.stores.map(\.identifier), ["disk4s2", "disk7s3"], "Preserve every store in topology order")
            XCTAssertEqual(result.stores.map(\.state), [.verified, .failing], "Keep per-store evidence")
            XCTAssertEqual(result.state, .failing, "Second-store Failing dominates even a missing root status")
            XCTAssertEqual(result.stores.first?.solidState, true, "Read SolidState from the physical store")
            XCTAssertEqual(result.stores.first?.internalDrive, true, "Read Internal from the physical store")
        }
    }
    func testDriveStatesStayDistinctAndWorstResultWins() throws {
        let cases: [(String?, String?, String?, DiskHealthState)] = [
            ("Verified", "Verified", "Verified", .verified),
            ("Verified", "Verified", "Failing", .failing),
            ("Verified", "Failing", "Not Supported", .failing),
            ("Not Supported", "Not Supported", "Not Supported", .notSupported),
            (nil, nil, nil, .notAvailable),
            (nil, "Verified", "Verified", .verified),
            ("Not Supported", "Verified", "Verified", .verified),
            ("Unrecognized", "Verified", "Verified", .verified), // Root status parses as readError.
            ("Failing", "Verified", "Verified", .failing),
            ("Verified", "Verified", nil, .incomplete),
            ("Verified", "Verified", "Not Supported", .incomplete)]
        for (r, a, b, expected) in cases {
            let f = Port(); try f.plist("/", root(r)); try f.plist("disk4s2", store(a)); try f.plist("disk7s3", store(b))
            XCTAssertEqual(f.reader.read().state, expected, "root=\(r ?? "missing"), stores=\(a ?? "missing"),\(b ?? "missing")")
        }
    }
    func testUnreadablePeerIsIncompleteButCannotHideConfirmedFailure() throws {
        for (status, expected) in [("Verified", DiskHealthState.incomplete), ("Failing", .failing)] {
            let f = Port(); try f.plist("/", root()); try f.plist("disk4s2", store(status))
            let result = f.reader.read()
            XCTAssertEqual(result.state, expected, "\(status) plus unreadable peer aggregates honestly")
            XCTAssertEqual(result.stores.map(\.state), [status == "Failing" ? .failing : .verified, .readError], "Unreadable store remains visible")
        }
    }
    func testAPFSEmptyMissingOrMalformedTopologyCannotVerify() throws {
        for stores in [nil, []] as [[String]?] {
            let f = Port(); try f.plist("/", root(stores: stores))
            XCTAssertEqual(f.reader.read().state, .incomplete, "APFS without identified stores is incomplete even with root Verified")
        }
        for malformed: Any in ["disk4s2", [["unexpected": "disk4s2"]], [12]] {
            let f = Port(); var fields = root(); fields["APFSPhysicalStores"] = malformed; try f.plist("/", fields)
            XCTAssertNotEqual(f.reader.read().state, .verified, "Malformed topology never proves health")
            XCTAssertEqual(f.calls.map(\.args), [["info", "-plist", "/"]], "Malformed entries cannot execute a command")
        }
    }
    func testNonAPFSRootMayReportItsOwnFiveStates() throws {
        for (raw, expected) in [("Verified" as String?, DiskHealthState.verified), ("Failing", .failing), ("Not Supported", .notSupported), (nil, .notAvailable)] {
            let f = Port(); try f.plist("/", root(raw, stores: nil, apfs: false))
            XCTAssertEqual(f.reader.read().state, expected, "Non-APFS root status \(raw ?? "missing")")
            XCTAssertEqual(f.calls.map(\.args), [["info", "-plist", "/"]], "Non-APFS needs only the authorized root query")
        }
        let port = Port()
        withExtendedLifetime(port) {
            XCTAssertEqual(port.reader.read().state, .readError, "Command failure is distinct from an absent key")
        }
    }
    func testCommandsUseFixedAllowlistAndRejectEveryMalformedIdentifier() throws {
        let bad = ["disk0", "/dev/disk0s2", "disk0s2;echo x", "disk0s2\n", " disk0s2", "disk0s2 ", "disk0s2/../disk1s1", "disk0s2s3", "disk١s٢", "-plist", "$(echo x)", "disk-1s2", "disk1s"]
        for identifier in bad {
            let f = Port(); try f.plist("/", root(stores: [identifier, "disk8s12"]))
            try f.plist("disk8s12", store("Verified"))
            let result = f.reader.read()
            XCTAssertEqual(f.calls.map(\.path), ["/usr/sbin/diskutil", "/usr/sbin/diskutil", "/usr/sbin/diskutil"], "Only diskutil may run; rejected \(identifier.debugDescription)")
            XCTAssertEqual(f.calls.map(\.args), [["info", "-plist", "/"], ["info", "-plist", "disk8s12"], ["info", "-plist", "disk4"]],
                           "Never interpolate an identifier; only the validated first store's ParentWholeDisk is queried, once")
            XCTAssertNotEqual(result.state, .verified, "Rejected topology prevents Verified")
            for call in f.calls {
                XCTAssertTrue(call.timeout.isFinite && call.timeout > 0 && call.timeout <= 10, "Each command has a timeout of at most 10 s")
                XCTAssertTrue(call.maxBytes > 0 && call.maxBytes <= 1 << 20, "Each command has at most 1 MiB output")
            }
        }
    }
    func testDuplicateStoresAreReadOnce() throws {
        let f = Port(); try f.plist("/", root(stores: ["disk4s2", "disk4s2"])); try f.plist("disk4s2", store("Verified"))
        XCTAssertEqual(f.reader.read().state, .verified)
        XCTAssertEqual(f.calls.map(\.args), [["info", "-plist", "/"], ["info", "-plist", "disk4s2"], ["info", "-plist", "disk4"]],
                       "Repeated topology entries cannot duplicate subprocesses; the whole disk is read once too")
    }
    func testMalformedUnknownAndWrongTypedSMARTAreNotVerified() throws {
        for value: Any in [true, 1, ["Verified"], "verified", "Healthy", ""] {
            let f = Port(); var fields = root(stores: nil, apfs: false); fields["SMARTStatus"] = value; try f.plist("/", fields)
            let state = f.reader.read().state
            XCTAssertEqual(f.calls.count, 1, "Unknown SMART values must still be parsed through the root command port")
            XCTAssertNotEqual(state, .verified, "Do not invent Verified from \(value)")
            XCTAssertNotEqual(state, .failing, "Unknown status is not a failure report")
        }
    }
    func testTimeoutCancelledOversizedAndInvalidOutputStayReadErrors() throws {
        var oversizedFields = root("Verified", stores: nil, apfs: false)
        oversizedFields["SyntheticPadding"] = String(repeating: "x", count: (1 << 20) + 1)
        let oversized = try PropertyListSerialization.data(fromPropertyList: oversizedFields, format: .xml, options: 0)
        // This is a valid Verified plist: rejecting it must depend on the output
        // bound, not an unrelated parse error.
        for data in [nil, Data(), Data("not a plist".utf8), oversized] as [Data?] {
            let f = Port(); f.replies["/"] = data
            XCTAssertEqual(f.reader.read().state, .readError, "nil (timeout/cancel), invalid or oversized output is a read error")
            XCTAssertEqual(f.calls.count, 1, "A failed root query cannot fan out or retry forever")
        }
    }

    // MARK: - 1.2 disk popover (Issue #353): the physical device

    private func wholeDisk(model: Any? = "APPLE SSD AP2048Z") -> [String: Any] {
        var fields: [String: Any] = ["Size": NSNumber(value: UInt64(2_000_000_000_000)), "Internal": true, "BusProtocol": "Apple Fabric",
                                     "SolidState": true, "SMARTStatus": "Verified", "DeviceIdentifier": "disk4"]
        fields["MediaName"] = model
        return fields
    }
    func testTheWholeDiskDescribesTheDevice() throws {
        let f = Port()
        // The second store sits on another whole disk: only the first store's whole disk describes the device.
        var second = store("Verified"); second["ParentWholeDisk"] = "disk7"
        try f.plist("/", root()); try f.plist("disk4s2", store("Verified")); try f.plist("disk7s3", second); try f.plist("disk4", wholeDisk())
        try f.plist("disk7", wholeDisk(model: "OTHER DRIVE"))
        let result = f.reader.read()
        XCTAssertFalse(f.calls.contains { $0.args == ["info", "-plist", "disk7"] }, "The second store's whole disk is never queried")
        XCTAssertEqual(result.device, DiskHealthDevice(model: "APPLE SSD AP2048Z", size: 2_000_000_000_000, internalDrive: true,
                                                       busProtocol: "Apple Fabric", solidState: true), "Model, size, internal, protocol, solid state")
        XCTAssertEqual(f.calls.map(\.args), [["info", "-plist", "/"], ["info", "-plist", "disk4s2"], ["info", "-plist", "disk7s3"], ["info", "-plist", "disk4"]],
                       "One more bounded query, once, for the first store's whole disk")
        XCTAssertEqual(result.state, .verified, "The device query never changes the health state")
        XCTAssertEqual(result.stores.map(\.identifier), ["disk4s2", "disk7s3"])
        for call in f.calls {
            XCTAssertEqual(call.path, "/usr/sbin/diskutil")
            XCTAssertTrue(call.timeout.isFinite && call.timeout > 0 && call.timeout <= 10, "Each command has a timeout of at most 10 s")
            XCTAssertTrue(call.maxBytes > 0 && call.maxBytes <= 1 << 20, "Each command has at most 1 MiB output")
        }
    }
    func testMissingOrMalformedDeviceFieldsAreLeftOut() throws {
        for model: Any? in ["", nil, 12] {
            let f = Port()
            try f.plist("/", root(stores: ["disk4s2"])); try f.plist("disk4s2", store("Verified")); try f.plist("disk4", wholeDisk(model: model))
            let device = f.reader.read().device
            XCTAssertNotNil(device, "The other fields still describe the drive")
            XCTAssertNil(device?.model, "No usable MediaName (\(String(describing: model))): no model")
            XCTAssertEqual(device?.busProtocol, "Apple Fabric")
        }
        let unanswered = Port()
        try unanswered.plist("/", root(stores: ["disk4s2"])); try unanswered.plist("disk4s2", store("Verified"))
        let result = unanswered.reader.read()
        XCTAssertNil(result.device, "No whole-disk reply: no device")
        XCTAssertEqual(result.state, .verified, "A failed device query never turns into a health error")
        XCTAssertEqual(unanswered.calls.map(\.args).last, ["info", "-plist", "disk4"])
    }
    func testOnlyAWholeDiskIdentifierIsQueriedForTheDevice() throws {
        for parent in ["disk4s2", "/dev/disk4", "disk4;echo x", "disk4\n", " disk4", "disk", "disk٤", "-plist", "$(echo x)", "disk-4"] {
            let f = Port()
            var fields = store("Verified"); fields["ParentWholeDisk"] = parent
            try f.plist("/", root(stores: ["disk4s2"])); try f.plist("disk4s2", fields)
            if parent != "disk4s2" { try f.plist(parent, wholeDisk()) }
            let result = f.reader.read()
            XCTAssertEqual(f.calls.map(\.args), [["info", "-plist", "/"], ["info", "-plist", "disk4s2"]],
                           "Never query \(parent.debugDescription) as a whole disk")
            XCTAssertNil(result.device)
            XCTAssertEqual(result.state, .verified)
        }
        let f = Port()
        try f.plist("/", root(stores: ["disk4s2"])); try f.plist("disk4s2", store("Verified")); try f.plist("disk4", wholeDisk())
        XCTAssertNotNil(f.reader.read().device, "Control: a valid whole-disk identifier is queried")
    }
}

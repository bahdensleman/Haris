import Foundation
import CoreFoundation
import BatteryBarCore

/// Read-only startup-drive evidence. The injected port has the same bounds as
/// ModuleNativeReaders; it never receives shell text or an unvalidated device.
public struct DiskHealthReader {
    private let shell: (String, [String], Double, Int) -> Data?
    private static let maxBytes = 1 << 20
    public init(shell: @escaping (String, [String], Double, Int) -> Data?) { self.shell = shell }

    public func read() -> DiskHealthResult {
        guard let root = info("/") else { return DiskHealthResult(state: .readError) }
        let rootState = state(root)
        let apfs = (root["FilesystemType"] as? String)?.lowercased() == "apfs"
            || (root["Type (Bundle)"] as? String)?.lowercased() == "apfs"
            || root["APFSPhysicalStores"] != nil
        guard apfs else { return DiskHealthResult(state: rootState) }
        var incomplete = false
        var identifiers: [String] = []
        if let entries = root["APFSPhysicalStores"] as? [Any] {
            for entry in entries {
                guard let fields = entry as? [String: Any], let id = fields["APFSPhysicalStore"] as? String,
                      Self.validIdentifier(id) else { incomplete = true; continue }
                if !identifiers.contains(id) { identifiers.append(id) }
            }
        } else { incomplete = true }
        if identifiers.isEmpty { incomplete = true }
        // Each subprocess and its response are bounded; only one store is in
        // memory/being queried at a time. The root plist bounds the topology.
        var parent: String?
        let stores = identifiers.enumerated().map { index, id -> DiskHealthStore in
            guard let fields = info(id) else { return .init(identifier: id, state: .readError) }
            if index == 0 { parent = fields["ParentWholeDisk"] as? String }
            return .init(identifier: id, state: state(fields), solidState: boolean(fields["SolidState"]),
                         internalDrive: boolean(fields["Internal"]))
        }
        // With complete APFS topology, the physical stores provide coverage;
        // the logical volume need not expose a matching SMART status.
        let states = stores.map(\.state)
        let aggregate: DiskHealthState
        if rootState == .failing || states.contains(.failing) { aggregate = .failing }
        else if incomplete { aggregate = .incomplete }
        else if let first = states.first, states.allSatisfy({ $0 == first }) { aggregate = first }
        else { aggregate = .incomplete }
        return DiskHealthResult(state: aggregate, stores: stores, device: parent.flatMap(device))
    }
    /// 1.2 disk popover: one more bounded query, for the first store's whole disk only.
    /// A missing or failed reply leaves the device out and never changes the health state.
    private func device(_ wholeDisk: String) -> DiskHealthDevice? {
        guard Self.validWholeDisk(wholeDisk), let fields = info(wholeDisk) else { return nil }
        let model = (fields["MediaName"] as? String).flatMap { $0.isEmpty || $0.unicodeScalars.count > 256 ? nil : $0 }
        let bus = (fields["BusProtocol"] as? String).flatMap { $0.isEmpty || $0.unicodeScalars.count > 256 ? nil : $0 }
        return DiskHealthDevice(model: model, size: unsigned(fields["TotalSize"]) ?? unsigned(fields["Size"]),
                                internalDrive: boolean(fields["Internal"]), busProtocol: bus, solidState: boolean(fields["SolidState"]))
    }
    private func info(_ target: String) -> [String: Any]? {
        guard target == "/" || Self.validIdentifier(target) || Self.validWholeDisk(target),
              let bytes = shell("/usr/sbin/diskutil", ["info", "-plist", target], 10, Self.maxBytes),
              !bytes.isEmpty, bytes.count <= Self.maxBytes else { return nil }
        return (try? PropertyListSerialization.propertyList(from: bytes, options: [], format: nil)) as? [String: Any]
    }
    private static func validIdentifier(_ id: String) -> Bool {
        // Anchored ASCII grammar; unlike $, \z does not accept a final newline.
        id.range(of: #"\Adisk[0-9]+s[0-9]+\z"#, options: .regularExpression) != nil
    }
    private static func validWholeDisk(_ id: String) -> Bool {
        id.range(of: #"\Adisk[0-9]+\z"#, options: .regularExpression) != nil
    }
    private func state(_ fields: [String: Any]) -> DiskHealthState {
        guard let raw = fields["SMARTStatus"] else { return .notAvailable }
        guard let value = raw as? String else { return .readError }
        switch value {
        case "Verified": return .verified
        case "Failing": return .failing
        case "Not Supported": return .notSupported
        default: return .readError
        }
    }
    private func unsigned(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return UInt64(number.stringValue)
    }
    private func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
}

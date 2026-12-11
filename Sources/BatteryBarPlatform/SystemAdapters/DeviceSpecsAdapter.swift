import Foundation
import IOKit

/// What this Mac is, read from cheap local sources. Unknown parts stay nil;
/// the serial number and other identifiers are never read.
public struct DeviceSpecs: Equatable, Sendable {
    public struct CoreGroup: Equatable, Sendable {
        public let name: String
        public let count: Int
        public init(name: String, count: Int) { self.name = name; self.count = count }
    }
    /// "MacBook Pro (16-inch, M5 Pro)"; Apple silicon only.
    public var modelName: String?
    /// "Mac17,8".
    public var modelIdentifier: String?
    /// "Apple M5 Pro".
    public var chip: String?
    /// CPU cores by kind, fastest first.
    public var cpuCores: [CoreGroup] = []
    public var gpuCores: Int?
    public var memoryBytes: UInt64?
    /// Startup disk capacity.
    public var diskBytes: UInt64?
    /// "27.0.1".
    public var systemVersion: String?
    /// "26A434".
    public var systemBuild: String?
    /// The main display, filled in by the app.
    public var display: String?
    /// The battery's capacity when new, in mAh, when the battery reports it as its own value.
    public var batteryDesignCapacity: Int?
    public init() {}
}

/// The IOKit registry values the reader asks for, one named value at a time.
public struct DeviceSpecsRegistry {
    public var pathProperty: (_ path: String, _ key: String) -> Any?
    public var serviceProperty: (_ serviceClass: String, _ key: String) -> Any?
    /// One named value inside a service's dictionary property; only that value leaves the registry.
    public var serviceSubproperty: (_ serviceClass: String, _ parent: String, _ key: String) -> Any?
    public init(pathProperty: @escaping (String, String) -> Any?, serviceProperty: @escaping (String, String) -> Any?,
                serviceSubproperty: @escaping (String, String, String) -> Any? = { _, _, _ in nil }) {
        self.pathProperty = pathProperty; self.serviceProperty = serviceProperty; self.serviceSubproperty = serviceSubproperty
    }
    public static let live = DeviceSpecsRegistry(
        pathProperty: { path, key in
            let entry = IORegistryEntryFromPath(kIOMainPortDefault, path)
            guard entry != 0 else { return nil }
            defer { IOObjectRelease(entry) }
            return IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        },
        serviceProperty: { name, key in
            let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(name))
            guard service != 0 else { return nil }
            defer { IOObjectRelease(service) }
            return IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        },
        serviceSubproperty: { name, parent, key in
            let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(name))
            guard service != 0 else { return nil }
            defer { IOObjectRelease(service) }
            return single(IORegistryEntryCreateCFProperty(service, parent as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue(), key: key)
        })
    /// The one value under `key` in a registry dictionary; nothing else in it is returned.
    public static func single(_ object: AnyObject?, key: String) -> Any? {
        (object as? NSDictionary)?[key]
    }
}

/// Reads `DeviceSpecs` from sysctl, IOKit and the startup volume. Every read is
/// local and quick; nothing is cached here.
public enum DeviceSpecsReader {
    public static func live(registry: DeviceSpecsRegistry = .live) -> DeviceSpecs {
        var specs = DeviceSpecs()
        specs.modelName = text(registry.pathProperty("IODeviceTree:/product", "product-name"))
        specs.modelIdentifier = sysctlString("hw.model")
        specs.chip = sysctlString("machdep.cpu.brand_string")
        specs.cpuCores = cpuCores()
        specs.gpuCores = positive(registry.serviceProperty("AGXAccelerator", "gpu-core-count"))
        specs.memoryBytes = sysctlValue("hw.memsize", as: UInt64.self).flatMap { $0 > 0 ? $0 : nil }
        if let total = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeTotalCapacityKey]).volumeTotalCapacity,
           total > 0 { specs.diskBytes = UInt64(total) }
        let version = ProcessInfo.processInfo.operatingSystemVersion
        specs.systemVersion = version.patchVersion == 0 ? "\(version.majorVersion).\(version.minorVersion)"
            : "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
        specs.systemBuild = sysctlString("kern.osversion")
        // Only the battery's own value: its other dictionaries can hold a serial number. macOS 27
        // keeps it only under BatteryData, so that one value is taken from there, never the dictionary.
        specs.batteryDesignCapacity = positive(registry.serviceProperty("AppleSmartBattery", "DesignCapacity"))
            ?? positive(registry.serviceSubproperty("AppleSmartBattery", "BatteryData", "DesignCapacity"))
        return specs
    }

    /// Performance levels, fastest first; a Mac without them has one unnamed group.
    private static func cpuCores() -> [DeviceSpecs.CoreGroup] {
        let levels = Int(sysctlValue("hw.nperflevels", as: Int32.self) ?? 0)
        if levels > 0 {
            let groups = (0..<levels).compactMap { level -> DeviceSpecs.CoreGroup? in
                guard let count = sysctlValue("hw.perflevel\(level).physicalcpu", as: Int32.self), count > 0 else { return nil }
                return .init(name: sysctlString("hw.perflevel\(level).name") ?? "", count: Int(count))
            }
            if !groups.isEmpty { return groups }
        }
        guard let count = sysctlValue("hw.physicalcpu", as: Int32.self), count > 0 else { return [] }
        return [.init(name: "", count: Int(count))]
    }

    private static func text(_ value: Any?) -> String? {
        let raw: String?
        if let data = value as? Data { raw = String(decoding: data.prefix { $0 != 0 }, as: UTF8.self) } else { raw = value as? String }
        return raw.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    private static func positive(_ value: Any?) -> Int? {
        (value as? NSNumber).map(\.intValue).flatMap { $0 > 0 ? $0 : nil }
    }

    private static func sysctlValue<T>(_ name: String, as type: T.Type) -> T? {
        var size = MemoryLayout<T>.size
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: MemoryLayout<T>.alignment)
        defer { pointer.deallocate() }
        guard sysctlbyname(name, pointer, &size, nil, 0) == 0, size == MemoryLayout<T>.size else { return nil }
        return pointer.load(as: T.self)
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0, size <= 4_096 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let text = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

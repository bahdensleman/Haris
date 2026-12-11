import Foundation
import BatteryBarPlatform

/// Compatibility fields and display formatting. Native bodies are shared in Platform.
struct SystemInfo {
    struct Usage {
        let used: UInt64
        let total: UInt64
        var percent: Int { total == 0 ? 0 : Int(safely: min(Double(used) / Double(total) * 100, 100), in: 0...100) ?? 0 }
    }
    struct MemoryDetail {
        let total: UInt64
        let app: UInt64
        let wired: UInt64
        let compressed: UInt64
        let cached: UInt64
        var used: UInt64 { app + wired + compressed }
        var usage: Usage { Usage(used: used, total: total) }
    }
    static func readMemory() -> Usage? { readMemoryDetail()?.usage }
    static func readMemoryDetail() -> MemoryDetail? {
        let reader = ModuleNativeReaders(operations: .live())
        guard case .memory(let memory)? = reader.compatibilityDetail(.memoryFast, kind: .memory) else { return nil }
        return MemoryDetail(total: memory.total, app: memory.app, wired: memory.wired, compressed: memory.compressed, cached: memory.cached)
    }
    static func readSwap() -> (used: UInt64, total: UInt64)? {
        let reader = ModuleNativeReaders(operations: .live())
        return reader.compatibilitySwap().map { ($0.used, $0.total) }
    }
    static func readDisk() -> Usage? {
        let reader = ModuleNativeReaders(operations: .live())
        guard case .diskCapacity(let disk)? = reader.compatibilityDetail(.diskCapacity, kind: .diskCapacity) else { return nil }
        return Usage(used: disk.used, total: disk.total)
    }
    static func format(_ bytes: UInt64, style: ByteCountFormatter.CountStyle = .file) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = style
        formatter.allowedUnits = [.useGB, .useMB]
        return formatter.string(fromByteCount: Int64(clamping: bytes))
    }
}

import Foundation

public struct PossibleDiskUser: Equatable {
    public let processID: Int32
    public let name: String
    public init(processID: Int32, name: String) { self.processID = processID; self.name = name }
}
public struct DiskUsageEvidence: Equatable {
    public let users: [PossibleDiskUser]
    public let available: Bool
    /// Unprivileged process visibility can never prove this list exhaustive.
    public let partial: Bool
    public func naming(_ name: (PossibleDiskUser) -> String) -> DiskUsageEvidence {
        .init(users: users.map { user in
            let value = String(name(user).unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(128))
            return .init(processID: user.processID, name: value.isEmpty ? "Unknown app" : value)
        }, available: available, partial: partial)
    }
}
public enum DiskUsageAdapter {
    public static func parse(_ output: Data?, resolveName: (Int32) -> String? = { _ in nil }) -> DiskUsageEvidence {
        guard let output, output.count <= 256 * 1024, let text = String(data: output, encoding: .utf8) else {
            return DiskUsageEvidence(users: [], available: false, partial: true)
        }
        var users: [PossibleDiskUser] = [], seen = Set<Int32>(), pid: Int32?
        var command: String?
        func flush() {
            guard let value = pid, !seen.contains(value), users.count < 50 else { return }
            seen.insert(value)
            let raw = resolveName(value) ?? command ?? "Unknown app"
            let clean = String(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(128))
            users.append(.init(processID: value, name: clean.isEmpty ? "Unknown app" : clean))
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            switch line.first {
            case "p":
                flush()
                guard let value = Int32(line.dropFirst()), value > 0 else {
                    return DiskUsageEvidence(users: users, available: false, partial: true)
                }
                pid = value; command = nil
            case "c": if pid != nil { command = String(line.dropFirst()) }
            default: break // never expose file names, descriptors or other fields
            }
        }
        flush()
        return DiskUsageEvidence(users: users, available: true, partial: true)
    }
}

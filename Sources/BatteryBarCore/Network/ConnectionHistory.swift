import Foundation

public enum ConnectionPathState: String, Codable { case unknown, available, unavailable, connectionNeeded }
/// `paused` is only read from rows saved by older versions; its raw value is kept so they still decode, and nothing records it now.
public enum ConnectionEndReason: String, Codable { case restored, sleep, stopped, paused = "licenseLost", recordingOff, clockChanged, unknown }
public struct ConnectionRecord: Codable, Equatable {
    public let id: UUID
    public let startWall: Date
    public var endWall: Date?
    public var observedDurationSeconds: Double?
    public let state: ConnectionPathState
    public let startKnown: Bool
    public var endReason: ConnectionEndReason?
}
public struct ConnectionHistory: Codable {
    public static let byteLimit = 1 << 20
    public private(set) var version = 1
    public private(set) var records: [ConnectionRecord] = []
    public private(set) var coverageStart: Date?
    public private(set) var truncated = false
    private var activeMonotonic: Double?
    private var lastMonotonic: Double?
    private var lastWall: Date?
    /// Uptime at which the current run of consistent clock samples began (runtime only).
    private var runStart: Double?
    /// Clock trust (OD-1): wall time must agree with uptime for this long, with no
    /// jump, sleep gap, stop or relaunch in between, before any row is deleted.
    public static let trustSeconds: Double = 600
    /// Expiry as a view (OD-1): rows that started within the last 30 days of `now`
    /// and no more than 5 minutes after it. Hidden rows stay in `records` and on disk
    /// until a trusted clock prunes them; render and count this set, never `records`.
    public func visible(now: Date) -> [ConnectionRecord] {
        guard now.timeIntervalSince1970.isFinite else { return [] }
        let cutoff = now.addingTimeInterval(-30 * 86400), latest = now.addingTimeInterval(300)
        return records.filter { $0.startWall >= cutoff && $0.startWall <= latest }
    }
    /// Records one clock sample. A jump closes the open row as `clockChanged`, becomes
    /// the fresh baseline and is rejected (no row is stamped with the jumped time); the
    /// next consistent sample is accepted, with unknown coverage across the jump.
    /// `trusted` is true once the current consistent run has lasted `trustSeconds`.
    private mutating func sample(_ wall:Date,_ monotonic:Double)->(accepted:Bool,trusted:Bool) {
        guard wall.timeIntervalSince1970.isFinite,monotonic.isFinite else{return (false,false)}
        let jump=jumped(wall,monotonic)
        if jump { close(.clockChanged,wall:nil,monotonic:nil);activeMonotonic=nil;runStart=nil }
        if lastWall == nil || runStart == nil { runStart=monotonic }
        lastWall=wall;lastMonotonic=monotonic
        return (!jump, !jump && monotonic-(runStart ?? monotonic) >= Self.trustSeconds)
    }
    private mutating func resetClock() { lastWall=nil;lastMonotonic=nil;runStart=nil }
    /// The jump test shared by observe/end and lifecycle pruning: wall time that
    /// disagrees with elapsed monotonic time since the last trusted tick.
    private func jumped(_ wall:Date,_ monotonic:Double)->Bool {
        guard let previous=lastWall,let tick=lastMonotonic else{return false}
        return monotonic < tick || abs(wall.timeIntervalSince(previous)-(monotonic-tick)) > 5
    }
    private enum CodingKeys: String, CodingKey { case version, records, coverageStart, truncated }
    public enum Invalid: Error { case data }
    public init() {}
    public mutating func observe(_ state: ConnectionPathState, wall: Date, monotonic: Double) {
        let clock = sample(wall, monotonic)
        guard clock.accepted else { return }
        // Inside the trust window (launch, wake, after a stop or jump) rows are appended
        // and saved, but none is expired.
        defer { if clock.trusted { expire(now: wall) } }
        if activeMonotonic != nil, records.last?.state == state { return }
        let knownLoss = activeMonotonic != nil && records.last?.state == .available && state == .unavailable
        close(.restored, wall: wall, monotonic: monotonic)
        records.append(.init(id: UUID(), startWall: wall, state: state, startKnown: knownLoss))
        activeMonotonic = monotonic
        if coverageStart == nil { coverageStart = wall }
        cap()
    }
    public mutating func end(_ reason: ConnectionEndReason, wall: Date, monotonic: Double) {
        guard activeMonotonic != nil else { return }
        let clock = sample(wall, monotonic)
        if clock.accepted {
            close(reason, wall:wall, monotonic:monotonic)
            records.append(.init(id: UUID(), startWall: wall, state: .unknown, startKnown: false, endReason: reason))
            cap()
        }
        // Observation stops: the next sample may follow a sleep, so it starts a new run.
        activeMonotonic = nil; resetClock(); if clock.trusted { expire(now: wall) }
    }
    private mutating func close(_ reason: ConnectionEndReason, wall: Date?, monotonic: Double?) {
        guard let index = records.indices.last, records[index].endReason == nil else { return }
        let duration = monotonic.flatMap { end in activeMonotonic.map { end - $0 } }
        let validWall = wall.flatMap { $0 >= records[index].startWall ? $0 : nil }
        records[index].endWall = validWall; records[index].endReason = validWall == nil && reason != .clockChanged ? .unknown : reason
        if records[index].state != .unknown, records[index].state != .connectionNeeded,
           validWall != nil, let duration, duration.isFinite, duration >= 0 { records[index].observedDurationSeconds = duration }
    }
    public mutating func recoverInterrupted() {
        for index in records.indices where records[index].endReason == nil {
            records[index].endReason = .unknown; records[index].endWall = nil; records[index].observedDurationSeconds = nil
        }
        activeMonotonic = nil; resetClock()
    }
    /// Lifecycle tick (load, wake, sleep, access or setting change), recording or not:
    /// it records a clock sample, so trust builds even while locked, and deletes expired
    /// rows only under a trusted clock. A jump closes the open row and restarts the run.
    public mutating func prune(now: Date, monotonic: Double) {
        if sample(now, monotonic).trusted { expire(now: now) }
    }
    /// Removes rows that are genuinely older than 30 days by an already trusted `now`.
    private mutating func expire(now: Date) {
        guard now.timeIntervalSince1970.isFinite else{return}
        let count = records.count, cutoff = now.addingTimeInterval(-30 * 86400)
        records.removeAll { $0.startWall < cutoff }
        if records.count != count { truncated = true; coverageStart = records.first?.startWall }
        cap()
        if records.isEmpty { activeMonotonic = nil }
    }
    private mutating func cap() {
        guard records.count > 1000 else { return }
        records.removeFirst(records.count - 1000); truncated = true; coverageStart = records.first?.startWall
    }
    public func encoded() throws -> Data {
        let data = try JSONEncoder().encode(self)
        guard data.count <= Self.byteLimit else { throw Invalid.data }; return data
    }
    public static func decode(_ data: Data, now: Date) throws -> ConnectionHistory {
        guard data.count <= byteLimit else { throw Invalid.data }
        var value = try JSONDecoder().decode(Self.self, from: data)
        guard value.version == 1, Set(value.records.map(\.id)).count == value.records.count,
              value.records.allSatisfy({ row in
                  row.startWall.timeIntervalSince1970.isFinite &&
                  (row.endWall.map { $0.timeIntervalSince1970.isFinite && $0 >= row.startWall } ?? true) &&
                  (row.observedDurationSeconds.map { $0.isFinite && $0 >= 0 && $0 <= 30 * 86400 + 5 && row.endWall != nil && row.endReason != nil && row.state != .unknown && row.state != .connectionNeeded } ?? true)
              }) else { throw Invalid.data }
        // Load never expires rows (a launch clock is not yet trusted); only the cap applies.
        value.cap()
        return value
    }
    public func interruptionCount(now: Date) -> Int { visible(now: now).filter { $0.state == .unavailable && $0.startKnown }.count }
    public func observedInterruptionSeconds(now: Date) -> Double {
        visible(now: now).filter { $0.state == .unavailable }.compactMap(\.observedDurationSeconds).reduce(0, +)
    }
}

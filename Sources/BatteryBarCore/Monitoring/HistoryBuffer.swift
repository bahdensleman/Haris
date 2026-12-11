import Foundation

public enum HistoryWindow { case oneMinute, fiveMinutes }
public enum HistoryGap: Equatable {
    case sleep, missing, measuring, unavailable(UnavailableReason), stale
}
public enum HistoryContent: Equatable { case value(MetricSample), gap(HistoryGap) }
public struct HistoryObservation: Equatable {
    public let at: Double
    public let segment: UInt64
    public let content: HistoryContent
    public init(at: Double, segment: UInt64, content: HistoryContent) {
        self.at = at; self.segment = segment; self.content = content
    }
}
public enum HistoryAdmission: Equatable { case accepted, ignored, rejected }
/// Bounded, capture-ordered history owned by one serial executor.
public final class HistoryBuffer {
    private struct Record {
        var latest: MetricSample
        var staleRecorded = false
        var segment: UInt64 = 0
        var entries: [HistoryObservation] = []

        mutating func gap(_ reason: HistoryGap, at: Double) {
            segment += 1
            entries.append(.init(at: at, segment: segment, content: .gap(reason)))
        }
        mutating func trim() {
            if entries.count > 300 { entries.removeFirst(entries.count - 300) }
        }
    }
    private let catalog: MetricCatalog
    private var records: [MetricID: Record] = [:]
    private var watermark: Double?
    private var lastPruned: Double?
    private var wakeEpoch: UInt64?
    private var wakeBoundary: Double?

    public init(catalog: MetricCatalog = .standard) { self.catalog = catalog }

    private func validTime(_ now: Double) -> Bool {
        now.isFinite && now >= 0 && (watermark.map { now >= $0 } ?? true)
    }
    /// Same-time deliveries share pruning; no new entry can already be expired.
    private func advance(_ now: Double) {
        watermark = now
        guard lastPruned != now else { return }
        lastPruned = now
        let cutoff = now - 300
        for id in Array(records.keys) {
            guard var record = records[id] else { continue }
            let expired = record.entries.prefix { $0.at < cutoff }.count
            if expired > 0 { record.entries.removeFirst(expired) }
            if record.entries.isEmpty { records.removeValue(forKey: id) }
            else if expired > 0 { records[id] = record }
        }
    }

    @discardableResult public func append(_ sample: MetricSample, now: Double,
                                         effectiveInterval: Double) -> HistoryAdmission {
        guard validTime(now), effectiveInterval.isFinite, effectiveInterval > 0,
              catalog.resolve(sample.id.rawValue) == sample.id else { return .rejected }
        advance(now)
        guard sample.capturedAt <= now, sample.capturedAt >= now - 300,
              wakeBoundary.map({ sample.capturedAt >= $0 }) ?? true else { return .rejected }
        var record: Record
        if let existing = records[sample.id] {
            record = existing
            guard sample.unit == record.latest.unit else { return .rejected }
        } else {
            guard records.count < 128 else { return .rejected }
            if case .stale = sample.state { return .rejected }
            record = Record(latest: sample)
        }

        if case .stale = sample.state {
            // A stale projection annotates the latest accepted value only.
            guard case .available = record.latest.state,
                  sample == record.latest.markingStale() else { return .rejected }
            if record.staleRecorded { return .ignored }
            record.staleRecorded = true
            record.gap(.stale, at: now)
        } else {
            if !record.entries.isEmpty {
                if sample == record.latest { return .ignored }
                guard sample.capturedAt > record.latest.capturedAt,
                      sample.capturedAt >= record.entries.last!.at else { return .rejected }
                // A prior stale/sleep/state gap already separates the segment.
                // Divide first so a huge finite interval cannot overflow.
                if case .value = record.entries.last!.content,
                   (sample.capturedAt - record.latest.capturedAt) / 2 > effectiveInterval {
                    record.gap(.missing, at: record.latest.capturedAt + effectiveInterval * 2)
                }
            }
            record.latest = sample
            record.staleRecorded = false
            switch sample.state {
            case .available:
                record.entries.append(.init(at: sample.capturedAt, segment: record.segment, content: .value(sample)))
            case .measuring: record.gap(.measuring, at: sample.capturedAt)
            case .unavailable(let reason): record.gap(.unavailable(reason), at: sample.capturedAt)
            case .stale: preconditionFailure("Stale handled above")
            }
        }
        record.trim()
        records[sample.id] = record
        return .accepted
    }
    @discardableResult public func wake(epoch: UInt64, at: Double) -> HistoryAdmission {
        guard validTime(at) else { return .rejected }
        if let wakeEpoch, epoch <= wakeEpoch { return .ignored }
        advance(at)
        wakeEpoch = epoch
        wakeBoundary = at
        for id in Array(records.keys) {
            guard var record = records[id] else { continue }
            record.gap(.sleep, at: at)
            record.trim()
            records[id] = record
        }
        return .accepted
    }
    public func prune(now: Double) {
        guard validTime(now) else { return }
        advance(now)
    }
    public func observations(for id: MetricID, window: HistoryWindow, now: Double) -> [HistoryObservation] {
        guard validTime(now) else { return [] }
        advance(now)
        let cutoff = now - (window == .oneMinute ? 60 : 300)
        return records[id]?.entries.filter { $0.at >= cutoff && $0.at <= now } ?? []
    }
    public var metricCount: Int { records.count }
    public var observationCount: Int { records.values.reduce(0) { $0 + $1.entries.count } }
}

import AppKit
import BatteryBarCore
import BatteryBarPlatform

/// Main-executor presentation consumer; runtime remains the only acquisition and history owner.
final class OverviewController {
    /// Where the Disk card's categories come from.
    /// 1.1.1 T1: categories partly measured by an earlier scan, in the card's order, and the oldest date.
    static func diskSource(_ breakdown: DiskBreakdown) -> OverviewDiskSource {
        var source = OverviewDiskSource(scope: breakdown.scope, date: breakdown.date, automatic: breakdown.automatic == true)
        let older = (breakdown.categories ?? []).filter { $0.since != nil }
        source.asOf = older.map(\.kind.name)
        source.asOfDate = older.compactMap(\.since).min()
        source.unmeasured = breakdown.unmeasured == true
        return source
    }
    /// The card shows a record's categories by their friendly names, never its
    /// folder names; a record from before categories has none.
    static func diskCategories(_ breakdown: DiskBreakdown?) -> [OverviewDiskCategory] {
        breakdown?.categories?.map { OverviewDiskCategory(name: $0.kind.name, bytes: $0.bytes) } ?? []
    }

    /// Passive inspection counts for verifying unit-only changes avoid ordinary projection/history paths.
    private(set) var renderPassCount = 0
    private(set) var graphUpdateCount = 0
    /// Times on the page (stale readings, the disk scan) are in the Mac's own time zone.
    let view: OverviewView
    private(set) var display = OverviewDisplay.unavailable
    private(set) var selectedWindow = HistoryWindow.oneMinute
    private let runtime: MenuMonitoringRuntime
    private let clock: () -> Double
    private let enqueue: (@escaping () -> Void) -> Void
    private let temperatureCommands: () -> (any TopbarCommands)?
    private var boundTemperatureCommands: (any TopbarCommands)?
    private var temperatureObserver: UInt64?
    private var temperatureBinding: UInt64 = 0
    private var temperatureRevision: UInt64?
    private var temperatureUnit = TemperatureUnit.celsius
    private var networkUnit = NetworkUnit.bytes
    private var byteUnits = ByteUnits()
    private var networkGraphBaseTitles = ["graph", "graph"]
    /// Issue #388: work queued for the next batch. A batch collects every delivery of one runtime
    /// delivery batch (a pulse, or attach's subscriptions and pull), is handed to the injected main
    /// queue once that ends, and is closed when the queue runs it; its frames are then applied in
    /// arrival order and the page renders once.
    private struct PendingWork {
        let readsReturnRefresh: Bool
        let work: () -> Void
    }
    private var pending: [PendingWork] = []
    /// The current batch has been handed to the main queue and not yet run.
    private var batchQueued = false
    /// Attach is still subscribing and pulling: its deliveries wait for the end of attach.
    private var attaching = false
    private var batchObserver: UInt64?
    /// What each graph last published, so a render caused by another category doesn't republish it.
    private struct GraphInputs: Equatable {
        let observations: [HistoryObservation]
        let window: HistoryWindow
    }
    private var graphInputs: [GraphInputs?] = Array(repeating: nil, count: 4)
    private var graphPublishedAt: [Double] = Array(repeating: 0, count: 4)
    /// Each graph's own label from its last update, before the controller's "CPU "/"Memory " prefix.
    private var graphBaseTitles = Array(repeating: "graph", count: 4)
    /// Sources of the graphs (cpu, memory, download, upload); the temperature graph left the Overview in
    /// Issue #491. A graph whose newest observation is older than twice its source's effective interval
    /// still follows the clock, at most every 5 s.
    private static let graphSources: [SourceID] = [.cpuFast, .memoryFast, .networkFast, .networkFast]
    private static let silentDriftInterval: Double = 5
    private final class TokenHolder { var token: UInt64? }
    private var tokens: [UInt64] = []
    private var attached = false
    private var generation: UInt64 = 0
    private var snapshots: [ModuleCategory: [MonitoringDelivery]] = [:]
    private var accepted: [SourceID: MonitoringDelivery] = [:]
    private var fallback: [SourceID: MonitoringDelivery] = [:]
    private var refreshTicket: UInt64?
    private var returnRefresh = ReturnRefreshState.idle
    private var categories: [UInt64: ModuleCategory] = [:]
    private var process: DetailSample?
    private var lastProcess: MonitoringDelivery?
    private var cpuGeneration: UInt64?
    private let graphs = (0..<4).map { _ in SparklineView(frame: .zero) }
    private let readSpecs: () -> DeviceSpecs
    /// The last whole disk scan's largest items, for the Disk card.
    private let readBreakdown: () -> DiskBreakdown?
    /// Read on the first showing only.
    private var specs: DeviceSpecs?
    /// The shared resolver's names, marks and icons for process rows (B7); nil shows raw names.
    private let identify: ((ProcessRecord) -> ProcessIdentity)?
    /// Identities of the shown process list by row key, asked once per list and kept for its re-renders.
    private var identities: [String: ProcessIdentity] = [:]
    private var identifiedList: DetailSample?

    init(runtime: MenuMonitoringRuntime, clock: @escaping () -> Double,
         deliverOnMain: @escaping (@escaping () -> Void) -> Void = { $0() },
         navigate: @escaping (WindowPage) -> Void = { _ in },
         temperatureCommands: @escaping () -> (any TopbarCommands)? = { nil },
         specs: @escaping () -> DeviceSpecs = { DeviceSpecs() },
         diskBreakdown: @escaping () -> DiskBreakdown? = { nil }, timeZone: TimeZone = .current,
         openActivityMonitor: @escaping () -> Bool = OverviewController.openSystemActivityMonitor,
         identify: ((ProcessRecord) -> ProcessIdentity)? = nil) {
        view = OverviewView(format: OverviewFormat(timeZone: timeZone))
        self.identify = identify
        self.runtime = runtime; self.clock = clock; enqueue = deliverOnMain
        readBreakdown = diskBreakdown
        readSpecs = specs
        self.temperatureCommands = temperatureCommands
        view.openActivityMonitor = { [weak self] in
            guard let self, self.attached else { return }
            self.view.showActivityMonitorFailure(!openActivityMonitor())
        }
        for (i, name) in ["cpu", "memory", "download", "upload"].enumerated() {
            graphs[i].setAccessibilityIdentifier("overview.sparkline.\(name)")
            graphs[i].strokeColor = [OverviewPalette.cpu, OverviewPalette.memory, OverviewPalette.network, OverviewPalette.network][i]
        }
        view.connect(graphs: graphs, navigate: navigate, select: { [weak self] in self?.selectWindow($0) })
        if let identify {
            view.identify = { [weak self] record in
                let key = record.groupKey ?? "process:" + record.rawExecutableName
                if let known = self?.identities[key] { return known }
                let identity = identify(record)
                self?.identities[key] = identity
                return identity
            }
        }
    }
    /// Called only by the user's action; tests inject their own opener.
    static func openSystemActivityMonitor() -> Bool {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app", isDirectory: true))
    }
    private var deliver: (@escaping (NSView) -> Void) -> Void = { _ in }
    func attach(deliver: @escaping (@escaping (NSView) -> Void) -> Void = { $0(NSView()) }) {
        guard !attached else { return }
        attached = true; generation &+= 1; self.deliver = deliver
        pending = []; batchQueued = false; graphInputs = Array(repeating: nil, count: graphs.count)
        showSpecs()
        let identity = generation
        // Everything attach delivers is one batch, rendered once when attach ends: synchronously,
        // inside the shell's attach hook, with the production main queue.
        attaching = true
        defer { attaching = false; closeBatchIfReady(identity: identity) }
        batchObserver = runtime.observeDeliveryBatchEnd { [weak self] in self?.closeBatchIfReady(identity: identity) }
        bindTemperature(identity: identity)
        for category in [ModuleCategory.cpu, .gpu, .ram, .disk, .network, .sensors, .battery] {
            guard attached, generation == identity else { break }
            let holder = TokenHolder()
            let token = runtime.subscribe(category: category, receiveInvalidations: true) { [weak self, holder] _ in
                self?.receiveRuntime(category: category, holder: holder, identity: identity)
            }
            holder.token = token
            guard attached, generation == identity else { if let token { runtime.unsubscribe(token) }; break }
            if let token {
                tokens.append(token); categories[token] = category
                // The CPU card's process list and the Network card's connection rows are read only while shown.
                if category == .cpu || category == .network { runtime.setMenuOpen(token, open: true) }
                receiveRuntime(category: category, holder: holder, identity: identity)
            }
        }
        guard attached, generation == identity else { return }
        let ticket = runtime.requestReturnRefresh(tokens) { [weak self] _ in
            self?.schedule(identity: identity, readsReturnRefresh: true) { [weak self] in self?.replaceCurrent() }
        }
        guard attached, generation == identity else {
            if let ticket { runtime.cancelReturnRefresh(ticket) }
            return
        }
        refreshTicket = ticket
        schedule(identity: identity, readsReturnRefresh: true) { [weak self] in self?.replaceCurrent() }
    }
    func detach() {
        guard attached else { return }
        attached = false; generation &+= 1
        view.showActivityMonitorFailure(false)
        temperatureBinding &+= 1
        if let temperatureObserver { boundTemperatureCommands?.removeObserver(temperatureObserver) }
        temperatureObserver = nil; boundTemperatureCommands = nil; temperatureRevision = nil
        if let refreshTicket { runtime.cancelReturnRefresh(refreshTicket) }
        refreshTicket = nil; returnRefresh = .idle
        if let batchObserver { runtime.removeDeliveryBatchObserver(batchObserver) }
        batchObserver = nil
        let old = tokens; tokens = []; categories = [:]; fallback = [:]
        snapshots = [:]; accepted = [:]; process = nil; lastProcess = nil; cpuGeneration = nil
        old.forEach(runtime.unsubscribe)
        pending = []; batchQueued = false; graphInputs = Array(repeating: nil, count: graphs.count)
        display = .unavailable
        let now = clock()
        view.performBatch {
            view.apply(display, temperatureUnit: temperatureUnit, networkUnit: networkUnit, byteUnits: byteUnits); updateGraphs(now: now)
        }
        deliver = { _ in }
    }
    private func bindTemperature(identity: UInt64) {
        temperatureBinding &+= 1
        let binding = temperatureBinding
        guard let commands = temperatureCommands() else {
            temperatureUnit = .celsius
            networkUnit = .bytes
            byteUnits = ByteUnits()
            view.apply(display, temperatureUnit: temperatureUnit, networkUnit: networkUnit, byteUnits: byteUnits)
            updateNetworkGraphTitles()
            return
        }
        boundTemperatureCommands = commands
        var initial = true
        let returned = commands.observe { [weak self] token, snapshot in
            guard let self, self.attached, self.generation == identity, self.temperatureBinding == binding,
                  self.temperatureObserver == nil || self.temperatureObserver == token,
                  self.temperatureRevision.map({ snapshot.revision > $0 }) ?? true else { return }
            self.temperatureObserver = token
            self.temperatureRevision = snapshot.revision
            if initial {
                self.temperatureUnit = snapshot.temperatureUnit
                self.networkUnit = snapshot.networkUnit
                self.byteUnits = snapshot.byteUnits
                self.view.apply(self.display, temperatureUnit: self.temperatureUnit, networkUnit: self.networkUnit, byteUnits: self.byteUnits)
                self.updateNetworkGraphTitles()
                return
            }
            // Unit delivery passes both queues without entering ordinary projection.
            self.enqueue { [weak self] in
                guard let self, self.attached, self.generation == identity,
                      self.temperatureBinding == binding, self.temperatureObserver == token,
                      self.temperatureRevision == snapshot.revision else { return }
                self.deliver { [weak self] _ in
                    guard let self, self.attached, self.generation == identity,
                          self.temperatureBinding == binding, self.temperatureObserver == token,
                          self.temperatureRevision == snapshot.revision else { return }
                    let temperatureChanged = self.temperatureUnit != snapshot.temperatureUnit
                    let networkChanged = self.networkUnit != snapshot.networkUnit
                    let sizesChanged = self.byteUnits != snapshot.byteUnits
                    guard temperatureChanged || networkChanged || sizesChanged else { return }
                    self.temperatureUnit = snapshot.temperatureUnit
                    self.networkUnit = snapshot.networkUnit
                    self.byteUnits = snapshot.byteUnits
                    self.view.apply(self.display, temperatureUnit: self.temperatureUnit, networkUnit: self.networkUnit, byteUnits: self.byteUnits)
                    if networkChanged { self.updateNetworkGraphTitles() }
                }
            }
        }
        initial = false
        if attached, generation == identity, temperatureBinding == binding { temperatureObserver = returned }
        else if let returned { commands.removeObserver(returned) }
    }
    /// Replaces selected-unit prefixes without touching graph observations or geometry.
    private func updateNetworkGraphTitles() {
        for (offset, title) in ["Download", "Upload"].enumerated() {
            graphs[offset + 2].setAccessibilityLabel("\(title) \(networkUnit.spokenName) " + networkGraphBaseTitles[offset])
        }
    }
    /// Adds `work` to the current batch. While attach or the runtime's delivery batch is still running
    /// more frames can join, so the batch is handed to the main queue only once both have ended.
    private func schedule(identity: UInt64, readsReturnRefresh: Bool, _ work: @escaping () -> Void) {
        guard attached, generation == identity else { return }
        pending.append(PendingWork(readsReturnRefresh: readsReturnRefresh, work: work))
        closeBatchIfReady(identity: identity)
    }
    /// Hands the pending batch to the injected main queue, once. Items arriving before the queue runs
    /// it still join it. When it runs, the batch closes, and after both delivery guards pass the
    /// retained frames and the return-refresh state are read once, every item is applied in arrival
    /// order, and the page renders once.
    private func closeBatchIfReady(identity: UInt64) {
        guard attached, generation == identity, !pending.isEmpty, !batchQueued,
              !attaching, !runtime.isDeliveringBatch else { return }
        batchQueued = true
        enqueue { [weak self] in
            guard let self, self.attached, self.generation == identity else { return }
            self.batchQueued = false
            let batch = self.pending
            self.pending = []
            guard !batch.isEmpty else { return }
            self.deliver { [weak self] _ in
                guard let self, self.attached, self.generation == identity else { return }
                // Read only after both asynchronous delivery guards have passed.
                self.pullRetained()
                let retained = self.fallback
                if batch.contains(where: \.readsReturnRefresh) {
                    self.returnRefresh = self.refreshTicket.map(self.runtime.returnRefreshState) ?? .idle
                }
                for item in batch {
                    // Each item sees the retained frames as just read, as when each rendered alone.
                    self.fallback = retained
                    item.work()
                }
                self.render()
            }
        }
    }
    private func receiveRuntime(category: ModuleCategory, holder: TokenHolder, identity: UInt64) {
        guard attached, generation == identity, holder.token != nil else { return }
        schedule(identity: identity, readsReturnRefresh: true) { [weak self, holder] in
            guard let self, let token = holder.token else { return }
            self.replace(category: category, frames: self.runtime.frames(for: token))
        }
    }
    private func pullRetained() {
        fallback = Dictionary(uniqueKeysWithValues: tokens.flatMap { runtime.retainedFrames(for: $0) }.map { ($0.source, $0) })
    }
    private func replaceCurrent() {
        for token in tokens {
            if let category = categories[token] { replace(category: category, frames: runtime.frames(for: token)) }
        }
    }
    func receive(category: ModuleCategory, frames: [MonitoringDelivery]) {
        guard attached else { return }
        schedule(identity: generation, readsReturnRefresh: false) { [weak self] in
            self?.replace(category: category, frames: frames)
        }
    }
    private func replace(category: ModuleCategory, frames: [MonitoringDelivery]) {
        let now = clock()
        let members: [SourceID]
        switch category {
        case .cpu: members = [.cpuFast, .processDetail]
        case .gpu: members = [.gpuFast]
        case .ram: members = [.memoryFast]
        case .disk: members = [.diskFast, .diskCapacity]
        case .network: members = [.networkFast, .networkDetail]
        case .sensors: members = [.sensors]
        case .battery: members = [.batteryCharge, .batteryHealth]
        }
        var rejected: Set<SourceID> = []
        let valid = frames.filter { candidate in
            guard members.contains(candidate.source) else { return false }
            guard frames.filter({ $0.source == candidate.source }).count == 1, now.isFinite, now >= 0 else { return false }
            let at = candidate.samples.first?.capturedAt ?? candidate.details.first?.capturedAt ?? .infinity
            guard at.isFinite, at >= 0, at <= now else { return false }
            if let old = accepted[candidate.source] {
                let oldAt = old.samples.first?.capturedAt ?? old.details.first?.capturedAt ?? 0
                let retainingMeasurement = fallback[candidate.source] != nil && (
                    old.samples.contains { if case .measuring = $0.state { return true }; return false }
                    || old.details.contains { if case .measuring = $0.state { return true }; return false })
                let sameReceipt = candidate.generation == old.generation && candidate.acquisitionID == old.acquisitionID
                guard (candidate.generation, candidate.acquisitionID) >= (old.generation, old.acquisitionID),
                      candidate.generation != old.generation || at >= oldAt,
                      !retainingMeasurement || !sameReceipt || candidate == old else {
                    // The cursor remains genuine while an older return value is
                    // visible. A rejected replay cannot blank that valid fallback.
                    if retainingMeasurement { rejected.insert(candidate.source) }
                    return false
                }
            }
            return true
        }
        snapshots[category] = valid + rejected.compactMap { accepted[$0] }
        for member in members where !frames.contains(where: { $0.source == member }) {
            accepted.removeValue(forKey: member); fallback.removeValue(forKey: member)
        }
        for frame in valid { accepted[frame.source] = frame }
        if category == .cpu {
            let cpu = valid.first { $0.source == .cpuFast }
            let changed = cpuGeneration != nil && cpu?.generation != cpuGeneration
            cpuGeneration = cpu?.generation
            let frame = valid.first { $0.source == .processDetail }
            let fresh = frame.map { next in lastProcess.map { $0.generation != next.generation || $0.acquisitionID != next.acquisitionID } ?? true } ?? false
            let projection = frame?.details.first { $0.kind == .processes }
            if changed { process = nil }
            else if fresh { process = projection }
            else if projection != process { process = nil }
            if frame == nil { process = nil }
            if let frame { lastProcess = frame }
        }
    }
    private func source(_ category: ModuleCategory, _ source: SourceID) -> MonitoringDelivery? {
        snapshots[category]?.first { $0.source == source }
    }
    private func sample(_ category: ModuleCategory, _ sourceID: SourceID, _ metric: String) -> MetricSample? {
        let actual = source(category, sourceID)?.samples.first { $0.id.rawValue == metric }
        if let actual, case .measuring = actual.state,
           let retained = fallback[sourceID]?.samples.first(where: { $0.id == actual.id }) { return retained }
        return actual
    }
    private func scalar(_ category: ModuleCategory, _ sourceID: SourceID, _ metric: String, _ unit: MetricUnit) -> OverviewReading {
        let reading = OverviewReading(sample: sample(category, sourceID, metric), expecting: unit)
        if case .value = reading, OverviewFormat().validValue(reading, unit: unit) == nil { return .unavailable(.failed) }
        return reading
    }
    private func detail(_ category: ModuleCategory, _ sourceID: SourceID, _ kind: DetailKind) -> DetailSample? {
        let actual = source(category, sourceID)?.details.first { $0.kind == kind && $0.completeness == .complete }
        if let actual, case .measuring = actual.state,
           let retained = fallback[sourceID]?.details.first(where: { $0.kind == kind && $0.completeness == .complete }) { return retained }
        return actual
    }
    private func payload(_ sample: DetailSample?) -> (ModuleDetail, Bool)? {
        guard let sample else { return nil }
        switch sample.state { case .available(let p): return (p, false); case .stale(let p): return (p, true); default: return nil }
    }
    private func render() {
        renderPassCount += 1
        let now = clock()
        let cpu = scalar(.cpu, .cpuFast, "cpu.usage", .percent)
        let gpu = scalar(.gpu, .gpuFast, "gpu.usage", .percent)
        let used = sample(.ram, .memoryFast, "memory.used")
        let total = sample(.ram, .memoryFast, "memory.total")
        let memory = ratio(used, total)
        let temp = scalar(.sensors, .sensors, "sensors.temperature", .celsius)
        let fan = scalar(.sensors, .sensors, "sensors.fan-speed", .count)
        let download = scalar(.network, .networkFast, "network.download-rate", .bytesPerSecond)
        let upload = scalar(.network, .networkFast, "network.upload-rate", .bytesPerSecond)
        var presence = BatteryPresence.unknown
        if let (p, _) = payload(detail(.battery, .batteryCharge, .batteryCharge)), case .batteryCharge(let b) = p { presence = b.presence }
        let noBattery = OverviewReading.unavailable(.noBattery)
        let charge = presence == .absent ? noBattery : scalar(.battery, .batteryCharge, "battery.charge", .percent)
        let health = presence == .absent ? noBattery : scalar(.battery, .batteryHealth, "battery.health", .percent)
        let cycles = presence == .absent ? noBattery : scalar(.battery, .batteryHealth, "battery.cycles", .count)
        var capacity = OverviewTextReading.unavailable(.missingSource), capacitySource: CapacitySource?
        if presence == .absent { capacity = .unavailable(.noBattery) }
        else if let healthDetail = detail(.battery, .batteryHealth, .batteryHealth) {
            switch healthDetail.state {
            case .measuring: capacity = .measuring
            case .unavailable(let reason): capacity = .unavailable(reason)
            default:
                if let (p, stale) = payload(healthDetail), case .batteryHealth(let value) = p,
                   value.presence == .present, let text = value.capacityEstimateText {
                    if !text.isEmpty {
                        capacity = .value(text, displayTime: healthDetail.displayTime, isStale: stale)
                        capacitySource = value.capacitySource
                    }
                }
            }
        }
        var batteryTemp = OverviewReading.unavailable(.missingSource)
        let sensorDetail = detail(.sensors, .sensors, .sensors)
        if presence == .present, let sensorDetail {
            switch sensorDetail.state {
            case .measuring: batteryTemp = .measuring
            case .unavailable(let reason): batteryTemp = .unavailable(reason)
            default:
                if let (p, stale) = payload(sensorDetail), case .sensors(let s) = p,
                   s.hidCapability == .available, let number = s.battery {
                    batteryTemp = .value(number.value, displayTime: sensorDetail.displayTime, isStale: stale)
                }
            }
        }
        // Issue #491: no fan listed and no speed read is a Mac without a fan. A speed that was read is
        // always shown, so a sensors list that misses a fan never hides a real number. The fan list comes
        // from the SMC, so a partly read list (an unreadable HID name) still counts.
        var fanless = false
        let fanList = sensorDetail ?? source(.sensors, .sensors)?.details.first { $0.kind == .sensors }
        if case .value = fan {} else if let (p, _) = payload(fanList), case .sensors(let s) = p { fanless = s.fans.isEmpty }
        var disk = OverviewDiskReading.unavailable(.missingSource)
        if let d = detail(.disk, .diskCapacity, .diskCapacity) {
            switch d.state {
            case .measuring: disk = .measuring
            case .unavailable(let r): disk = .unavailable(r)
            default:
                if let (p, stale) = payload(d), case .diskCapacity(let value) = p {
                    let scanned = readBreakdown()
                    disk = .capacity(used: value.used, total: value.total, free: value.free, displayTime: d.displayTime, isStale: stale,
                                     categories: Self.diskCategories(scanned),
                                     source: scanned.map(Self.diskSource))
                }
            }
        }
        let connection = connection()
        let readings = [cpu, gpu, memory, temp, fan, download, upload, charge, health, cycles, batteryTemp]
        var live = false, stale = false, measuring = false
        for reading in readings { switch reading { case .value(_, _, let s): live = true; stale = stale || s; case .measuring: measuring = true; default: break } }
        switch capacity { case .value(_, _, let s): live = true; stale = stale || s; case .measuring: measuring = true; default: break }
        switch disk { case .capacity(_, _, _, _, let s, _, _): live = true; stale = stale || s; case .measuring: measuring = true; default: break }
        if case .connected(_, _, _, _, let s) = connection { live = true; stale = stale || s }
        display = OverviewDisplay(liveStatus: stale ? .stale : measuring ? .measuring : live ? .live : .notLive,
            cpu: cpu, gpu: gpu, memory: memory, temperature: temp, fanRPM: fan, download: download, upload: upload,
            batteryCharge: charge, batteryHealth: health, batteryCycles: cycles, batteryTemperature: batteryTemp,
            disk: disk, batteryMaximumCapacity: capacity, batteryCapacitySource: capacitySource, returnRefresh: returnRefresh, connection: connection, fanless: fanless)
        view.performBatch {
            view.apply(display, temperatureUnit: temperatureUnit, networkUnit: networkUnit, byteUnits: byteUnits); updateGraphs(now: now)
        }
    }
    /// The Network card's rows from the connection detail. A read whose interface name macOS
    /// could not give is still a connection; only the name is then missing. The runtime keeps no
    /// connection reading across hiding, so a page subscribed to Network waits for its first read.
    private func connection() -> OverviewConnection {
        guard let reading = source(.network, .networkDetail)?.details.first(where: { $0.kind == .networkInterface }) else {
            return categories.values.contains(.network) ? .measuring : .unavailable(.missingSource)
        }
        switch reading.state {
        case .measuring: return .measuring
        case .unavailable(let reason): return .unavailable(reason)
        default: break
        }
        guard let (p, stale) = payload(reading), case .networkInterface(let detail) = p else { return .unavailable(.failed) }
        func text(_ value: String?) -> String? { value.map(Fmt.sanitized).flatMap { $0.isEmpty ? nil : $0 } }
        guard text(detail.bsdName) != nil else { return .notConnected }
        return .connected(kind: detail.kind, name: text(detail.displayName), localIP: text(detail.ipv4),
                          router: text(detail.router), isStale: stale)
    }
    private func showSpecs() {
        if specs == nil { specs = readSpecs() }
        if let specs { view.applySpecs(specs) }
    }
    private func ratio(_ used: MetricSample?, _ total: MetricSample?) -> OverviewReading {
        guard let used, let total, used.unit == .bytes, total.unit == .bytes, used.capturedAt == total.capturedAt else { return .unavailable(.missingSource) }
        switch (used.state, total.state) {
        case (.unavailable(let r), _), (_, .unavailable(let r)): return .unavailable(r)
        case (.measuring, _), (_, .measuring): return .measuring
        default: break
        }
        func value(_ sample: MetricSample) -> (Double, Bool)? {
            switch sample.state { case .available(let n): return (n.value, false); case .stale(let n): return (n.value, true); default: return nil }
        }
        guard let u = value(used), let t = value(total), t.0 > 0, u.0 >= 0, u.0 <= t.0 else { return .unavailable(.failed) }
        return .value(u.0 / t.0 * 100, displayTime: used.displayTime, isStale: u.1 || t.1)
    }
    func selectWindow(_ window: HistoryWindow) {
        selectedWindow = window; view.setWindow(window)
        if attached { render() }
    }
    private func updateGraphs(now: Double) {
        graphUpdateCount += 1
        func history(_ name: String) -> [HistoryObservation] {
            guard now.isFinite, now >= 0, let id = MetricCatalog.standard.resolve(name) else { return [] }
            return runtime.history.observations(for: id, window: selectedWindow, now: now)
        }
        var processes: ProcessDetail?
        if attached, case .value(_, _, false) = display.cpu, let p = process,
           p.completeness == .complete, now >= p.capturedAt,
           // Two read intervals, as the runtime's own staleness rule: the next list may arrive a little late.
           now - p.capturedAt <= 2 * runtime.effectiveInterval(.processDetail),
           case .available(.processes(let detail)) = p.state {
            func sanitized(_ records: [ProcessRecord]) -> [ProcessRecord] {
                records.compactMap { record in
                    let name = record.rawExecutableName.components(separatedBy: .whitespacesAndNewlines.union(.controlCharacters)).filter { !$0.isEmpty }.joined(separator: " ")
                    return name.isEmpty ? nil : ProcessRecord(rawExecutableName: name, cpuPercent: record.cpuPercent, rssBytes: record.rssBytes,
                                                              pid: record.pid, groupKey: record.groupKey, kind: record.kind,
                                                              processCount: record.processCount)
                }
            }
            processes = ProcessDetail(records: sanitized(detail.records), memoryRecords: sanitized(detail.memoryRecords))
            if p != identifiedList { identities = [:]; identifiedList = p }
        } else { process = nil }
        view.setCPUProcesses(processes)
        // Memory uses its own current frame, never the process timestamp or a
        // retained pre-refresh detail. The runtime marks its receipt stale.
        var memoryDetail: MemoryDetail?
        if attached, let detail = source(.ram, .memoryFast)?.details.first(where: { $0.kind == .memory }),
           detail.completeness == .complete, detail.capturedAt <= now,
           case .available(.memory(let memory)) = detail.state { memoryDetail = memory }
        view.setMemoryDetails(memoryDetail, processes: processes)
        let used = history("memory.used"), total = history("memory.total")
        let times = Set(used.map(\.at) + total.map(\.at)).sorted()
        // The first observation at each time, as `first { $0.at == at }` found it.
        let usedAt = Dictionary(used.map { ($0.at, $0) }, uniquingKeysWith: { first, _ in first })
        let totalAt = Dictionary(total.map { ($0.at, $0) }, uniquingKeysWith: { first, _ in first })
        var memory: [HistoryObservation] = [], segment: UInt64 = 0
        var pair: (UInt64, UInt64)?
        for at in times {
            let u = usedAt[at], t = totalAt[at]
            if let u, let t, case .value(let us) = u.content, case .value(let ts) = t.content,
               case .value(let n, let date, false) = ratio(us, ts), let finite = FiniteNumber(n),
               let sample = MetricSample(id: MetricCatalog.standard.resolve("memory.used")!, unit: .percent, state: .available(finite), capturedAt: at, displayTime: date) {
                if let previous = pair, previous.0 != u.segment || previous.1 != t.segment { segment &+= 1 }
                pair = (u.segment, t.segment)
                memory.append(.init(at: at, segment: segment, content: .value(sample)))
            } else { segment &+= 1; pair = nil; memory.append(.init(at: at, segment: segment, content: .gap(.missing))) }
        }
        let histories = [history("cpu.usage"), memory, history("network.download-rate"), history("network.upload-rate")]
        for i in graphs.indices {
            // Publish only on this graph's own new inputs; a silent graph still follows the clock
            // at a bounded rate, so its line keeps sliding while other categories render.
            let inputs = GraphInputs(observations: histories[i], window: selectedWindow)
            let interval = runtime.effectiveInterval(Self.graphSources[i])
            let silent = histories[i].last.map { now - $0.at > 2 * interval } ?? false
            let elapsed = now - graphPublishedAt[i]
            let drifts = silent && (elapsed >= Self.silentDriftInterval || elapsed < 0)
            if inputs != graphInputs[i] || drifts {
                graphs[i].update(observations: histories[i], window: selectedWindow, now: now)
                graphInputs[i] = inputs
                graphPublishedAt[i] = now
                graphBaseTitles[i] = graphs[i].accessibilityLabel() ?? "graph"
                let title = ["CPU", "Memory", "Download", "Upload"][i]
                if i == 2 || i == 3 {
                    networkGraphBaseTitles[i - 2] = graphBaseTitles[i]
                    updateNetworkGraphTitles()
                } else {
                    graphs[i].setAccessibilityLabel(title + " " + graphBaseTitles[i])
                }
            }
            graphs[i].setAccessibilityHelp(i == 1 ? "Memory process ranking unavailable: no supported source" : i == 0 ? (processes.map { "Top processes: " + $0.records.map(\.rawExecutableName).joined(separator: ", ") } ?? "CPU process ranking unavailable") : nil)
        }
    }
}

import Foundation
import Darwin

struct HealthReportDurability {
    enum Result { case unchanged, durable, uncertain }
    var setMode: (Int32,mode_t) -> Bool
    var sync: (Int32) -> Bool
    func prepare(file:Int32,previousMode:mode_t?)->Bool { setMode(file,(previousMode ?? 0o644) & 0o777) && sync(file) }
    func replace(directory:Int32,rename:()->Bool)->Result {
        guard rename() else{return .unchanged};return sync(directory) ? .durable:.uncertain
    }
    static var live:Self { .init(setMode:{fchmod($0,$1)==0},sync:{fsync($0)==0}) }
}
struct HealthReportStagedWrite {
    var commit: () -> Bool
    var discard: () -> Void
    var durabilityUncertain: () -> Bool = { false }
}
final class HealthReportWritePermit {
    private let lock = NSLock(); private var valid = true
    func cancel() { lock.lock(); valid = false; lock.unlock() }
    var allowed:Bool { lock.lock(); defer{lock.unlock()};return valid }
}
struct HealthReportEnvironment {
    var capture: () -> HealthReportSnapshot
    var render: (HealthReportPreview) throws -> Data
    var prepareWrite: (Data, URL, @escaping (HealthReportStagedWrite?) -> Void) -> Void
    var resolve: (HealthReportStagedWrite, HealthReportWritePermit, @escaping (Bool) -> Void) -> Void = { staged,permit,done in
        guard permit.allowed else { staged.discard();done(false);return }
        let result=staged.commit();if !result{staged.discard()};done(result)
    }
}
final class HealthReportController {
    typealias Chooser = (@escaping (URL?) -> Void) -> (() -> Void)
    private(set) var preview: HealthReportPreview?
    private(set) var data: Data?
    private(set) var sections = Set(HealthReportSection.allCases.filter { $0 != .speed })
    private(set) var message = "Preview the selected sections before saving."
    private var choosing: UUID?, writing: UUID?, generation = UUID()
    private var cancelChooser: (() -> Void)?
    private var returnOutcome: String?
    private var attached = false
    private var writePermit: HealthReportWritePermit?
    private var waiters: [() -> Void] = []
    var busy: Bool { choosing != nil || writing != nil }
    var canSave: Bool { !busy && data != nil && !sections.isEmpty }
    var onChange: () -> Void = {}
    private let environment: HealthReportEnvironment
    init(environment: HealthReportEnvironment) { self.environment=environment }
    func open() {
        attached = true
        if preview == nil { refresh() }
        if !busy,let outcome=returnOutcome {returnOutcome=nil;message=outcome;onChange()}
    }
    func refresh() {
        guard !busy else { return }
        preview = .init(snapshot: environment.capture(), sections: sections); render()
    }
    func select(_ section: HealthReportSection, included: Bool) {
        guard !busy, let preview else { return }
        if included { sections.insert(section) } else { sections.remove(section) }
        self.preview = .init(snapshot: preview.snapshot, sections: sections); render()
    }
    private func render() {
        data = nil
        if let preview, !sections.isEmpty {
            do {
                let bytes = try environment.render(preview)
                guard !bytes.isEmpty, bytes.count <= 5 * 1024 * 1024 else { throw HealthReportPDF.Failure.tooLarge }
                data = bytes; message = "Preview ready. Save exports these exact readings."
            } catch { message = "Could not create a report within the page and size limits." }
        } else { message = "Choose at least one section." }
        onChange()
    }
    func save(choose: Chooser) {
        guard canSave, let data else { return }
        returnOutcome = nil
        let token = UUID(), session = generation
        choosing = token; onChange()
        let cancel = choose { [weak self] destination in
            guard let self, choosing == token, generation == session else { return }
            choosing = nil; cancelChooser = nil
            guard let destination else { deliver("Save cancelled."); return }
            let permit=HealthReportWritePermit(); writePermit=permit
            writing = token; message = "Saving…"; onChange()
            environment.prepareWrite(data, destination) { [self] staged in
                guard self.writing == token else { return } // Environment completes exactly once.
                if self.generation != session { permit.cancel() }
                guard let staged else {
                    self.writing=nil;self.writePermit=nil
                    self.deliver(!permit.allowed ? "Save cancelled." : "Could not prepare the report destination.");return
                }
                self.environment.resolve(staged,permit) { [self] saved in
                    guard self.writing == token else{return}
                    self.writing=nil;self.writePermit=nil
                    if saved { self.deliver(staged.durabilityUncertain() ? "Saved, but disk durability could not be confirmed." : "Saved the preview as PDF.") }
                    else { self.deliver(permit.allowed ? "Could not save the report. The destination was left unchanged." : "Save cancelled.") }
                }
            }
        }
        // A synthetic/native chooser is allowed to complete synchronously.
        if choosing == token { cancelChooser = cancel }
    }
    /// An outcome is shown once: now when the page is attached, else on the next return.
    private func deliver(_ outcome: String) {
        message = outcome; returnOutcome = attached ? nil : outcome; finish()
    }
    func close() { attached = false; cancelWork() }
    private func cancelWork() {
        if choosing != nil {returnOutcome="Save cancelled."}; writePermit?.cancel()
        generation = UUID(); choosing = nil
        let cancel = cancelChooser; cancelChooser = nil; cancel?()
        preview = nil; data = nil
        message = writing != nil ? "Waiting for the save outcome…" : (returnOutcome ?? "Preview the selected sections before saving."); finish()
    }
    func whenIdle(_ completion: @escaping () -> Void) { if busy { waiters.append(completion) } else { completion() } }
    private func finish() {
        if !busy { let callbacks = waiters; waiters = []; callbacks.forEach { $0() } }
        onChange()
    }
    static func live(capture: @escaping () -> HealthReportSnapshot) -> HealthReportController {
        let queue = DispatchQueue(label: "Haris report destination", qos: .utility)
        return .init(environment: .init(capture: capture, render: { try HealthReportPDF.render($0) }, prepareWrite: { data, url, done in
            queue.async {
                let staged = prepare(data: data, destination: url)
                DispatchQueue.main.async { done(staged) }
            }
        }, resolve: { staged,permit,done in
            queue.async {
                let saved = permit.allowed && staged.commit()
                if !saved { staged.discard() }
                DispatchQueue.main.async { done(saved) }
            }
        }))
    }
    /// Writes only an owned exclusive sibling, then atomically renames through a held
    /// directory descriptor. No path/owner data is read into the report or logged.
    static func prepare(data: Data, destination: URL, durability:HealthReportDurability = .live) -> HealthReportStagedWrite? {
        guard destination.isFileURL, !data.isEmpty, data.count <= 5 * 1024 * 1024 else { return nil }
        let name = destination.lastPathComponent
        guard !name.isEmpty, name != ".", name != ".." else { return nil }
        // Foundation may abbreviate /private/var as /var, which is a symlink.
        // Resolve the explicitly chosen parent once, then walk and hold its actual
        // directory without following later substitutions.
        guard let resolvedParent = realpath(destination.deletingLastPathComponent().path, nil) else { return nil }
        let parent = String(cString: resolvedParent); free(resolvedParent)
        var directory = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { return nil }
        for component in parent.split(separator: "/") {
            let part = String(component)
            guard part != ".", part != ".." else { Darwin.close(directory); return nil }
            let next = openat(directory, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            Darwin.close(directory); directory = next
            if directory < 0 { return nil }
        }
        let temporary = ".haris-report-" + UUID().uuidString + ".tmp"
        let file = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { Darwin.close(directory); return nil }
        var original = stat(), identity = stat()
        let existed = fstatat(directory, name, &original, AT_SYMLINK_NOFOLLOW) == 0
        let destinationValid = existed ? (original.st_mode & S_IFMT) == S_IFREG : errno == ENOENT
        var success = destinationValid && fstat(file, &identity) == 0
        if success {
            success = data.withUnsafeBytes { buffer in
                guard let start = buffer.baseAddress else { return false }; var offset = 0
                while offset < buffer.count {
                    let count = Darwin.write(file, start.advanced(by: offset), buffer.count - offset)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { return false }; offset += count
                }
                return durability.prepare(file:file,previousMode:existed ? original.st_mode : nil)
            }
        }
        if Darwin.close(file) != 0 { success = false }
        guard success else { unlinkat(directory, temporary, 0); Darwin.close(directory); return nil }
        // The serial report worker resolves a staged capability exactly once.
        var resolved = false, durabilityUncertain = false
        func ownsTemporary() -> Bool {
            var current = stat()
            return fstatat(directory, temporary, &current, AT_SYMLINK_NOFOLLOW) == 0 && current.st_dev == identity.st_dev && current.st_ino == identity.st_ino
        }
        func discard() {
            guard !resolved else { return }; resolved = true
            if ownsTemporary() { unlinkat(directory, temporary, 0) }; Darwin.close(directory)
        }
        return .init(commit: {
            guard !resolved, ownsTemporary() else { return false }
            var current = stat(); let existsNow = fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0
            guard existed == existsNow,
                  existsNow ? (current.st_dev == original.st_dev && current.st_ino == original.st_ino && current.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec && current.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec) : errno == ENOENT else { return false }
            let result = durability.replace(directory:directory) { renameat(directory,temporary,directory,name) == 0 }
            guard result != .unchanged else{return false}
            durabilityUncertain = result == .uncertain
            resolved = true; Darwin.close(directory); return true
        }, discard: discard, durabilityUncertain: { durabilityUncertain })
    }
}

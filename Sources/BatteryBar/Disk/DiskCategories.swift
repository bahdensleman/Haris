import Foundation
import DiskScanCore

/// What a part of the disk is used for, in words an ordinary user understands
/// (B8, Issue #496). Raw values are written to disk and never change.
enum DiskCategoryKind: String, Codable, CaseIterable, Equatable {
    case applications, documents, photosAndMedia, developer, cloudFiles, appData, system, otherUsers, trash

    /// The only user-visible word for a kind.
    var name: String {
        switch self {
        case .applications: return "Applications"
        case .documents: return "Documents"
        case .photosAndMedia: return "Photos & Media"
        case .developer: return "Developer"
        case .cloudFiles: return "Cloud files"
        case .appData: return "App data & caches"
        case .system: return "macOS & system files"
        case .otherUsers: return "Other users"
        case .trash: return "Trash"
        }
    }
}

/// One kind's measured bytes in a finished scan.
struct DiskCategory: Codable, Equatable {
    let kind: DiskCategoryKind
    var bytes: UInt64
    /// The earliest date of a protected place's carried size inside it; nil when fully measured.
    var since: Date?

    /// Largest first; equal sizes by shown name.
    static func largestFirst(_ a: DiskCategory, _ b: DiskCategory) -> Bool {
        a.bytes != b.bytes ? a.bytes > b.bytes : a.kind.name < b.kind.name
    }
}

/// Where a scan starts, for the rule table.
enum DiskCategoryRoot: Equatable {
    /// The scan's root is Home.
    case home
    /// The scan's root is "/"; `home` is Home's path components below it.
    case startupDisk(home: [String])
}

/// Which folders count as which kind, by exact paths relative to the scan's root.
/// A folder a rule names counts whole; a folder above a rule is looked into, and
/// what it holds that no rule names takes its own kind, its parent's, or none.
enum DiskCategoryRules {
    /// Relative to Home.
    static let home: [String: DiskCategoryKind] = [
        "Applications": .applications,
        "Desktop": .documents, "Documents": .documents, "Downloads": .documents,
        "Pictures": .photosAndMedia, "Movies": .photosAndMedia, "Music": .photosAndMedia,
        "Developer": .developer,
        "Library": .appData, "Library/Developer": .developer,
        "Library/Mobile Documents": .cloudFiles, "Library/CloudStorage": .cloudFiles,
        ".Trash": .trash,
    ]
    /// Relative to "/", outside Home.
    static let startupDisk: [String: DiskCategoryKind] = [
        "Applications": .applications,
        "System": .system, "bin": .system, "sbin": .system, "cores": .system, "private": .system,
        "usr": .system, "usr/local": .developer, "opt": .system, "opt/homebrew": .developer,
        "Library": .system, "Library/Developer": .developer,
        "Users/Shared": .otherUsers,
    ]
    /// On the startup disk, the folders in here other than Home are other users' Homes.
    static let users = "Users"

    /// The kind of a path relative to Home, such as a protected place: its own
    /// rule, else the nearest folder above it with one; nil for the remainder.
    static func kind(forHomePath path: String) -> DiskCategoryKind? {
        var parts = path.split(separator: "/").map(String.init)
        while !parts.isEmpty {
            if let kind = home[parts.joined(separator: "/")] { return kind }
            parts.removeLast()
        }
        return nil
    }

    /// The rules for one scan, keyed by relative path (lowercased on a disk that ignores case).
    struct Table {
        var kinds: [String: DiskCategoryKind] = [:]
        /// Folders above a rule, looked into rather than counted whole.
        var above: Set<String> = []
        /// Home, when it is below the root: what it holds that no rule names is the remainder.
        var home: String?
        var users: String?

        init(_ root: DiskCategoryRoot, ignoresCase: Bool) {
            let fold = { (path: String) in ignoresCase ? path.lowercased() : path }
            switch root {
            case .home:
                for (path, kind) in DiskCategoryRules.home { kinds[fold(path)] = kind }
            case .startupDisk(let homeParts):
                for (path, kind) in DiskCategoryRules.startupDisk { kinds[fold(path)] = kind }
                // As split from a path: "", "." and the root's own "/" name nothing.
                let base = fold(homeParts.filter { !$0.isEmpty && $0 != "." }.joined(separator: "/"))
                if !base.isEmpty {
                    for (path, kind) in DiskCategoryRules.home { kinds[base + "/" + fold(path)] = kind }
                    home = base
                    above.insert(base)
                }
                users = fold(DiskCategoryRules.users)
            }
            for path in kinds.keys {
                var parts = path.split(separator: "/")
                while parts.count > 1 {
                    parts.removeLast()
                    above.insert(parts.joined(separator: "/"))
                }
            }
            if let home {
                var parts = home.split(separator: "/")
                while parts.count > 1 { parts.removeLast(); above.insert(parts.joined(separator: "/")) }
            }
        }
    }
}

/// Splits a finished scan into categories. Runs on the scanner's worker thread,
/// inside `whenRead`, while the whole tree is in memory; it reads nothing from
/// the disk and looks only into the folders above a rule.
enum DiskCategorizer {
    /// A protected place's last measured size standing in for what the scan counted there.
    struct Carry: Equatable {
        /// Relative to Home, one of `ProtectedPlaces.paths`.
        let path: String
        let delta: Int64
        let since: Date
    }

    static func categories(of scan: DiskScan, top: [DiskNodeSummary], root: DiskCategoryRoot,
                           carried: [Carry] = []) -> [DiskCategory] {
        categories(top: top, root: root, ignoresCase: scan.scope.ignoresCase, carried: carried, children: scan.children(of:))
    }

    /// `top` is the root's own items; `children` lists a folder's items.
    /// Measured bytes add up to at most the scan's total; a carried size may
    /// take its kind above what this scan measured. Carries count in Home's
    /// kinds even when Home is not below the root.
    static func categories(top: [DiskNodeSummary], root: DiskCategoryRoot, ignoresCase: Bool, carried: [Carry] = [],
                           children: (DiskNodeID) -> [DiskNodeSummary]) -> [DiskCategory] {
        let table = DiskCategoryRules.Table(root, ignoresCase: ignoresCase)
        var totals: [DiskCategoryKind: UInt64] = [:]
        func add(_ kind: DiskCategoryKind?, _ bytes: UInt64) {
            guard let kind, bytes > 0 else { return }
            let (sum, overflow) = totals[kind, default: 0].addingReportingOverflow(bytes)
            totals[kind] = overflow ? .max : sum
        }
        // Each folder's items with its path and the kind its unnamed items take.
        var pending: [(items: [DiskNodeSummary], path: String?, kind: DiskCategoryKind?)] = [(top, nil, nil)]
        while let folder = pending.popLast() {
            let (items, path, inherited) = folder
            for item in items {
                let name = ignoresCase ? item.name.lowercased() : item.name
                let key = path.map { $0 + "/" + name } ?? name
                if item.kind == .directory && table.above.contains(key) {
                    let kind = table.kinds[key] ?? (key == table.home ? nil : inherited)
                    let inside = children(item.id)
                    let held = inside.reduce(UInt64(0)) { $0 > .max - $1.allocated ? .max : $0 + $1.allocated }
                    // The folder's own bytes, outside every item in it.
                    add(kind, item.allocated - min(item.allocated, held))
                    pending.append((inside, key, kind))
                } else if let kind = table.kinds[key] {
                    add(kind, item.allocated)
                } else if path != nil && path == table.users && item.kind == .directory {
                    add(.otherUsers, item.allocated)
                } else {
                    add(inherited, item.allocated)
                }
            }
        }
        var since: [DiskCategoryKind: Date] = [:]
        for carry in carried {
            guard let kind = DiskCategoryRules.kind(forHomePath: carry.path) else { continue }
            let now = totals[kind, default: 0], change = carry.delta.magnitude
            totals[kind] = carry.delta >= 0 ? (now > .max - change ? .max : now + change) : now - min(now, change)
            since[kind] = min(since[kind] ?? carry.since, carry.since)
        }
        return totals.filter { $0.value > 0 }
            .map { DiskCategory(kind: $0.key, bytes: $0.value, since: since[$0.key]) }
            .sorted(by: DiskCategory.largestFirst)
    }
}

enum DiskCategories {
    /// How many named categories the Overview's Disk card and the disk popover show (owner, 2026-10-26).
    static let shownCount = 5
}

/// The rows both the Overview's Disk card and the disk popover show, from one record.
enum DiskCategoryList {
    struct Rows: Equatable {
        var named: [DiskCategory]
        /// Used space minus the named rows; nil without a capacity reading, when it
        /// would hold nothing, or on overflow.
        var other: UInt64?
        /// The named rows add up to more than the used space (files that share storage).
        var overflow: Bool
    }

    /// The `limit` largest categories, then what is left of `used`. Nothing is
    /// scaled: when the named rows exceed `used`, Other is left out instead.
    static func rows(categories: [DiskCategory], used: UInt64?, limit: Int) -> Rows {
        let shown = shown(categories, bytes: \.bytes, name: \.kind.name, used: used, limit: limit)
        return Rows(named: shown.named, other: shown.other, overflow: shown.overflow)
    }

    /// The same rule for any kind of row, so the Overview's card, which knows rows
    /// only by name, lists exactly what the disk popover lists.
    static func shown<Row>(_ rows: [Row], bytes: (Row) -> UInt64, name: (Row) -> String, used: UInt64?,
                           limit: Int) -> (named: [Row], other: UInt64?, overflow: Bool) {
        let named = Array(rows.filter { bytes($0) > 0 }
            .sorted { bytes($0) != bytes($1) ? bytes($0) > bytes($1) : name($0) < name($1) }.prefix(max(0, limit)))
        var sum: UInt64 = 0
        for row in named {
            let (next, overflow) = sum.addingReportingOverflow(bytes(row))
            if overflow { return ([], nil, true) }
            sum = next
        }
        guard let used else { return (named, nil, false) }
        guard sum <= used else { return (named, nil, true) }
        return (named, used > sum ? used - sum : nil, false)
    }
}

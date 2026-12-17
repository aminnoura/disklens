import Foundation
import DiskLensCore

/// Filters for file lists. All active conditions must match.
struct FileFilter: Equatable {
    var search = ""
    var minSize: Int64?
    var maxSize: Int64?
    var modifiedOlderThanDays: Int?
    var notUsedForDays: Int?
    var ageBucket: Int?
    var extensions: Set<String> = []
    var location: FileNode?
    var includeHidden = true
    var includePackages = true
    var excludeLibrary = false

    var isActive: Bool { self != FileFilter() }

    struct Chip: Identifiable {
        let id: String
        let text: String
        let clear: (inout FileFilter) -> Void
    }

    func chips(format: (Int64) -> String) -> [Chip] {
        var c: [Chip] = []
        if !search.isEmpty { c.append(Chip(id: "search", text: "“\(search)”") { $0.search = "" }) }
        if minSize != nil || maxSize != nil {
            let text: String
            switch (minSize, maxSize) {
            case let (lo?, hi?): text = "\(format(lo)) – \(format(hi))"
            case let (lo?, nil): text = "≥ \(format(lo))"
            case let (nil, hi?): text = "≤ \(format(hi))"
            default: text = ""
            }
            c.append(Chip(id: "size", text: "Size \(text)") { $0.minSize = nil; $0.maxSize = nil })
        }
        if let d = modifiedOlderThanDays { c.append(Chip(id: "mod", text: "Modified > \(Self.daysText(d)) ago") { $0.modifiedOlderThanDays = nil }) }
        if let d = notUsedForDays { c.append(Chip(id: "used", text: "Unused for \(Self.daysText(d))") { $0.notUsedForDays = nil }) }
        if let b = ageBucket { c.append(Chip(id: "age", text: "Age: \(Categorizer.ageBucketTitles[b])") { $0.ageBucket = nil }) }
        if !extensions.isEmpty {
            c.append(Chip(id: "ext", text: "Type: " + extensions.sorted().map { $0.isEmpty ? "(none)" : "." + $0 }.joined(separator: ", ")) { $0.extensions = [] })
        }
        if let l = location { c.append(Chip(id: "loc", text: "In \(l.name)") { $0.location = nil }) }
        if !includeHidden { c.append(Chip(id: "hidden", text: "No hidden files") { $0.includeHidden = true }) }
        if !includePackages { c.append(Chip(id: "pkg", text: "No packages") { $0.includePackages = true }) }
        if excludeLibrary { c.append(Chip(id: "lib", text: "Outside Library") { $0.excludeLibrary = false }) }
        return c
    }

    static func daysText(_ d: Int) -> String {
        switch d {
        case 30: "30 days"
        case 90: "3 months"
        case 182: "6 months"
        case 365: "1 year"
        case 730: "2 years"
        case 1095: "3 years"
        default: "\(d) days"
        }
    }

    func matches(_ n: FileNode, logical: Bool, now: Date) -> Bool {
        let s = n.size(logical: logical)
        if let m = minSize, s < m { return false }
        if let m = maxSize, s > m { return false }
        if !includeHidden && n.isHidden { return false }
        if !includePackages && n.isPackage { return false }
        if let d = modifiedOlderThanDays, n.modified > now.addingTimeInterval(-Double(d) * 86_400) { return false }
        if let d = notUsedForDays, n.lastActivity > now.addingTimeInterval(-Double(d) * 86_400) { return false }
        if let b = ageBucket, Categorizer.ageBucket(n.modified, now: now) != b { return false }
        if !extensions.isEmpty && !extensions.contains(n.ext) { return false }
        if let l = location, !n.isDescendant(of: l) { return false }
        if excludeLibrary && n.lineage.contains(where: { $0.name == "Library" }) { return false }
        if !search.isEmpty {
            if search.contains("/") {
                if n.path.range(of: search, options: [.caseInsensitive, .diacriticInsensitive]) == nil { return false }
            } else if n.name.range(of: search, options: [.caseInsensitive, .diacriticInsensitive]) == nil {
                return false
            }
        }
        return true
    }

    static func == (a: FileFilter, b: FileFilter) -> Bool {
        a.search == b.search && a.minSize == b.minSize && a.maxSize == b.maxSize
            && a.modifiedOlderThanDays == b.modifiedOlderThanDays && a.notUsedForDays == b.notUsedForDays
            && a.ageBucket == b.ageBucket && a.extensions == b.extensions && a.location === b.location
            && a.includeHidden == b.includeHidden && a.includePackages == b.includePackages
            && a.excludeLibrary == b.excludeLibrary
    }
}

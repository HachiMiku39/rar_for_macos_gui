import Foundation

public struct ArchiveSort: SortComparator {
    public enum Column: Hashable, Sendable { case path, size, kind, modified }
    public let column: Column
    public var order: SortOrder
    public init(_ column: Column, order: SortOrder = .forward) {
        self.column = column
        self.order = order
    }
    public func compare(_ lhs: ArchiveEntry, _ rhs: ArchiveEntry) -> ComparisonResult {
        if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory ? .orderedAscending : .orderedDescending }
        let a = order == .forward ? lhs : rhs, b = order == .forward ? rhs : lhs
        switch column {
        case .size:
            let x = UInt64(a.size) ?? 0, y = UInt64(b.size) ?? 0
            if x != y { return x < y ? .orderedAscending : .orderedDescending }
        case .kind:
            let x = a.suffix, y = b.suffix
            if x != y { return x < y ? .orderedAscending : .orderedDescending }
        case .modified:
            if a.modified != b.modified { return a.modified < b.modified ? .orderedAscending : .orderedDescending }
        case .path: break
        }
        return a.path.localizedStandardCompare(b.path)
    }
}

public struct ArchiveSummary: Sendable {
    public private(set) var bytes: UInt64 = 0
    public private(set) var files = 0
    public private(set) var canExtract = true
    public init() {}
    public init(_ entries: [ArchiveEntry]) throws {
        var seen = Set<String>()
        seen.reserveCapacity(entries.count)
        for item in entries {
            try Task.checkCancellation()
            guard seen.insert(item.path).inserted else {
                throw ArchiveError.invalid("Duplicate paths prevent reliable item selection.")
            }
            if item.isLink || !ArchiveCommands.safePath(item.path) { canExtract = false }
            if !item.isDirectory {
                files += 1
                let sum = bytes.addingReportingOverflow(UInt64(item.size) ?? 0)
                bytes = sum.overflow ? UInt64.max : sum.partialValue
            }
        }
    }

    public static func selectedBytes(_ selection: Set<String>, in entries: [ArchiveEntry]) -> UInt64 {
        guard !selection.isEmpty else { return 0 }
        let roots = Set(selection.map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 })
        var bytes: UInt64 = 0
        for entry in entries where !entry.isDirectory {
            if Task.isCancelled { return 0 }
            var path = entry.path[...]
            while !roots.contains(String(path)) {
                guard let slash = path.lastIndex(of: "/") else { path = ""; break }
                path = path[..<slash]
            }
            if !path.isEmpty {
                let sum = bytes.addingReportingOverflow(UInt64(entry.size) ?? 0)
                bytes = sum.overflow ? UInt64.max : sum.partialValue
            }
        }
        return bytes
    }
}

public struct ArchiveVolumeSet {
    public let first: URL
    fileprivate let check: ((URL) -> Bool) throws -> Void
    public func validate(exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) throws -> URL {
        try check(exists)
        return first
    }
}

/// Normalize Finder selections without grouping unrelated folders or base names.
public enum ArchiveVolumes {
    private struct Part {
        let first: URL
        let number: Int
        let name: (Int) -> String
    }

    private static func parse(_ url: URL, rarWidth: Int? = nil) -> Part? {
        let parent = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        func part(_ digits: String, _ format: @escaping (Int) -> String) -> Part? {
            guard digits.utf8.count <= 8, digits.utf8.allSatisfy({ (48...57).contains($0) }),
                  let n = Int(digits), n > 0 else { return nil }
            return Part(first: parent.appendingPathComponent(format(1)), number: n, name: format)
        }
        if ext.count >= 3, ext.hasPrefix("0") || stem.lowercased().hasSuffix(".7z") || stem.lowercased().hasSuffix(".zip") {
            let width = ext.first == "0" ? ext.count : 3
            return part(ext) { stem + "." + String(format: "%0*d", width, $0) }
        }
        if ext.lowercased() == "rar", let range = stem.range(of: ".part", options: [.backwards, .caseInsensitive]) {
            let digits = String(stem[range.upperBound...]), base = String(stem[..<range.upperBound])
            let width = rarWidth ?? digits.count
            return part(digits) { base + String(format: "%0*d", width, $0) + "." + ext }
        }
        if ext.count == 3, let letter = ext.first, "rRzZ".contains(letter),
           let i = Int(ext.dropFirst()), ext.dropFirst().allSatisfy({ $0.isASCII && $0.isNumber }) {
            let isRAR = letter.lowercased() == "r"
            let firstExt = isRAR ? "rar" : "zip"
            let firstName = stem + "." + (letter.isUppercase ? firstExt.uppercased() : firstExt)
            return Part(first: parent.appendingPathComponent(firstName), number: i + (isRAR ? 2 : 1)) { n in
                n == 1 ? firstName : stem + "." + String(letter) + String(format: "%02d", n - (isRAR ? 2 : 1))
            }
        }
        return nil
    }
    public static func recognizes(_ url: URL) -> Bool {
        ArchiveCommands.extensions.contains(url.pathExtension.lowercased()) || parse(url) != nil
    }
    public static func grouped(_ urls: [URL], exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) throws -> [URL] {
        try sets(urls, exists: exists).map { try $0.validate(exists: exists) }
    }
    public static func sets(_ urls: [URL], exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> [ArchiveVolumeSet] {
        var seen = Set<URL>(), output = [URL]()
        let selected = Set(urls)
        var high = [URL: Part]()
        for url in urls {
            var p = parse(url)
            // Some sets use part1 … part10, while others use part01 … part10.
            // Prefer the matching width, then look for a shorter first name.
            if let candidate = p, url.pathExtension.lowercased() == "rar", candidate.number >= 10,
               !selected.contains(candidate.first), !exists(candidate.first) {
                for width in (1..<String(candidate.number).count).reversed() {
                    if let shorter = parse(url, rarWidth: width), selected.contains(shorter.first) || exists(shorter.first) {
                        p = shorter; break
                    }
                }
            }
            let first = p?.first ?? url
            if let p, (high[first]?.number ?? 0) < p.number { high[first] = p }
            if seen.insert(first).inserted { output.append(first) }
        }
        return output.map { first in
            let p = high[first]
            return ArchiveVolumeSet(first: first) { available in
                guard let p, p.number > 1 else { return }
                for i in 1..<p.number {
                    try Task.checkCancellation()
                    let part = first.deletingLastPathComponent().appendingPathComponent(p.name(i))
                    if !selected.contains(part) && !available(part) {
                        throw ArchiveError.details("Missing volume: {0}", [part.lastPathComponent])
                    }
                }
            }
        }
    }
    public static func outputName(_ url: URL) -> String {
        let part = parse(url)
        let base = (part?.first ?? url).deletingPathExtension().lastPathComponent
        let ext = (base as NSString).pathExtension.lowercased()
        if let part, ["7z", "zip"].contains(ext) || (part.first.pathExtension.lowercased() == "rar" && ext.hasPrefix("part")) {
            return (base as NSString).deletingPathExtension
        }
        return base
    }
}

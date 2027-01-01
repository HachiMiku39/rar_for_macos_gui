import Foundation
import Darwin

/// Stage on the user-selected destination volume, never on the startup disk by default.
/// A private sibling keeps decoded files invisible until validation and merge finish.
public enum ExtractionStaging {
    public static func create(in parent: URL) throws -> URL {
        try ExtractionMerger.checkDirectory(parent)
        let stage = parent.appendingPathComponent(".ArchiveDesk-extract-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return stage
    }

    public static func extract(_ archive: URL, entries: [ArchiveEntry], compressedBytes: UInt64 = 0,
                               stage: URL, destination: URL, selected: [String], engine: String,
                               password: String, encoding: ZIPNameEncoding, runner: CLIRunner,
                               update: @escaping (String, String) -> Void) async throws {
        let plan = try ExtractionPlan(entries, compressedBytes: compressedBytes, selected: selected)
        try ExtractionMerger.checkDirectory(stage)
        try DiskSpace.requireStaging(plan.bytes, stage: stage, destination: destination)
        var lists = ArchivePathLists()
        defer { lists.cleanup() }
        let args = try lists.extractionArguments(archive, destination: stage, selected: plan.selection,
                                                 password: password, encoding: encoding)
        let result = try await runner.run(executable: engine, arguments: args, password: password,
                                          diskGuard: stage, expectedOutputBytes: plan.bytes, update: update)
        if result.cancelled || Task.isCancelled { throw CancellationError() }
        guard result.status == 0 else { throw ArchiveError.invalid("Extraction failed. Check the task log. The destination was not changed.") }
    }
}

private struct ExtractionPlan {
    let selection: Set<String>
    let rows: [ArchiveEntry]
    let bytes: UInt64

    init(_ entries: [ArchiveEntry], compressedBytes: UInt64, selected: [String]) throws {
        let total = try ExtractionSafety.validate(entries, compressedBytes: compressedBytes)
        selection = try ArchiveSelection.paths(selected)
        rows = try ArchiveSelection.match(entries, selection: selection)
        guard !rows.isEmpty else { throw ArchiveError.invalid("No matching archive entries.") }
        // All sizes and their sum were checked above, including unselected rows.
        bytes = selection.isEmpty ? total : rows.reduce(0) { $0 + ($1.isDirectory ? 0 : UInt64($1.size) ?? 0) }
    }
}

enum ArchiveSelection {
    static func paths(_ selected: [String]) throws -> Set<String> {
        if let unsafe = selected.first(where: { !ArchiveCommands.safePath($0) }) {
            throw ArchiveError.details("Unsafe archive path: {0}", [unsafe])
        }
        return Set(selected.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")) })
    }

    /// Walk each entry's parents so a selected virtual folder need not have a directory record.
    static func match(_ entries: [ArchiveEntry], selection: Set<String>) throws -> [ArchiveEntry] {
        guard !selection.isEmpty else { return entries }
        var missing = selection
        let rows = try entries.filter { row in
            try Task.checkCancellation()
            var path = row.path[...]
            if path.last == "/" { path = path.dropLast() }
            var matched = false
            while !path.isEmpty {
                let key = String(path)
                if selection.contains(key) { missing.remove(key); matched = true }
                guard let slash = path.lastIndex(of: "/") else { break }
                path = path[..<slash]
            }
            return matched
        }
        guard missing.isEmpty else { throw ArchiveError.invalid("No matching archive entries.") }
        return rows
    }
}

/// Owns per-command path lists only until the child exits, including cancellation and launch failure.
struct ArchivePathLists {
    private var folder: URL?

    func cleanup() {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    private mutating func writeList<S: Sequence>(_ paths: S, name: String, nulTerminated: Bool = false) throws -> String where S.Element == String {
        let fm = FileManager.default
        let directory = folder ?? fm.temporaryDirectory.appendingPathComponent("ArchiveDesk-selection-" + UUID().uuidString)
        if folder == nil {
            try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            folder = directory
        }
        let url = directory.appendingPathComponent(name)
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var buffer = Data()
        for path in paths {
            try Task.checkCancellation()
            // bsdtar reads NUL-terminated operands. 7zz and RAR strip the outer
            // quotes, preserving spaces, literal quotes and a leading BOM.
            if nulTerminated {
                buffer.append(contentsOf: path.utf8); buffer.append(0)
            } else {
                buffer.append(34); buffer.append(contentsOf: path.utf8); buffer.append(contentsOf: [34, 10])
            }
            if buffer.count >= 65_536 {
                try handle.write(contentsOf: buffer); buffer.removeAll(keepingCapacity: true)
            }
        }
        try handle.write(contentsOf: buffer)
        try handle.close()
        return url.path
    }

    mutating func extractionArguments(_ archive: URL, destination: URL, selected: Set<String>, skipped: Set<String> = [],
                                      password: String, encoding: ZIPNameEncoding) throws -> [String] {
        var arguments = try ArchiveCommands.extract(archive, destination: destination, selected: [], password: password, using: .sevenZip, encoding: encoding)
        var switches = ["-spd"]
        if !selected.isEmpty || !skipped.isEmpty { switches.append("-scsUTF-8") }
        if !selected.isEmpty { switches.append("-i@" + (try writeList(selected, name: "include"))) }
        if !skipped.isEmpty { switches.append("-x@" + (try writeList(skipped, name: "exclude"))) }
        arguments.insert(contentsOf: switches, at: 1)
        return arguments
    }

    /// Keep small commands unchanged. For large commands leave plenty of room for
    /// environment, pointer tables and fixed switches under macOS ARG_MAX.
    static func run(_ arguments: [String], operandCount: Int, format: CreationFormat,
                    execute: ([String]) async throws -> CLIResult) async throws -> CLIResult {
        guard operandCount > 0, arguments.reduce(0, { $0 + $1.utf8.count + 1 + MemoryLayout<Int>.size }) > 128 * 1024 else {
            return try await execute(arguments)
        }
        var lists = ArchivePathLists()
        defer { lists.cleanup() }
        let path = try lists.writeList(arguments.suffix(operandCount), name: "files", nulTerminated: format.isTar)
        var command = Array(arguments.dropLast(operandCount))
        if format.isTar {
            // The bsdtar command ends with -- followed by the source names.
            if command.last == "--" { command.removeLast() }
            command += ["--null", "-T", path]
        } else if format == .rar {
            command.insert("-scfl", at: 1)
            command.append("@" + path)
        } else {
            command.insert(contentsOf: ["-scsUTF-8", "-i@" + path], at: 1)
        }
        return try await execute(command)
    }
}

/// Direct extraction. Conflicts are decided before any output changes.
/// Replaced originals are renamed to backups on the destination volume.
/// Failed decodes deliberately retain their outputs and report that they may be incomplete.
public enum DirectExtractor {
    public static func extract(_ archive: URL, entries: [ArchiveEntry], compressedBytes: UInt64 = 0, destination: URL, selected: [String], engine: String, password: String, encoding: ZIPNameEncoding, runner: CLIRunner, passwordErrors: Bool = false, update: @escaping (String, String) -> Void, conflict: (String) async -> ConflictChoice = { _ in .skip }) async throws -> ExtractionReport {
        let plan = try ExtractionPlan(entries, compressedBytes: compressedBytes, selected: selected)
        try ExtractionMerger.checkDirectory(destination)
        let rows = plan.rows, bytes = plan.bytes
        if passwordErrors && password.isEmpty && rows.contains(where: \.isEncrypted) { throw FileExportPasswordError.required }
        var plannedBytes = bytes
        var skipped = Set<String>()
        var replacements: [(URL, stat)] = []
        var replaceAll = false
        for row in rows {
            try Task.checkCancellation()
            let target = destination.appendingPathComponent(row.path)
            guard target.standardizedFileURL != archive.standardizedFileURL else { throw ArchiveError.invalid("The source archive cannot be replaced during direct extraction.") }
            var parent = target.deletingLastPathComponent()
            while parent.path.count >= destination.path.count {
                var info = stat()
                if lstat(parent.path, &info) == 0 { try ExtractionMerger.checkDirectory(parent); break }
                guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                parent.deleteLastPathComponent()
            }
            if let original = try ExtractionSafety.inspect(target) {
                guard original.st_mode & S_IFMT == (row.isDirectory ? S_IFDIR : S_IFREG),
                      row.isDirectory || original.st_nlink == 1 else { throw ArchiveError.invalid("Links and special files cannot be exported.") }
                if !row.isDirectory {
                    let choice = replaceAll ? ConflictChoice.replace : await conflict(row.path)
                    try Task.checkCancellation()
                    switch choice {
                    case .skip:
                        skipped.insert(row.path)
                        plannedBytes -= UInt64(row.size) ?? 0
                    case .cancel: throw CancellationError()
                    case .rename: throw ArchiveError.invalid("Rename incoming files requires extraction staging.")
                    case .replace, .replaceAll:
                        if case .replaceAll = choice { replaceAll = true }
                        replacements.append((target, original))
                    }
                }
            }
        }
        try Task.checkCancellation()
        let files = rows.filter { !$0.isDirectory }
        let plannedCount = files.count - skipped.count
        var report = ExtractionReport(); report.totalBytes = bytes; report.processedBytes = bytes
        if plannedCount == 0 && files.count == rows.count {
            report.skipped = skipped.count; return report
        }
        try DiskSpace.require(plannedBytes, at: destination)
        var lists = ArchivePathLists()
        defer { lists.cleanup() }
        let arguments = try lists.extractionArguments(archive, destination: destination, selected: plan.selection, skipped: skipped,
                                                       password: password, encoding: encoding)
        var backups: [(target: URL, saved: URL)] = []
        let result: CLIResult
        do {
            for (target, original) in replacements {
                try Task.checkCancellation()
                let saved = target.deletingLastPathComponent().appendingPathComponent("ArchiveDesk-backup-" + UUID().uuidString)
                try ExtractionSafety.moveOriginal(target, matching: original, to: saved)
                backups.append((target, saved))
            }
            result = try await runner.run(executable: engine, arguments: arguments, password: password, diskGuard: destination, expectedOutputBytes: plannedBytes, update: update)
        } catch {
            for (target, saved) in backups.reversed() {
                // If another writer has claimed the name, leave the backup intact.
                _ = renamex_np(saved.path, target.path, UInt32(RENAME_EXCL))
            }
            throw error
        }
        if result.cancelled || Task.isCancelled { throw CancellationError() }
        if passwordErrors && FileExportPasswordError.isPasswordFailure(result) {
            throw password.isEmpty ? FileExportPasswordError.required : FileExportPasswordError.incorrect
        }
        guard result.status == 0 else { throw ArchiveError.invalid("Direct extraction failed. Incomplete files may remain in the destination. Check the task log.") }
        guard let totals = result.extractionTotals, totals.files <= plannedCount, totals.bytes <= plannedBytes,
              totals.files != plannedCount || totals.bytes == plannedBytes else {
            throw ArchiveError.invalid("The extraction tool did not confirm the number of files written. Check the destination and the task log.")
        }
        var differentSizes = 0
        for row in files where !skipped.contains(row.path) {
            try Task.checkCancellation()
            let target = destination.appendingPathComponent(row.path)
            guard let info = try ExtractionSafety.inspect(target), info.st_mode & S_IFMT == S_IFREG,
                  info.st_nlink == 1, info.st_size >= 0 else { throw ArchiveError.invalid("Direct extraction failed. Incomplete files may remain in the destination. Check the task log.") }
            if UInt64(info.st_size) != UInt64(row.size) { differentSizes += 1 }
        }
        // A concurrent writer can win -aos with content of any size. Both bundled
        // decoders restrict permissions during creation; never chmod this path here.
        guard differentSizes <= plannedCount - totals.files else { throw ArchiveError.invalid("Direct extraction failed. Incomplete files may remain in the destination. Check the task log.") }
        report.written = totals.files; report.skipped = files.count - totals.files; report.backups = backups.count
        return report
    }
}

/// General archives are not subject to mobile-inspector byte limits.
public enum ExtractionSafety {
    static func inspect(_ url: URL) throws -> stat? {
        var info = stat()
        if lstat(url.path, &info) == 0 { return info }
        guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return nil
    }

    /// Keep the conflict decision tied to the file observed before prompting.
    static func moveOriginal(_ target: URL, matching original: stat, to saved: URL) throws {
        func matches(_ current: stat) -> Bool {
            current.st_dev == original.st_dev && current.st_ino == original.st_ino &&
                current.st_mode == original.st_mode && (current.st_mode & S_IFMT) == S_IFREG &&
                current.st_nlink == 1 && current.st_size == original.st_size &&
                current.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec &&
                current.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec
        }
        try ExtractionMerger.checkDirectory(target.deletingLastPathComponent())
        guard let current = try inspect(target), matches(current),
              current.st_ctimespec.tv_sec == original.st_ctimespec.tv_sec,
              current.st_ctimespec.tv_nsec == original.st_ctimespec.tv_nsec else {
            throw ArchiveError.invalid("The destination changed while awaiting a conflict decision.")
        }
        guard renamex_np(target.path, saved.path, UInt32(RENAME_EXCL)) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        do {
            guard let moved = try inspect(saved), matches(moved) else { throw ArchiveError.invalid("The destination changed while awaiting a conflict decision.") }
        } catch {
            _ = renamex_np(saved.path, target.path, UInt32(RENAME_EXCL))
            throw error
        }
    }

    public static func validate(_ entries: [ArchiveEntry], compressedBytes: UInt64 = 0) throws -> UInt64 {
        guard entries.count <= ArchiveResources.shared.budget.entryLimit else { throw ArchiveError.invalid("Archive entry index exceeds the current memory budget.") }
        var names = Set<String>(), files = Set<String>(), total: UInt64 = 0
        var components: [String: Data] = [:]
        for item in entries {
            try Task.checkCancellation()
            let parts = item.path.split(separator: "/", omittingEmptySubsequences: false)
            guard ArchiveCommands.safePath(item.path), !item.path.contains("\\"), !item.isLink,
                  !parts.contains("."), !parts.dropLast().contains(""), parts.count <= 128,
                  item.path.utf8.count < 4096, parts.allSatisfy({ $0.utf8.count <= 255 }) else {
                throw ArchiveError.details("Unsafe archive path: {0}", [item.path])
            }
            let key = item.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).decomposedStringWithCanonicalMapping.lowercased()
            var prefix = ""
            for part in parts where !part.isEmpty {
                prefix = prefix.isEmpty ? String(part) : prefix + "/" + part
                let normalized = prefix.decomposedStringWithCanonicalMapping.lowercased(), raw = Data(prefix.utf8)
                if let previous = components[normalized], previous != raw {
                    throw ArchiveError.invalid("Case or Unicode filename collision. Extraction was refused to avoid overwriting files.")
                }
                components[normalized] = raw
            }
            guard names.insert(key).inserted else { throw ArchiveError.invalid("Case or Unicode filename collision. Extraction was refused to avoid overwriting files.") }
            if !item.isDirectory {
                guard let size = UInt64(item.size), size <= UInt64(Int64.max), total <= UInt64(Int64.max) - size else { throw ArchiveError.invalid("Invalid uncompressed size.") }
                total += size; files.insert(key)
            }
        }
        for name in names {
            try Task.checkCancellation()
            var path = (name as NSString).deletingLastPathComponent
            while !path.isEmpty {
                guard !files.contains(path) else { throw ArchiveError.invalid("A file conflicts with an archive directory.") }
                path = (path as NSString).deletingLastPathComponent
            }
        }
        if compressedBytes > 0 && total > 10 * 1024 * 1024 * 1024 && total / compressedBytes > 10_000 {
            throw ArchiveError.invalid("Compression ratio is unusually high. This archive may be a decompression bomb.")
        }
        return total
    }

    /// Newly created, single-volume archives are staged beside their destination.
    /// Flush their contents before the exclusive rename, avoiding a second full copy.
    static func publishNewArchive(_ source: URL, to target: URL, progress: (UInt64, UInt64) -> Void) throws {
        try Task.checkCancellation()
        try ExtractionMerger.checkDirectory(source.deletingLastPathComponent())
        try ExtractionMerger.checkDirectory(target.deletingLastPathComponent())
        let fd = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_size >= 0 else { throw ArchiveError.invalid("Links and special files cannot be exported.") }
        if info.st_mode & 0o7000 != 0, fchmod(fd, info.st_mode & 0o777) != 0 { throw POSIXError(.EIO) }
        guard fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try Task.checkCancellation()
        try ExtractionMerger.checkDirectory(target.deletingLastPathComponent())
        guard let current = try inspect(source), current.st_dev == info.st_dev, current.st_ino == info.st_ino,
              current.st_size == info.st_size, current.st_nlink == 1 else {
            throw ArchiveError.invalid("The archive changed during editing. Nothing was replaced.")
        }
        if renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) != 0 {
            let code = errno
            guard code == EXDEV || code == ENOTSUP || code == EINVAL else {
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            // Filesystems without exclusive rename must never fall back to overwriting.
            _ = try copyVerifiedFile(source, to: target, replacing: false, progress: progress)
            return
        }
        progress(UInt64(info.st_size), UInt64(info.st_size))
    }

    /// Copy into a private sibling and publish only after the whole file is durable.
    /// The source was already verified by the decoder before merging starts.
    public static func copyVerifiedFile(_ source: URL, to target: URL, replacing: Bool, progress: (UInt64, UInt64) -> Void = { _, _ in }) throws -> Bool {
        let original = replacing ? try inspect(target) : nil
        guard !replacing || original != nil else { throw ArchiveError.invalid("The destination changed while awaiting a conflict decision.") }
        return try copyVerifiedFile(source, to: target, expecting: original, progress: progress)
    }

    static func copyVerifiedFile(_ source: URL, to target: URL, expecting original: stat?, progress: (UInt64, UInt64) -> Void) throws -> Bool {
        let fm = FileManager.default
        try ExtractionMerger.checkDirectory(target.deletingLastPathComponent())
        let input = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(input) }
        var info = stat()
        guard fstat(input, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1, info.st_size >= 0 else { throw ArchiveError.invalid("Links and special files cannot be exported.") }
        try DiskSpace.require(UInt64(info.st_size), at: target.deletingLastPathComponent())
        let partial = target.deletingLastPathComponent().appendingPathComponent(".ArchiveDesk-" + UUID().uuidString + ".partial")
        let output = Darwin.open(partial.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(output); try? fm.removeItem(at: partial) }
        var buffer = [UInt8](repeating: 0, count: 1024 * 1024), copied: Int64 = 0, untilCheck = 0
        var lastProgress = ProcessInfo.processInfo.systemUptime
        while true {
            try Task.checkCancellation()
            let count = Darwin.read(input, &buffer, buffer.count)
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            if count == 0 { break }
            var offset = 0
            while offset < count {
                let written = buffer.withUnsafeBytes { Darwin.write(output, $0.baseAddress!.advanced(by: offset), count - offset) }
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                offset += written
            }
            copied += Int64(count); untilCheck += count
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastProgress >= 0.2 { progress(UInt64(copied), UInt64(info.st_size)); lastProgress = now }
            if untilCheck >= 16 * 1024 * 1024 {
                try DiskSpace.require(0, at: target.deletingLastPathComponent()); untilCheck = 0
            }
        }
        guard copied == info.st_size else { throw ArchiveError.invalid("Extracted file size changed before publishing.") }
        // Strip setuid/setgid/sticky; retain ordinary Unix rwx, including executable bits.
        guard fchmod(output, info.st_mode & 0o777) == 0 else { throw POSIXError(.EIO) }
        var times = [info.st_atimespec, info.st_mtimespec]
        guard futimens(output, &times) == 0, fsync(output) == 0 else { throw POSIXError(.EIO) }
        try Task.checkCancellation()
        try ExtractionMerger.checkDirectory(target.deletingLastPathComponent())
        var backup: URL?
        if let original {
            let saved = target.deletingLastPathComponent().appendingPathComponent(target.lastPathComponent + ".ArchiveDesk-backup-" + UUID().uuidString)
            try moveOriginal(target, matching: original, to: saved); backup = saved
        }
        // Exclusive publication never follows an existing symlink or overwrites a race winner.
        if Darwin.link(partial.path, target.path) != 0 {
            if let backup { _ = renamex_np(backup.path, target.path, UInt32(RENAME_EXCL)) }
            throw ArchiveError.invalid("Cannot publish output; destination exists or is unavailable.")
        }
        progress(UInt64(copied), UInt64(info.st_size))
        return backup != nil
    }
}

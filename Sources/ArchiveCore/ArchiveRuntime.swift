import Foundation
import Darwin

public enum ArchiveTaskState: String { case queued, running, completed, failed, cancelled }

struct ExtractionTotals {
    let files: Int
    let bytes: UInt64

    // Read the final engine summary before display redaction. 7zz omits "Files: 1"
    // for a lone file, but explicitly prints "Files: 0" when it skips every file.
    init?(output: Data, zipAdapter: Bool) {
        var lines = String(decoding: output.suffix(1024), as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: false)
        while lines.last == "" { lines.removeLast() }
        func number(_ prefix: String) -> UInt64? {
            guard let line = lines.last, line.hasPrefix(prefix) else { return nil }
            let digits = line.dropFirst(prefix.count).drop(while: { $0 == " " })
            guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }), let value = UInt64(digits) else { return nil }
            lines.removeLast()
            return value
        }
        if !zipAdapter, number("Compressed:") == nil { return nil }
        guard let bytes = number("Size:") else { return nil }
        let count = number("Files:")
        let folders = number("Folders:")
        if count == nil && (zipAdapter || folders != nil) { return nil }
        guard lines.popLast() == "", lines.popLast() == "Everything is Ok",
              let files = Int(exactly: count ?? 1), files > 0 || bytes == 0 else { return nil }
        self.files = files; self.bytes = bytes
    }
}
public struct ArchiveTaskSnapshot {
    public let id: UUID
    public var state: ArchiveTaskState = .queued
    public var operation: String
    public var bytesRead: UInt64 = 0
    public var bytesWritten: UInt64 = 0
    public var currentFile = ""
    public var fraction: Double?
    public var error: String?
}

/// Bounded incremental parsing, independent of diagnostic capture and password redaction.
/// Only engine progress streams are passed here, never binary stdout or listings.
final class EngineProgressDecoder {
    private var line = [UInt8]()
    private var dropping = false
    private(set) var fraction: Double?
    func feed(_ data: Data) {
        for byte in data {
            if byte == 13 || byte == 10 || byte == 8 {
                parse(); line.removeAll(keepingCapacity: true); dropping = false
            } else if !dropping {
                if line.count < 4096 { line.append(byte) } else { line.removeAll(keepingCapacity: true); dropping = true }
            }
        }
    }
    func finish() { parse() }
    private func parse() {
        guard !dropping else { return }
        let value = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        // 7-Zip: " 23% 42 - filename"; RAR: " 23%". Ignore arbitrary filenames containing %.
        guard let percent = value.firstIndex(of: "%") else { return }
        let digits = value[..<percent]
        guard !digits.isEmpty, digits.count <= 3, digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let number = Double(digits), (0...100).contains(number) else { return }
        fraction = number / 100
    }
}

public struct ResourceCounters {
    private static let timebase: mach_timebase_info_data_t = {
        var value = mach_timebase_info_data_t(); mach_timebase_info(&value); return value
    }()
    public var cpuNanoseconds: UInt64
    public var memory: UInt64
    public var read: UInt64
    public var written: UInt64
    public static func readProcess(_ pid: pid_t) -> ResourceCounters? {
        var info = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        guard result == 0 else { return nil }
        // XNU task_power_info CPU times are Mach absolute ticks, not nanoseconds.
        // Intel commonly uses 1:1; Apple Silicon does not.
        let nanos = (Double(info.ri_user_time) + Double(info.ri_system_time)) * Double(timebase.numer) / Double(max(1, timebase.denom))
        return .init(cpuNanoseconds: UInt64(min(nanos, Double(Int64.max))), memory: info.ri_resident_size,
                     read: info.ri_diskio_bytesread, written: info.ri_diskio_byteswritten)
    }
}

public struct ResourceSample {
    /// Activity Monitor process scale: one busy logical CPU = 100% (may exceed 100%).
    public var cpuPercent: Double?
    /// Share of this Mac's total logical CPU capacity used by the sampled processes.
    /// This is not system-wide usage by all applications.
    public var cpuCapacityPercent: Double?
    public var memory: UInt64?
    public var readPerSecond: Double?
    public var writePerSecond: Double?
    public var capacity: UInt64?
    public var free: UInt64?
    public var elapsed: Double = 0
    public init() {}
}

/// Single-owner sampler. CPU follows Activity Monitor: one fully used core = 100%.
/// Track processes separately so starting/reaping a helper cannot cause rate spikes.
public struct ResourceSampler {
    private var previous: [String: ResourceCounters] = [:]
    private var lastTime: Double?
    public init() {}
    public mutating func sample(_ counters: [String: ResourceCounters], at time: Double,
                                logicalCPUCount: Int = ProcessInfo.processInfo.activeProcessorCount) -> ResourceSample {
        defer { previous = counters; lastTime = time }
        var result = ResourceSample()
        guard !counters.isEmpty else { return result }
        result.memory = counters.values.reduce(0) { $0 &+ $1.memory }
        guard let lastTime, time > lastTime else { return result }
        let duration = time - lastTime
        var cpu = 0.0, read = 0.0, written = 0.0, valid = false
        for (key, now) in counters {
            guard let old = previous[key], now.cpuNanoseconds >= old.cpuNanoseconds,
                  now.read >= old.read, now.written >= old.written else { continue }
            valid = true
            cpu += Double(now.cpuNanoseconds - old.cpuNanoseconds) / 1e9 / duration * 100
            read += Double(now.read - old.read) / duration
            written += Double(now.written - old.written) / duration
        }
        if valid {
            result.cpuPercent = cpu
            if logicalCPUCount > 0 { result.cpuCapacityPercent = min(100, max(0, cpu / Double(logicalCPUCount))) }
            result.readPerSecond = read; result.writePerSecond = written
        }
        return result
    }
}

public enum MemoryMode: String, CaseIterable { case adaptive, conservative, performance }
public struct RuntimeBudget {
    public let memory: UInt64
    public let workers: Int
    public let entryLimit: Int
    public static func calculate(ram: UInt64, cores: Int, mode: MemoryMode, pressure: Int = 0) -> RuntimeBudget {
        let gib: UInt64 = 1024 * 1024 * 1024
        // Ceilings, not allocations. Leave at least half the RAM to the system.
        let base = ram <= 8 * gib ? ram / 8 : min(32 * gib, ram / 2)
        let bytes = max(256 * 1024 * 1024, mode == .conservative ? base / 2 : base)
        let workers = pressure > 0 || mode == .conservative ? 1 : max(1, min(cores, mode == .performance ? 16 : 4))
        return RuntimeBudget(memory: bytes, workers: workers, entryLimit: min(1_000_000, Int(bytes / 2048)))
    }
}

/// Process-wide pressure signal. Decoder working sets are never forcibly resized.
public final class ArchiveResources: @unchecked Sendable {
    public static let shared = ArchiveResources()
    private let lock = NSLock()
    private var pressure = 0
    private var mode: MemoryMode = .adaptive
    private let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .global(qos: .utility))
    private init() {
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.pressure = self.source.data.contains(.critical) ? 2 : self.source.data.contains(.warning) ? 1 : 0 }
        }
        source.resume()
    }
    public func configure(_ mode: MemoryMode) { lock.withLock { self.mode = mode } }
    public var budget: RuntimeBudget { lock.withLock { .calculate(ram: ProcessInfo.processInfo.physicalMemory, cores: ProcessInfo.processInfo.activeProcessorCount, mode: mode, pressure: pressure) } }
    public var critical: Bool { lock.withLock { pressure == 2 } }
}

/// Incremental UTF-8 line/record decoding: listing text is never accumulated twice.
final class ListingDecoder {
    var entries: [ArchiveEntry] = []
    var safetyFlags = Set<String>()
    private var pending = Data()
    private var record = ""
    private let backend: Backend
    private let limit: Int
    init(backend: Backend, limit: Int) { self.backend = backend; self.limit = limit }

    // Common 7zz records are decoded once. Preserve the bounded raw record for
    // unfamiliar fields, RAR, embedded newlines and nonstandard separators.
    private var fields: [String: String] = [:]
    private var fallback = false
    func feed(_ data: Data) throws {
        pending.append(data)
        var start = pending.startIndex
        while let end = pending[start...].firstIndex(of: 10) {
            var line = String(decoding: pending[start..<end], as: UTF8.self)
            if !line.isEmpty && (line.utf8.last.map { $0 < 32 } == true || line.utf8.first.map { $0 < 32 } == true || !line.utf8.allSatisfy({ $0 < 128 })) {
                line = line.trimmingCharacters(in: .newlines)
            }
            start = end + 1
            if line == "Encrypted = +" || line == "Locked = +" || line == "Multivolume = +" || line.hasPrefix("Volumes = ") || line.contains("7zAES") || line.contains("AES-") {
                if safetyFlags.count < 128 { safetyFlags.insert(line) }
            }
            if line.isEmpty {
                try flush()
            } else {
                record += line + "\n"
                if backend == .sevenZip && !fallback { index(line) }
            }
            guard record.utf8.count <= 1_048_576 else { throw ArchiveError.invalid("Archive listing record is too large.") }
        }
        pending.removeSubrange(..<start)
        guard pending.count <= 1_048_576 else { throw ArchiveError.invalid("Archive listing line is too large.") }
    }
    private func index(_ line: String) {
        // The reference parser splits on CharacterSet.newlines even inside
        // fields we normally discard, including comments.
        if line.utf8.contains(where: { $0 < 32 || $0 == 0xc2 || $0 == 0xe2 }),
           line.rangeOfCharacter(from: .newlines) != nil { fallback = true; return }
        guard let eq = line.utf8.firstIndex(of: 61) else { fallback = true; return }
        let bytes = line.utf8
        guard eq > bytes.startIndex, bytes[bytes.index(before: eq)] == 32,
              bytes.index(after: eq) < bytes.endIndex, bytes[bytes.index(after: eq)] == 32 else { fallback = true; return }
        let key = String(decoding: bytes[..<bytes.index(before: eq)], as: UTF8.self)
        switch key {
        case "Packed Size", "Created", "Accessed", "Comment", "CRC", "Method", "Characteristics", "Host OS", "Version", "Volume Index", "Offset":
            return
        case "Path", "Size", "Modified", "Folder", "Attributes", "Encrypted":
            if fields[key] != nil { fallback = true; return }
            let raw = bytes[bytes.index(eq, offsetBy: 2)...]
            fields[key] = String(decoding: raw, as: UTF8.self)
        default: fallback = true
        }
    }
    private func flush() throws {
        defer { record = ""; fields.removeAll(keepingCapacity: true); fallback = false }
        if backend == .sevenZip, !fallback, let path = fields["Path"], !path.isEmpty {
            guard entries.count < limit else { throw ArchiveError.invalid("Archive entry index exceeds the current memory budget.") }
            entries.append(ArchiveCommands.entry(path: path, fields: fields, hasLinkField: false))
        } else {
            let parsed = ArchiveCommands.parse(record, backend: backend)
            guard entries.count <= limit - parsed.count else { throw ArchiveError.invalid("Archive entry index exceeds the current memory budget.") }
            entries += parsed
        }
    }
    func finish() throws {
        if !pending.isEmpty {
            record += String(decoding: pending, as: UTF8.self)
            guard record.utf8.count <= 1_048_576 else { throw ArchiveError.invalid("Archive listing record is too large.") }
            pending = Data()
            fallback = true
        }
        try flush()
    }
}

/// Estimate only a moving phase. Do not extrapolate across helpers, pauses,
/// regressions, or a prolonged gap in engine updates.
public struct PhaseEstimate {
    private var phase = ""
    private var points: [(time: TimeInterval, fraction: Double)] = []
    public init() {}
    public func isStale(at time: TimeInterval) -> Bool {
        guard let last = points.last else { return false }
        return time - last.time > 15
    }
    public mutating func update(_ value: Double?, phase: String, at time: TimeInterval) -> Int? {
        guard let value, value.isFinite, value >= 0, value < 1, time.isFinite else { points.removeAll(); return nil }
        if phase != self.phase || isStale(at: time) || value < (points.last?.fraction ?? 0) {
            points.removeAll()
        }
        self.phase = phase
        if value != points.last?.fraction { points.append((time, value)) }
        while points.count > 2, time - points[1].time > 20 { points.removeFirst() }
        if points.count > 128 { points.removeFirst(points.count - 128) }
        guard let start = points.first, let end = points.last, end.time - start.time >= 2,
              end.fraction - start.fraction >= 0.01 else { return nil }
        let seconds = (1 - value) * (end.time - start.time) / (end.fraction - start.fraction)
        guard seconds.isFinite, seconds > 0, seconds < 30 * 86400 else { return nil }
        return Int(seconds.rounded(.up))
    }
}

/// POSIX launch boundary: no NSTask/Objective-C exception can abort the GUI here.
/// One run per runner; stdout/stderr are drained with fixed 64 KiB buffers.
public final class CLIRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var activeRunID: UUID?
    private var pid: pid_t = 0
    private var cancelled = false
    private var paused = false
    private var readyForPause = false
    private var cancelAt: Date?
    private var observer: ((ArchiveTaskSnapshot) -> Void)?
    public func resourceCounters() -> [String: ResourceCounters] {
        // Sampling under the reap lock prevents accidentally sampling a recycled PID.
        lock.withLock {
            guard let runID = activeRunID, pid > 0, let value = ResourceCounters.readProcess(pid) else { return [:] }
            return [runID.uuidString: value]
        }
    }
    public var observe: ((ArchiveTaskSnapshot) -> Void)? {
        get { lock.withLock { observer } }
        set { lock.withLock { observer = newValue } }
    }
    public init() {}
    /// Signal only the private process group created by this run. The same lock
    /// serializes waitpid, cancellation, and launch, so a stale UI event is inert.
    public func canPause(_ runID: UUID) -> Bool {
        lock.withLock { activeRunID == runID && pid > 0 && readyForPause && !cancelled }
    }
    @discardableResult public func setPaused(_ value: Bool, for runID: UUID) -> Bool {
        lock.withLock {
            guard activeRunID == runID, pid > 0, readyForPause, !cancelled else { return false }
            guard value != paused else { return true }
            guard kill(-pid, value ? SIGSTOP : SIGCONT) == 0 else { return false }
            paused = value
            return true
        }
    }
    public func cancel() {
        cancel(runID: nil)
    }
    private func cancel(runID: UUID?) {
        lock.withLock {
            guard let activeRunID, runID == nil || activeRunID == runID else { return }
            cancelled = true
            if cancelAt == nil { cancelAt = Date() }
            if pid > 0 {
                if paused { kill(-pid, SIGCONT); paused = false }
                kill(-pid, SIGTERM)
            }
        }
    }
    public func run(executable: String, arguments: [String], directory: URL? = nil, password: String = "", outputFile: URL? = nil, outputLimit: Int? = nil, diskGuard: URL? = nil, expectedOutputBytes: UInt64? = nil, update: @escaping (String, String) -> Void) async throws -> CLIResult {
        try Task.checkCancellation()
        // Official macOS 7zz does not implement legacy Windows code pages.
        // Use an isolated system-libarchive adapter consistently for both listing and extraction.
        let manualZIP = arguments.prefix(while: { $0 != "--" }).contains { $0.hasPrefix("-mcp=") }
        var command = arguments
        if manualZIP, arguments.first == "x", outputFile == nil, let expectedOutputBytes, expectedOutputBytes > 0 {
            command.insert("-ad-total=\(expectedOutputBytes)", at: 1)
        }
        let arguments = command
        let executable = manualZIP ? (ProcessInfo.processInfo.environment["ARCHIVEDESK_TEST_ZIP_HELPER"] ?? Bundle.main.resourceURL?.appendingPathComponent("Tools/ArchiveDeskZIP").path ?? "") : executable
        _ = try ArchiveCommands.passwordSwitch(password)
        guard executable.hasPrefix("/"), !executable.contains("\0"), arguments.allSatisfy({ !$0.contains("\0") }),
              FileManager.default.isExecutableFile(atPath: executable),
              (try? URL(fileURLWithPath: executable).resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw ArchiveError.details("Extraction tool failed to launch: {0}", ["Invalid executable or arguments: " + executable])
        }
        if let directory {
            guard directory.isFileURL, !directory.path.contains("\0"), (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                throw ArchiveError.details("Extraction tool failed to launch: {0}", ["Working directory does not exist."])
            }
        }
        let runID = UUID()
        let reserved = lock.withLock { () -> Bool in
            guard activeRunID == nil else { return false }
            activeRunID = runID; cancelled = false; cancelAt = nil
            paused = false; readyForPause = false
            return true
        }
        guard reserved else { throw ArchiveError.invalid("An engine task is already running.") }
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    var state = ArchiveTaskSnapshot(id: runID, operation: arguments.first ?? "Engine")
                    self.observe?(state)
                    do {
                        let result = try self.execute(executable, arguments, directory, password, outputFile, outputLimit, diskGuard, &state, update)
                        state.state = result.cancelled ? .cancelled : result.status == 0 ? .completed : .failed
                        if result.status != 0 { state.error = result.stderr }
                        let observer = self.lock.withLock { self.activeRunID = nil; return self.observer }
                        observer?(state); continuation.resume(returning: result)
                    } catch {
                        state.state = error is CancellationError ? .cancelled : .failed; state.error = error.localizedDescription
                        let observer = self.lock.withLock { self.activeRunID = nil; return self.observer }
                        observer?(state); continuation.resume(throwing: error)
                    }
                }
            }
        }, onCancel: { self.cancel(runID: runID) })
    }
    private func execute(_ executable: String, _ arguments: [String], _ directory: URL?, _ password: String, _ outputFile: URL?, _ outputLimit: Int?, _ diskGuard: URL?, _ state: inout ArchiveTaskSnapshot, _ update: (String, String) -> Void) throws -> CLIResult {
        let budget = ArchiveResources.shared.budget
        var fds: [Int32] = []
        func makePipe() throws -> (Int32, Int32) {
            var p: [Int32] = [0, 0]
            guard pipe(&p) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            for fd in p { _ = fcntl(fd, F_SETFD, FD_CLOEXEC); fds.append(fd) }
            return (p[0], p[1])
        }
        func closeFD(_ fd: Int32) { if let index = fds.firstIndex(of: fd) { close(fd); fds.remove(at: index) } }
        defer { for fd in fds { close(fd) } }
        let out = try makePipe(), err = try makePipe(), input = try makePipe()
        var actions: posix_spawn_file_actions_t?, attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw ArchiveError.invalid("Cannot initialize engine launch.") }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw ArchiveError.invalid("Cannot initialize engine launch.") }
        defer { posix_spawnattr_destroy(&attributes) }
        func checked(_ code: Int32) throws { if code != 0 { throw ArchiveError.details("Extraction tool failed to launch: {0}", [String(cString: strerror(code))]) } }
        try checked(posix_spawn_file_actions_adddup2(&actions, input.0, STDIN_FILENO))
        try checked(posix_spawn_file_actions_adddup2(&actions, out.1, STDOUT_FILENO))
        try checked(posix_spawn_file_actions_adddup2(&actions, err.1, STDERR_FILENO))
        for fd in fds { try checked(posix_spawn_file_actions_addclose(&actions, fd)) }
        if let directory {
            #if compiler(>=6.2)
            if #available(macOS 26, *) {
                try checked(posix_spawn_file_actions_addchdir(&actions, directory.path))
            } else {
                try checked(posix_spawn_file_actions_addchdir_np(&actions, directory.path))
            }
            #else
            try checked(posix_spawn_file_actions_addchdir_np(&actions, directory.path))
            #endif
        }
        var mask = sigset_t(), defaults = sigset_t()
        sigemptyset(&mask); sigemptyset(&defaults)
        for signal in [SIGTERM, SIGINT, SIGPIPE] { sigaddset(&defaults, signal) }
        try checked(posix_spawnattr_setsigmask(&attributes, &mask))
        try checked(posix_spawnattr_setsigdefault(&attributes, &defaults))
        try checked(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)))
        try checked(posix_spawnattr_setpgroup(&attributes, 0))
        var args: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { value in value.withCString { strdup($0) } } + [nil]
        let environment: [String] = ["PATH=/usr/bin:/bin", "LANG=en_US.UTF-8", "LC_ALL=en_US.UTF-8", "HOME=" + NSHomeDirectory()]
        var env: [UnsafeMutablePointer<CChar>?] = environment.map { value in value.withCString { strdup($0) } } + [nil]
        defer { for p in args { free(p) }; for p in env { free(p) } }
        var child: pid_t = 0
        try lock.withLock {
            if cancelled { throw CancellationError() }
            try checked(posix_spawn(&child, executable, &actions, &attributes, &args, &env))
            pid = child
        }
        closeFD(out.1); closeFD(err.1); closeFD(input.0)
        _ = fcntl(input.1, F_SETNOSIGPIPE, 1)
        if !password.isEmpty {
            // Bounded secret, pipe only; never argv, environment or a disk file.
            let bytes = Array((password + "\n" + password + "\n").utf8)
            _ = bytes.withUnsafeBytes { Darwin.write(input.1, $0.baseAddress, $0.count) }
        }
        closeFD(input.1)
        lock.withLock { readyForPause = outputFile == nil && ["a", "x", "t", "-cf"].contains(state.operation) }
        state.state = .running; observe?(state)
        for fd in [out.0, err.0] { _ = fcntl(fd, F_SETFL, O_NONBLOCK) }
        var binaryFD: Int32 = -1, partial: URL?, committed = false
        var failure: String?
        if let outputFile {
            let file = outputFile.deletingLastPathComponent().appendingPathComponent(".ArchiveDesk-" + UUID().uuidString + ".partial")
            partial = file
            binaryFD = Darwin.open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if binaryFD < 0 { failure = "Cannot create temporary output: " + String(cString: strerror(errno)); cancel() }
        }
        defer { if binaryFD >= 0 { close(binaryFD) }; if !committed, let partial { try? FileManager.default.removeItem(at: partial) } }
        let listing = arguments.first == "l" || arguments.first == "lt"
            ? ListingDecoder(backend: arguments.first == "lt" ? .rar : .sevenZip, limit: budget.entryLimit) : nil
        let progressDecoder = EngineProgressDecoder()
        let sevenZipProgress = arguments.contains("-bsp2")
        let rarProgress = arguments.contains("-cfg-") && ["a", "x", "t"].contains(arguments.first ?? "")
        var stdout = Data(), stderr = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
        var eofOut = false, eofErr = false, reaped = false, waitStatus: Int32 = 0
        var lastUpdate = Date.distantPast, lastMonitor = Date.distantPast, exitedAt: Date?
        var reportedRead: UInt64 = 0
        func text(_ bytes: Data) -> String {
            let s = String(decoding: bytes, as: UTF8.self)
            return password.isEmpty ? s : s.replacingOccurrences(of: password, with: "••••")
        }
        // Reap under the cancellation lock: never signal a recycled PID.
        while !reaped || !eofOut || !eofErr {
            let now = Date()
            if !reaped {
                lock.withLock {
                    if let cancelAt, now.timeIntervalSince(cancelAt) > 2, pid > 0 { kill(-pid, SIGKILL) }
                    let r = waitpid(child, &waitStatus, WNOHANG)
                    if r == child || (r < 0 && errno == ECHILD) { pid = 0; reaped = true; exitedAt = now }
                }
            }
            if now.timeIntervalSince(lastMonitor) > 0.5 && !reaped {
                lastMonitor = now
                var usage = rusage_info_v2()
                let memory = withUnsafeMutablePointer(to: &usage) { p in
                    p.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(child, RUSAGE_INFO_V2, $0) }
                }
                if memory == 0 && usage.ri_resident_size > budget.memory { failure = "Engine exceeded the memory budget. The task stopped safely."; cancel() }
                if ArchiveResources.shared.critical { failure = "System memory pressure is critical. The task stopped safely."; cancel() }
                if let location = diskGuard ?? outputFile?.deletingLastPathComponent(), !DiskSpace.hasReserve(at: location) { failure = "Not enough disk space. The task stopped safely."; cancel() }
            }
            for (fd, isError) in [(out.0, false), (err.0, true)] {
                if isError ? eofErr : eofOut { continue }
                let count = Darwin.read(fd, &buffer, buffer.count)
                if count == 0 { if isError { eofErr = true } else { eofOut = true }; continue }
                if count < 0 {
                    if errno != EAGAIN && errno != EINTR { failure = "Unable to read engine output."; cancel(); if isError { eofErr = true } else { eofOut = true } }
                    continue
                }
                state.bytesRead += UInt64(count)
                let data = Data(buffer.prefix(count))
                if (sevenZipProgress && isError) || (rarProgress && !isError && outputFile == nil) {
                    progressDecoder.feed(data); state.fraction = progressDecoder.fraction
                }
                if !isError && outputFile != nil {
                    if failure == nil {
                        if let outputLimit, state.bytesWritten > UInt64(max(0, outputLimit)) || UInt64(count) > UInt64(max(0, outputLimit)) - state.bytesWritten {
                            failure = "Binary output limit exceeded or write failed."; cancel()
                        } else {
                            var offset = 0
                            while offset < count {
                                let n = data.withUnsafeBytes { Darwin.write(binaryFD, $0.baseAddress!.advanced(by: offset), count - offset) }
                                if n < 0 && errno == EINTR { continue }
                                if n <= 0 { failure = "Binary output limit exceeded or write failed."; cancel(); break }
                                offset += n; state.bytesWritten += UInt64(n)
                            }
                        }
                    }
                } else {
                    if !isError, let listing, failure == nil { do { try listing.feed(data) } catch { failure = error.localizedDescription; cancel() } }
                    // Keep the initial archive properties and a bounded diagnostic tail.
                    if isError { stderr.append(data); if stderr.count > 262_144 { stderr.removeFirst(stderr.count - 262_144) } }
                    else if listing != nil { if stdout.count < 524_288 { stdout.append(data.prefix(524_288 - stdout.count)) } }
                    else { stdout.append(data); if stdout.count > 524_288 { stdout.removeFirst(stdout.count - 524_288) } }
                }
            }
            // Do not repeatedly decode/publish an unchanged diagnostic buffer
            // while the helper is paused or silent. Resource sampling is independent.
            if state.bytesRead != reportedRead, now.timeIntervalSince(lastUpdate) >= 0.2 {
                reportedRead = state.bytesRead
                lastUpdate = now
                if password.isEmpty { update(text(stdout), text(stderr)) }
                observe?(state)
            }
            // A helper that leaves descendants holding pipes cannot hang the app forever.
            if let exitedAt, now.timeIntervalSince(exitedAt) > 2 && (!eofOut || !eofErr) { failure = "Engine output pipes did not close."; break }
            if !reaped || !eofOut || !eofErr {
                // A closed pipe is always readable; polling it causes an idle CPU spin.
                var p = [pollfd(fd: eofOut ? -1 : out.0, events: Int16(POLLIN), revents: 0), pollfd(fd: eofErr ? -1 : err.0, events: Int16(POLLIN), revents: 0)]
                let pollTimeout: Int32 = lock.withLock { paused ? 200 : 20 }
                _ = poll(&p, 2, pollTimeout)
            }
        }
        if failure == nil { do { try listing?.finish() } catch { failure = error.localizedDescription } }
        progressDecoder.finish(); state.fraction = progressDecoder.fraction
        let wasCancelled = lock.withLock { cancelled }
        let status: Int32 = (waitStatus & 0x7f) == 0 ? (waitStatus >> 8) & 0xff : 128 + (waitStatus & 0x7f)
        if status == 0 && !wasCancelled && failure == nil, let partial, let outputFile {
            if fsync(binaryFD) != 0 { failure = "Unable to flush temporary output." }
            else {
                // Serialize cancellation with publication, including cancellation during fsync.
                lock.withLock {
                    if cancelled { return }
                    if Darwin.link(partial.path, outputFile.path) != 0 { failure = "Cannot publish output; destination exists or is unavailable." }
                    else { try? FileManager.default.removeItem(at: partial); committed = true }
                }
            }
        }
        let a = text(stdout) + (listing.map { text(Data(("\n" + $0.safetyFlags.sorted().joined(separator: "\n")).utf8)) } ?? ""), b = text(stderr) + (failure.map { "\n" + $0 } ?? "")
        update(a, b)
        // A fast writer can exhaust the volume between two free-space polls.
        // Keep the engine diagnostic in the log and report the actionable cause.
        if !wasCancelled || failure != nil, status != 0 || failure != nil,
           let location = diskGuard ?? outputFile?.deletingLastPathComponent(),
           (failure == "Not enough disk space. The task stopped safely." ||
            b.contains("errno=28 : No space left on device") ||
            (DiskSpace.available(at: location).map { $0 < DiskSpace.reserve } ?? false)) {
            throw ArchiveError.invalid("Not enough disk space. The task stopped safely.")
        }
        // Once the final name is published, cancellation cannot undo this output.
        let totals = arguments.first == "x" && outputFile == nil
            ? ExtractionTotals(output: stdout, zipAdapter: arguments.prefix(while: { $0 != "--" }).contains { $0.hasPrefix("-mcp=") }) : nil
        return CLIResult(status: failure == nil ? status : 2, stdout: a, stderr: b, cancelled: !committed && failure == nil && lock.withLock { cancelled }, listingOutput: "", parsedEntries: listing?.entries, extractionTotals: totals)
    }
}

public enum DiskSpace {
    public static let reserve: UInt64 = 64 * 1024 * 1024
    public static func available(at url: URL) -> UInt64? {
        guard let attrs = try? FileManager.default.attributesOfFileSystem(forPath: url.path), let n = attrs[.systemFreeSize] as? NSNumber else { return nil }
        return n.uint64Value
    }
    public static func hasReserve(at url: URL) -> Bool { available(at: url).map { $0 >= reserve } ?? false }
    public static func require(_ bytes: UInt64, at url: URL) throws {
        guard let free = available(at: url), free >= reserve, bytes <= free - reserve else { throw ArchiveError.invalid("Not enough disk space. The task stopped safely.") }
    }
    public static func requireStaging(_ bytes: UInt64, stage: URL, destination: URL) throws {
        let a = try FileManager.default.attributesOfFileSystem(forPath: stage.path)
        let b = try FileManager.default.attributesOfFileSystem(forPath: destination.path)
        let same = (a[.systemNumber] as? NSNumber) == (b[.systemNumber] as? NSNumber)
        let multiplied = bytes.multipliedReportingOverflow(by: same ? 2 : 1)
        guard !multiplied.overflow else { throw ArchiveError.invalid("Invalid uncompressed size.") }
        try require(multiplied.partialValue, at: stage)
        if !same { try require(bytes, at: destination) }
    }
}

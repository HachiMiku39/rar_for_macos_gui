import Foundation
import Darwin

public enum RARUtilities {
    private static func run(_ executable: String, _ arguments: [String], _ directory: URL,
                            password: String = "", runner: CLIRunner, update: @escaping (String, String) -> Void) async throws {
        try Task.checkCancellation()
        let result = try await runner.run(executable: executable, arguments: arguments, directory: directory,
                                          password: password, diskGuard: directory, update: update)
        if result.cancelled || Task.isCancelled { throw CancellationError() }
        guard result.status == 0 else {
            throw ArchiveError.details("RAR command failed ({0}). Check the task log.", [String(result.status)])
        }
    }
    public static func comment(_ archive: URL, executable: String, runner: CLIRunner, update: @escaping (String, String) -> Void) async throws -> String {
        let fm = FileManager.default
        let stage = try ExtractionStaging.create(in: fm.temporaryDirectory)
        defer { try? fm.removeItem(at: stage) }
        let file = stage.appendingPathComponent("comment.txt")
        try await run(executable, ["cw", "-cfg-", "-idq", "-p-", "-scfc", "--", archive.path, file.path], stage, runner: runner, update: update)
        guard fm.fileExists(atPath: file.path) else { return "" }
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let data = try input.read(upToCount: 65540) ?? Data()
        guard data.count <= 65539, var text = String(data: data, encoding: .utf8) else {
            throw ArchiveError.invalid("Cannot read this RAR comment.")
        }
        if text.hasPrefix("\u{feff}") { text.removeFirst() }
        return text
    }
    static func writeComment(_ text: String, to copy: URL, executable: String, runner: CLIRunner, update: @escaping (String, String) -> Void) async throws {
        guard text.utf8.count <= 65535, !text.contains("\0") else { throw ArchiveError.invalid("Invalid RAR comment.") }
        let dir = copy.deletingLastPathComponent()
        let file = dir.appendingPathComponent(UUID().uuidString + ".txt")
        try Data(text.utf8).write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }
        try await run(executable, ["c", "-cfg-", "-idq", "-p-", "-scfc", "-z" + file.path, "--", copy.path], dir, runner: runner, update: update)
        let stored = try await comment(copy, executable: executable, runner: runner, update: update)
        guard stored.replacingOccurrences(of: "\r\n", with: "\n") == text.replacingOccurrences(of: "\r\n", with: "\n") else {
            throw ArchiveError.invalid("The saved comment did not match. The original archive was not changed.")
        }
    }
    public static func repair(_ archive: URL, into destination: URL, executable: String, password: String,
                              runner: CLIRunner, update: @escaping (String, String) -> Void) async throws -> URL {
        let stage = try ExtractionStaging.create(in: destination)
        defer { try? FileManager.default.removeItem(at: stage) }
        let secret = try ArchiveCommands.passwordSwitch(password)
        try await run(executable, ["r", "-cfg-", "-o-", secret, "--", archive.path, stage.path + "/"], stage, password: password, runner: runner, update: update)
        let generated = try FileManager.default.contentsOfDirectory(at: stage, includingPropertiesForKeys: nil)
        guard generated.count == 1, let repaired = generated.first, repaired.pathExtension.lowercased() == "rar",
              let info = try ExtractionSafety.inspect(repaired), info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw ArchiveError.invalid("No repaired RAR was produced.")
        }
        try await run(executable, try ArchiveCommands.test(repaired, password: password, using: .rar), stage, password: password, runner: runner, update: update)
        try Task.checkCancellation()
        try ExtractionMerger.checkDirectory(destination)
        let output = destination.appendingPathComponent(repaired.lastPathComponent)
        guard renamex_np(repaired.path, output.path, UInt32(RENAME_EXCL)) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return output
    }
}

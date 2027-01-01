import Foundation
import XCTest
@testable import ArchiveCore

final class BrowserToolsTests: XCTestCase {
    private func file(_ path: String, _ size: String = "1", _ date: String = "") -> ArchiveEntry {
        ArchiveEntry(path: path, size: size, modified: date, isDirectory: false, isLink: false)
    }
    func testSummarySelectionAndNormalization() throws {
        let entries = [file("dir/日本語/é.txt", "14"), file("dir/2.mp4", "35000000000"), file("dirs/2.mp4", "13")]
        let stats = try ArchiveSummary(entries)
        XCTAssertEqual(stats.files, 3)
        XCTAssertTrue(stats.canExtract)
        XCTAssertEqual(stats.bytes, 35_000_000_027)
        XCTAssertEqual(ArchiveSummary.selectedBytes(["dir/", "dir/2.mp4"], in: entries), 35_000_000_014)
        XCTAssertEqual(ArchiveSummary.selectedBytes(["dir/日本語"], in: entries), 14)
        XCTAssertEqual(ArchiveSummary.selectedBytes([], in: entries), 0)
        XCTAssertThrowsError(try ArchiveSummary([file("é"), file("e\u{301}")]))
        XCTAssertFalse(try ArchiveSummary([file("/foo")]).canExtract)
        XCTAssertEqual(try ArchiveSummary([file("big", String(UInt64.max)), file("small")]).bytes, UInt64.max)
    }
    func testOrderingKeepsFoldersFirst() {
        let items = [file("a.txt", "20", "2025"), file("b.mp4", "100", "2024"), file("z/c")]
        func names(_ column: ArchiveSort.Column, _ order: SortOrder = .forward) -> [String] {
            ArchiveBrowser.children(items, directory: "", sort: .init(column, order: order)).map(\.path)
        }
        XCTAssertEqual(names(.path), ["z", "a.txt", "b.mp4"])
        XCTAssertEqual(names(.size), names(.path))
        XCTAssertEqual(names(.size, .reverse), ["z", "b.mp4", "a.txt"])
        XCTAssertEqual(names(.kind), names(.size, .reverse))
        XCTAssertEqual(names(.modified), names(.kind))
    }
    func testGroupingAndMissingVolume() throws {
        func path(_ name: String) -> URL { URL(fileURLWithPath: "/Volumes/Sample/" + name) }
        let input = ["a.7z.002", "b.zip.001", "a.7z.001", "else/a.7z.001", "b.zip.002", "set.part02.rar", "set.part01.rar", "r.r00", "r.rar", "z.z01", "z.zip"].map(path)
        let files = try ArchiveVolumes.grouped(input, exists: { _ in false })
        XCTAssertEqual(files, ["a.7z.001", "b.zip.001", "else/a.7z.001", "set.part01.rar", "r.rar", "z.zip"].map(path))
        XCTAssertEqual(files.map(BatchArchives.folderName), ["a","b","a","set","r","z"])
        XCTAssertThrowsError(try ArchiveVolumes.grouped([path("a.7z.003"), path("a.7z.001")], exists: { _ in false })) {
            XCTAssertTrue($0.localizedDescription.contains("a.7z.002"))
        }
        XCTAssertEqual(try ArchiveVolumes.grouped([path("b.zip.002")], exists: { $0 == path("b.zip.001") }), [path("b.zip.001")])
        let rar = (1...12).map { path("Docs.part\($0).rar") }
        XCTAssertEqual(try ArchiveVolumes.grouped(rar.reversed(), exists: { _ in false }), [rar[0]])
        XCTAssertFalse(ArchiveVolumes.recognizes(path("ordinary.txt")))
    }
    func testMissingVolumeDoesNotBlockOtherJobsAndCanBeRetried() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = ["a.7z.001", "a.7z.003", "b.zip"].map { dir.appendingPathComponent($0) }
        let jobs = ArchiveVolumes.sets(files).map { BatchArchive(volumes: $0) }
        var queue = await BatchArchives.execute(jobs, process: { $0.source }, diagnostics: { "stale" }, update: { _ in })
        XCTAssertEqual(queue.map(\.state), ["failed", "completed"])
        XCTAssertTrue(queue[0].detail.contains("a.7z.002"))
        XCTAssertTrue(queue[0].diagnostics.isEmpty)
        try Data().write(to: dir.appendingPathComponent("a.7z.002"))
        let retry = BatchArchives.prepare(&queue, failedOnly: true)
        let final = await BatchArchives.execute(retry, process: { $0.source }, update: { _ in })
        XCTAssertEqual(final.map(\.state), ["completed"])
        XCTAssertEqual(queue[1].destination, files[2])
    }
    func testDecoderMatchesReferenceAtChunkBoundaries() throws {
        let text = "Path = 文件/日本語-é-🎶 = file \nSize = 8\nModified = 2025-01-01\nEncrypted = +\n\nPath = folder\nFolder = +\n\nPath = link\nSymbolic Link = target\n\nPath = other\nComment = x\u{2028}Size = 3\n\nPath = last\nSize = 13"
        let raw = Data(text.utf8)
        for chunk in [1, 13, 63, 65536] {
            let decoder = ListingDecoder(backend: .sevenZip, limit: 5)
            for i in stride(from: 0, to: raw.count, by: chunk) {
                try decoder.feed(raw[i..<min(i + chunk, raw.count)])
            }
            try decoder.finish()
            XCTAssertEqual(decoder.entries, ArchiveCommands.parse(text, backend: .sevenZip))
            XCTAssertEqual(decoder.safetyFlags, ["Encrypted = +"])
        }
        let small = ListingDecoder(backend: .sevenZip, limit: 1)
        XCTAssertThrowsError(try small.feed(raw))
    }
}

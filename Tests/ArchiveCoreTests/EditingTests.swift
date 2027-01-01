import XCTest
@testable import ArchiveCore

final class EditingTests: XCTestCase {
    let fm = FileManager.default
    func root() throws -> URL {
        let url = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("ArchiveDesk-v7-test-" + UUID().uuidString)
        try fm.createDirectory(at: url, withIntermediateDirectories: false); return url
    }
    func testCapabilityAndNames() throws {
        let url = URL(fileURLWithPath: "/tmp/test.zip")
        XCTAssertNil(ArchiveEditor.refusal(url, listing: "Type = zip\nEncrypted = -"))
        for line in ["Encrypted = +", "Volumes = 2", "Multivolume = +", "Locked = +"] { XCTAssertNotNil(ArchiveEditor.refusal(url, listing: "Type = zip\n" + line)) }
        XCTAssertNotNil(ArchiveEditor.refusal(URL(fileURLWithPath: "/tmp/a.ipa"), listing: "Type = zip"))
        XCTAssertNotNil(ArchiveEditor.refusal(url, listing: "Type = 7z"))
        let a = ArchiveEntry(path: "dir/a.txt", size: "1", modified: "", isDirectory: false, isLink: false)
        let b = ArchiveEntry(path: "dir/b.txt", size: "1", modified: "", isDirectory: false, isLink: false)
        for name in ["../x", "x/y", "@list", "*.txt", "B.TXT", ".", "-bad"] { XCTAssertThrowsError(try ArchiveEditor.renameDestination(a.path, name: name, entries: [a, b])) }
        XCTAssertEqual(try ArchiveEditor.renameDestination(a.path, name: "新しい.txt", entries: [a, b]), "dir/新しい.txt")
    }
    func testMergePoliciesAndBackups() async throws {
        let r = try root(); defer { try? fm.removeItem(at: r) }
        for policy in ExtractionPolicy.allCases {
            let stage = r.appendingPathComponent("stage-" + policy.rawValue), dest = r.appendingPathComponent("dest-" + policy.rawValue)
            try fm.createDirectory(at: stage, withIntermediateDirectories: false); try fm.createDirectory(at: dest, withIntermediateDirectories: false)
            try Data("new".utf8).write(to: stage.appendingPathComponent("a.txt")); try Data("old".utf8).write(to: dest.appendingPathComponent("a.txt"))
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: dest.appendingPathComponent("a.txt").path)
            let report = try await ExtractionMerger.merge(from: stage, to: dest, policy: policy, conflict: { _ in .replace })
            switch policy {
            case .skip: XCTAssertEqual(report.skipped, 1); XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("a.txt")), "old")
            case .rename: XCTAssertEqual(report.renamed, 1); XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("a (2).txt")), "new")
            default:
                XCTAssertEqual(report.backups, 1); XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("a.txt")), "new")
                let backup = try XCTUnwrap(fm.contentsOfDirectory(at: dest, includingPropertiesForKeys: nil).first { $0.lastPathComponent.contains("ArchiveDesk-backup") })
                XCTAssertEqual(try String(contentsOf: backup), "old")
            }
        }
    }
    func testStagedConflictKeepsFileSavedDuringPrompt() async throws {
        let r = try root(); defer { try? fm.removeItem(at: r) }
        let stage = r.appendingPathComponent("stage"), dest = r.appendingPathComponent("dest")
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        try fm.createDirectory(at: dest, withIntermediateDirectories: false)
        let target = dest.appendingPathComponent("document.txt")
        try Data("archive".utf8).write(to: stage.appendingPathComponent("document.txt"))
        try Data("old".utf8).write(to: target)
        do {
            _ = try await ExtractionMerger.merge(from: stage, to: dest, policy: .ask) { _ in
                do { try Data("new".utf8).write(to: target, options: .atomic) }
                catch { XCTFail("Could not save the edited file: \(error)") }
                return .replace
            }
            XCTFail("Stale replacement accepted")
        } catch ArchiveError.invalid(let message) {
            XCTAssertEqual(message, "The destination changed while awaiting a conflict decision.")
        }
        XCTAssertEqual(try Data(contentsOf: target), Data("new".utf8))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dest.path), ["document.txt"])
    }

    func testUpdateSkipsNewerAndCancel() async throws {
        let r = try root(); defer { try? fm.removeItem(at: r) }
        let stage = r.appendingPathComponent("stage"), dest = r.appendingPathComponent("dest")
        try fm.createDirectory(at: stage, withIntermediateDirectories: false); try fm.createDirectory(at: dest, withIntermediateDirectories: false)
        try Data("incoming".utf8).write(to: stage.appendingPathComponent("a")); try Data("keep".utf8).write(to: dest.appendingPathComponent("a"))
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: stage.appendingPathComponent("a").path)
        let report = try await ExtractionMerger.merge(from: stage, to: dest, policy: .update, conflict: { _ in .cancel })
        XCTAssertEqual(report.skipped, 1)
        do { _ = try await ExtractionMerger.merge(from: stage, to: dest, policy: .ask, conflict: { _ in .cancel }); XCTFail() } catch is CancellationError {} catch { XCTFail("\(error)") }
        XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("a")), "keep")
    }
    func testMergeRefusesLinksAndDirectoryConflicts() async throws {
        let r = try root(); defer { try? fm.removeItem(at: r) }
        let stage = r.appendingPathComponent("stage"), dest = r.appendingPathComponent("dest")
        try fm.createDirectory(at: stage, withIntermediateDirectories: false); try fm.createDirectory(at: dest, withIntermediateDirectories: false)
        try Data("incoming".utf8).write(to: stage.appendingPathComponent("a"))
        try fm.createSymbolicLink(atPath: dest.appendingPathComponent("a").path, withDestinationPath: r.appendingPathComponent("nonexistent").path)
        do { _ = try await ExtractionMerger.merge(from: stage, to: dest, policy: .replace, conflict: { _ in .replace }); XCTFail() } catch {}
        XCTAssertFalse(fm.fileExists(atPath: r.appendingPathComponent("nonexistent").path))
        try fm.removeItem(at: dest.appendingPathComponent("a")); try fm.createDirectory(at: dest.appendingPathComponent("a"), withIntermediateDirectories: false)
        do { _ = try await ExtractionMerger.merge(from: stage, to: dest, policy: .replace, conflict: { _ in .replace }); XCTFail() } catch {}
    }
    func testRealArchiveEditsAndRollback() async throws {
        guard let seven = ProcessInfo.processInfo.environment["ARCHIVEDESK_TEST_7ZZ"], let rar = ProcessInfo.processInfo.environment["ARCHIVEDESK_TEST_RAR"] else { throw XCTSkip("Engines not configured") }
        let r = try root(); defer { try? fm.removeItem(at: r) }
        let input = r.appendingPathComponent("source"), added = r.appendingPathComponent("added.txt")
        try fm.createDirectory(at: input, withIntermediateDirectories: false)
        try Data("original".utf8).write(to: input.appendingPathComponent("one.txt")); try Data("retain".utf8).write(to: input.appendingPathComponent("keep.txt")); try Data("new".utf8).write(to: added)
        try Data("package".utf8).write(to: input.appendingPathComponent("AndroidManifest.xml"))
        let disguised = r.appendingPathComponent("package.zip")
        _ = try await CLIRunner().run(executable: seven, arguments: ["a", "-tzip", disguised.path, "AndroidManifest.xml"], directory: input) { _, _ in }
        let untouched = try ArchiveEditor.digest(disguised)
        do { _ = try await ArchiveEditor.apply(.add([added]), archive: disguised, sevenZip: seven, rar: rar, runner: CLIRunner()) { _, _ in }; XCTFail() } catch {}
        XCTAssertEqual(try ArchiveEditor.digest(disguised), untouched)
        for ext in ["zip", "7z", "rar"] {
            let archive = r.appendingPathComponent("test." + ext)
            var options = CreationOptions(); options.format = ext == "rar" ? .rar : ext == "zip" ? .zip : .sevenZip
            let args = try ArchiveCommands.create(output: archive, inputs: [input.appendingPathComponent("one.txt"), input.appendingPathComponent("keep.txt")], password: "", headers: false, volumeMB: 0, recovery: 0, options: options)
            XCTAssertFalse(args.contains("-p-"))
            let created = try await CLIRunner().run(executable: ext == "rar" ? rar : seven, arguments: args, directory: input) { _, _ in }
            XCTAssertEqual(created.status, 0)
            let original = try ArchiveEditor.digest(archive)
            let backup = try await ArchiveEditor.apply(.add([added]), archive: archive, sevenZip: seven, rar: rar, runner: CLIRunner()) { _, _ in }
            XCTAssertEqual(try ArchiveEditor.digest(backup), original)
            _ = try await ArchiveEditor.apply(.rename("one.txt", "renamed.txt"), archive: archive, sevenZip: seven, rar: rar, runner: CLIRunner()) { _, _ in }
            _ = try await ArchiveEditor.apply(.delete(["added.txt"]), archive: archive, sevenZip: seven, rar: rar, runner: CLIRunner()) { _, _ in }
            let listing = try await CLIRunner().run(executable: seven, arguments: ArchiveCommands.list(archive, password: "", using: .sevenZip)) { _, _ in }
            XCTAssertEqual(Set(listing.archiveEntries(backend: .sevenZip).map(\.path)), ["renamed.txt", "keep.txt"])
            let before = try ArchiveEditor.digest(archive)
            do { _ = try await ArchiveEditor.apply(.rename("renamed.txt", "keep.txt"), archive: archive, sevenZip: seven, rar: rar, runner: CLIRunner()) { _, _ in }; XCTFail() } catch {}
            XCTAssertEqual(try ArchiveEditor.digest(archive), before)
            do { _ = try await ArchiveEditor.apply(.delete(["renamed.txt", "keep.txt"]), archive: archive, sevenZip: seven, rar: rar, runner: CLIRunner()) { _, _ in }; XCTFail() } catch {}
            XCTAssertEqual(try ArchiveEditor.digest(archive), before)
            if ext == "rar" {
                do { _ = try await ArchiveEditor.apply(.rename("renamed.txt", "failed.txt"), archive: archive, sevenZip: seven, rar: "/usr/bin/false", runner: CLIRunner()) { _, _ in }; XCTFail() } catch {}
                XCTAssertEqual(try ArchiveEditor.digest(archive), before)
            }
            let folder = r.appendingPathComponent("nested-" + ext)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data("nested".utf8).write(to: folder.appendingPathComponent("child.txt"))
            _ = try await ArchiveEditor.apply(.add([folder]), archive: archive, sevenZip: seven, rar: rar, runner: CLIRunner()) { _, _ in }
            _ = try await ArchiveEditor.apply(.delete([folder.lastPathComponent]), archive: archive, sevenZip: seven, rar: rar, runner: CLIRunner()) { _, _ in }
            let final = try await CLIRunner().run(executable: seven, arguments: ArchiveCommands.list(archive, password: "", using: .sevenZip)) { _, _ in }
            XCTAssertEqual(Set(final.archiveEntries(backend: .sevenZip).filter { !$0.isDirectory }.map(\.path)), ["renamed.txt", "keep.txt"])
        }
    }
    func testCancelledEditKeepsOriginal() async throws {
        let r = try root(); defer { try? fm.removeItem(at: r) }
        let archive = r.appendingPathComponent("a.zip"); try Data("unchanged".utf8).write(to: archive)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await ArchiveEditor.apply(.delete(["a"]), archive: archive, sevenZip: "/usr/bin/false", rar: "/usr/bin/false", runner: CLIRunner()) { _, _ in }
        }
        do { _ = try await task.value; XCTFail() } catch is CancellationError {} catch { XCTFail("\(error)") }
        XCTAssertEqual(try String(contentsOf: archive), "unchanged")
    }

    func testEditRefusesSameContentSavedAsNewFile() async throws {
        guard let seven = ProcessInfo.processInfo.environment["ARCHIVEDESK_TEST_7ZZ"] else { throw XCTSkip("7-Zip not configured") }
        let r = try root(); defer { try? fm.removeItem(at: r) }
        let archive = r.appendingPathComponent("example.zip"), saved = r.appendingPathComponent("saved.zip")
        for name in ["one.txt", "two.txt"] { try Data(name.utf8).write(to: r.appendingPathComponent(name)) }
        let created = try await CLIRunner().run(executable: seven, arguments: ["a", "-tzip", archive.path, "one.txt", "two.txt"], directory: r) { _, _ in }
        XCTAssertEqual(created.status, 0)
        try fm.copyItem(at: archive, to: saved)
        let savedInfo = try XCTUnwrap(ExtractionSafety.inspect(saved))
        let hash = try ArchiveEditor.digest(saved)
        do {
            _ = try await ArchiveEditor.apply(.delete(["two.txt"]), archive: archive, sevenZip: seven, rar: "", runner: CLIRunner()) { _, _ in
                // Simulate another editor saving the same bytes with atomic replacement.
                if self.fm.fileExists(atPath: saved.path) { XCTAssertEqual(rename(saved.path, archive.path), 0) }
            }
            XCTFail("An edit must retain the version saved by the other editor")
        } catch ArchiveError.invalid { }
        XCTAssertEqual(try ExtractionSafety.inspect(archive)?.st_ino, savedInfo.st_ino)
        XCTAssertEqual(try ArchiveEditor.digest(archive), hash)
        XCTAssertFalse(try fm.contentsOfDirectory(atPath: r.path).contains { $0.contains("ArchiveDesk") })
    }

    func testEditPublicationFailureRestoresOriginal() throws {
        let r = try root(); defer { try? fm.removeItem(at: r) }
        let archive = r.appendingPathComponent("example.zip")
        try Data("original".utf8).write(to: archive)
        let original = try XCTUnwrap(ExtractionSafety.inspect(archive))
        XCTAssertThrowsError(try ArchiveEditor.publishEditedCopy(r.appendingPathComponent("missing"), to: archive, original: original))
        XCTAssertEqual(try ExtractionSafety.inspect(archive)?.st_ino, original.st_ino)
        XCTAssertEqual(try Data(contentsOf: archive), Data("original".utf8))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: r.path), ["example.zip"])
    }

    func testEditRejectsHardLinkedOriginalBeforeLaunchingEngine() async throws {
        let r = try root(); defer { try? fm.removeItem(at: r) }
        let archive = r.appendingPathComponent("example.zip"), alias = r.appendingPathComponent("alias.zip")
        try Data("original".utf8).write(to: archive)
        try fm.linkItem(at: archive, to: alias)
        do {
            _ = try await ArchiveEditor.apply(.delete(["a"]), archive: archive, sevenZip: "", rar: "", runner: CLIRunner()) { _, _ in }
            XCTFail("Editing must not treat another hard link as an independent backup")
        } catch ArchiveError.invalid(let message) { XCTAssertEqual(message, "Choose a regular file, not a link or device.") }
        XCTAssertEqual(try ExtractionSafety.inspect(archive)?.st_nlink, 2)
        XCTAssertEqual(try Data(contentsOf: alias), Data("original".utf8))
    }

    func testPublishNewArchiveMovesInodeAndRefusesExistingName() async throws {
        let r = try root(); defer { try? fm.removeItem(at: r) }
        let stage = try ExtractionStaging.create(in: r)
        let source = stage.appendingPathComponent("archive.zip"), target = r.appendingPathComponent("archive.zip")
        try Data("ready".utf8).write(to: source)
        let original = try XCTUnwrap(ExtractionSafety.inspect(source))
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try ExtractionSafety.publishNewArchive(source, to: target) { _, _ in XCTFail("Cancelled output committed") }
        }
        do { try await cancelled.value; XCTFail() } catch is CancellationError {}
        XCTAssertFalse(fm.fileExists(atPath: target.path))
        var completed = false
        try ExtractionSafety.publishNewArchive(source, to: target) { done, total in
            XCTAssertEqual(done, 5); XCTAssertEqual(total, done); completed = true
        }
        XCTAssertTrue(completed)
        XCTAssertEqual(try ExtractionSafety.inspect(target)?.st_ino, original.st_ino)
        XCTAssertFalse(fm.fileExists(atPath: source.path))
        try Data("next".utf8).write(to: source)
        XCTAssertThrowsError(try ExtractionSafety.publishNewArchive(source, to: target) { _, _ in XCTFail() })
        XCTAssertEqual(try Data(contentsOf: target), Data("ready".utf8))
        XCTAssertEqual(try Data(contentsOf: source), Data("next".utf8))
    }

    func testLargeSelectedExtractionAndFolderDeletion() async throws {
        guard let seven = ProcessInfo.processInfo.environment["ARCHIVEDESK_TEST_7ZZ"] else { throw XCTSkip("7-Zip not configured") }
        let r = try root(); defer { try? fm.removeItem(at: r) }
        let archive = r.appendingPathComponent("large.zip"), images = r.appendingPathComponent("images")
        let runner = CLIRunner(), log: (String, String) -> Void = { _, _ in }
        try fm.createDirectory(at: images, withIntermediateDirectories: false)
        // More than 1 MiB of path operands, even with only a single directory selected for deletion.
        let prefix = String(repeating: "example-", count: 22)
        let names = (0..<6000).map { prefix + String($0) + ".jpg" }
        for name in names { try Data().write(to: images.appendingPathComponent(name)) }
        try Data("keep".utf8).write(to: r.appendingPathComponent("readme"))
        let made = try await runner.run(executable: seven, arguments: ["a", "-tzip", "-mx=0", "--", archive.path, "images", "readme"], directory: r, update: log)
        XCTAssertEqual(made.status, 0)
        let args = try ArchiveCommands.list(archive, password: "", using: .sevenZip)
        let rows = try await runner.run(executable: seven, arguments: args, update: log).archiveEntries(backend: .sevenZip)
        let stage = try ExtractionStaging.create(in: r)
        let selection = names.map { "images/" + $0 }
        XCTAssertGreaterThan(selection.reduce(0) { $0 + $1.utf8.count }, 1_048_576)
        try await ExtractionStaging.extract(archive, entries: rows, stage: stage, destination: r, selected: selection,
                                            engine: seven, password: "", encoding: .auto, runner: runner, update: log)
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: stage.appendingPathComponent("images").path)), Set(names))
        XCTAssertFalse(fm.fileExists(atPath: stage.appendingPathComponent("readme").path))
        let before = try ArchiveEditor.digest(archive)
        let backup = try await ArchiveEditor.apply(.delete(["images"]), archive: archive, sevenZip: seven, rar: "", runner: runner, update: log)
        XCTAssertEqual(try ArchiveEditor.digest(backup), before)
        let after = try await runner.run(executable: seven, arguments: args, update: log).archiveEntries(backend: .sevenZip)
        XCTAssertEqual(after.map(\.path), ["readme"])
    }

    func testLargeCreationListsAndSelectiveDeletion() async throws {
        guard let seven = ProcessInfo.processInfo.environment["ARCHIVEDESK_TEST_7ZZ"] else { throw XCTSkip("7-Zip not configured") }
        let rar = ProcessInfo.processInfo.environment["ARCHIVEDESK_TEST_RAR"]
        let r = try root(); defer { try? fm.removeItem(at: r) }
        let source = r.appendingPathComponent("input")
        try fm.createDirectory(at: source, withIntermediateDirectories: false)
        let prefix = String(repeating: "docs-", count: 36)
        let names = (0..<750).map { prefix + String($0) } + [" leading", "trailing ", "a \" b", "中文-日本語", "keep"]
        let inputs = names.map { source.appendingPathComponent($0) }
        for file in inputs { try Data("x".utf8).write(to: file) }
        try Data().write(to: source.appendingPathComponent("unselected"))
        let runner = CLIRunner(), log: (String, String) -> Void = { _, _ in }
        for format in [CreationFormat.tar, .sevenZip, .zip, .rar] where format != .rar || rar != nil {
            var options = CreationOptions(); options.format = format; options.level = 0
            let target = r.appendingPathComponent("archive." + format.rawValue)
            var stageInode: ino_t?
            _ = try await ArchiveCreator.create(output: target, inputs: inputs, password: "", headers: false, volumeMB: 0,
                recovery: 0, options: options, executable: format == .rar ? (rar ?? "") : seven, runner: runner,
                phase: { phase, fraction in
                    if phase == "Publishing files", fraction == nil,
                       let dir = try? self.fm.contentsOfDirectory(at: r, includingPropertiesForKeys: nil).first(where: { $0.lastPathComponent.hasPrefix(".ArchiveDesk-create-") }) {
                        stageInode = try? ExtractionSafety.inspect(dir.appendingPathComponent(target.lastPathComponent))?.st_ino
                    }
                }, update: log)
            XCTAssertEqual(try ExtractionSafety.inspect(target)?.st_ino, try XCTUnwrap(stageInode))
            let args = try ArchiveCommands.list(target, password: "", using: .sevenZip)
            let rows = try await runner.run(executable: seven, arguments: args, update: log).archiveEntries(backend: .sevenZip)
            XCTAssertEqual(Set(rows.map(\.path)), Set(names), format.rawValue)
            if format.isTar { continue }
            _ = try await ArchiveEditor.apply(.delete(Array(names.dropLast())), archive: target, sevenZip: seven, rar: rar ?? "", runner: runner, update: log)
            let after = try await runner.run(executable: seven, arguments: args, update: log).archiveEntries(backend: .sevenZip)
            XCTAssertEqual(after.map(\.path), ["keep"], format.rawValue)
        }
    }

    func testSelectionMatchesVirtualParentsAndRejectsMissingItems() throws {
        let entries = ["dir/nested/a", "dir/b", "directory/c"].map {
            ArchiveEntry(path: $0, size: "10", modified: "", isDirectory: false, isLink: false)
        }
        let paths = try ArchiveSelection.paths(["dir/", "dir/nested/a", "dir/b"])
        XCTAssertEqual(try ArchiveSelection.match(entries, selection: paths).map(\.path), ["dir/nested/a", "dir/b"])
        XCTAssertThrowsError(try ArchiveSelection.match(entries, selection: ["dir", "missing"]))
    }

    func testCommentRefusesZIPAndPreservesOriginal() async throws {
        guard let seven = ProcessInfo.processInfo.environment["ARCHIVEDESK_TEST_7ZZ"] else { throw XCTSkip("7-Zip not configured") }
        let r = try root(); defer { try? fm.removeItem(at: r) }
        let archive = r.appendingPathComponent("normal.zip"), source = r.appendingPathComponent("note.txt")
        let runner = CLIRunner(), log: (String, String) -> Void = { _, _ in }
        try Data("note".utf8).write(to: source)
        let created = try await runner.run(executable: seven, arguments: ["a", "-tzip", "--", archive.path, source.lastPathComponent], directory: r, update: log)
        XCTAssertEqual(created.status, 0)
        let original = try ArchiveEditor.digest(archive)
        do {
            _ = try await ArchiveEditor.apply(.comment("not a RAR"), archive: archive, sevenZip: seven, rar: "", runner: runner, update: log)
            XCTFail("Allowed RAR comment command on ZIP")
        } catch ArchiveError.invalid(let message) { XCTAssertEqual(message, "Archive comments require a RAR archive.") }
        XCTAssertEqual(try ArchiveEditor.digest(archive), original)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: r.path).count, 2)
    }

    func testRealRARRepairRecoversDamagedDataAndKeepsBothOriginalAndExistingOutput() async throws {
        guard let rar = ProcessInfo.processInfo.environment["ARCHIVEDESK_TEST_RAR"] else { throw XCTSkip("RAR not configured") }
        let r = try root(); defer { try? fm.removeItem(at: r) }
        let source = r.appendingPathComponent("data.bin"), archive = r.appendingPathComponent("sample.rar")
        let output = r.appendingPathComponent("repaired")
        try fm.createDirectory(at: output, withIntermediateDirectories: false)
        try Data(repeating: 0x54, count: 512 * 1024).write(to: source)
        let runner = CLIRunner(), log: (String, String) -> Void = { _, _ in }
        var options = CreationOptions(); options.level = 0
        _ = try await ArchiveCreator.create(output: archive, inputs: [source], password: "", headers: false, volumeMB: 0,
                                            recovery: 5, options: options, executable: rar, runner: runner, update: log)
        let pristine = try ArchiveEditor.digest(archive)
        let file = try FileHandle(forWritingTo: archive)
        try file.seek(toOffset: 2048)
        try file.write(contentsOf: Data("damaged".utf8)); try file.close()
        let damaged = try ArchiveEditor.digest(archive)
        XCTAssertNotEqual(pristine, damaged)
        let test = try await runner.run(executable: rar, arguments: ArchiveCommands.test(archive, password: "", using: .rar), update: log)
        XCTAssertNotEqual(test.status, 0)
        let repaired = try await RARUtilities.repair(archive, into: output, executable: rar, password: "", runner: runner, update: log)
        XCTAssertEqual(try ArchiveEditor.digest(archive), damaged)
        XCTAssertEqual(try ArchiveEditor.digest(repaired), pristine)
        try Data("existing".utf8).write(to: repaired)
        do {
            _ = try await RARUtilities.repair(archive, into: output, executable: rar, password: "", runner: runner, update: log)
            XCTFail("Repair replaced an existing file")
        } catch let error as POSIXError { XCTAssertEqual(error.code, .EEXIST) }
        XCTAssertEqual(try Data(contentsOf: repaired), Data("existing".utf8))
        XCTAssertEqual(try ArchiveEditor.digest(archive), damaged)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: output.path), [repaired.lastPathComponent])
    }

    func testRARCommentRoundTripAndBackups() async throws {
        guard let seven = ProcessInfo.processInfo.environment["ARCHIVEDESK_TEST_7ZZ"],
              let rar = ProcessInfo.processInfo.environment["ARCHIVEDESK_TEST_RAR"] else { throw XCTSkip("Engines not configured") }
        let r = try root(); defer { try? fm.removeItem(at: r) }
        let archive = r.appendingPathComponent("memo.rar"), source = r.appendingPathComponent("data.txt")
        let runner = CLIRunner(), log: (String, String) -> Void = { _, _ in }
        try Data("keep this".utf8).write(to: source)
        _ = try await ArchiveCreator.create(output: archive, inputs: [source], password: "", headers: false, volumeMB: 0,
                                            recovery: 0, options: CreationOptions(), executable: rar, runner: runner, update: log)
        let initial = try await RARUtilities.comment(archive, executable: rar, runner: runner, update: log)
        XCTAssertEqual(initial, "")
        for text in ["共享归档 📦\n日本語", "Updated comment", ""] {
            let original = try ArchiveEditor.digest(archive)
            let backup = try await ArchiveEditor.apply(.comment(text), archive: archive, sevenZip: seven, rar: rar, runner: runner, update: log)
            XCTAssertEqual(try ArchiveEditor.digest(backup), original)
            let read = try await RARUtilities.comment(archive, executable: rar, runner: runner, update: log)
            XCTAssertEqual(read.replacingOccurrences(of: "\r\n", with: "\n"), text)
        }
        let original = try ArchiveEditor.digest(archive)
        do {
            _ = try await ArchiveEditor.apply(.comment(String(repeating: "x", count: 65536)), archive: archive, sevenZip: seven, rar: rar, runner: runner, update: log)
            XCTFail("Saved an oversized comment")
        } catch ArchiveError.invalid(let message) { XCTAssertEqual(message, "Invalid RAR comment.") }
        XCTAssertEqual(try ArchiveEditor.digest(archive), original)
    }

    func testOperandListRemovedWhenCancelled() async throws {
        let paths = (0..<1000).map { "./" + String(repeating: "long", count: 45) + String($0) }
        var listURL: URL?
        do {
            _ = try await ArchivePathLists.run(["a", "-tzip", "--", "out.zip"] + paths, operandCount: paths.count, format: .zip) { command in
                let flag = try XCTUnwrap(command.first { $0.hasPrefix("-i@") })
                let list = URL(fileURLWithPath: String(flag.dropFirst(3)))
                listURL = list
                XCTAssertTrue(self.fm.fileExists(atPath: list.path))
                throw CancellationError()
            }
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        let list = try XCTUnwrap(listURL)
        XCTAssertFalse(fm.fileExists(atPath: list.deletingLastPathComponent().path))
    }

    func testStagedLiteralSelectionWithZIPAndEncodingAdapter() async throws {
        guard let seven = ProcessInfo.processInfo.environment["ARCHIVEDESK_TEST_7ZZ"] else { throw XCTSkip("7-Zip not configured") }
        let r = try root(); defer { try? fm.removeItem(at: r) }
        let source = r.appendingPathComponent("src"), archive = r.appendingPathComponent("literal.zip")
        try fm.createDirectory(at: source, withIntermediateDirectories: false)
        let names = ["@items", " a ? *.txt ", " quote \"literal\" ", "skip.txt"]
        for name in names { try Data(name.utf8).write(to: source.appendingPathComponent(name)) }
        let runner = CLIRunner(), log: (String, String) -> Void = { _, _ in }
        let made = try await runner.run(executable: seven, arguments: ["a", "-tzip", "--", archive.path, "."], directory: source, update: log)
        XCTAssertEqual(made.status, 0)
        for encoding in [ZIPNameEncoding.auto, .gb18030] {
            if encoding != .auto && ProcessInfo.processInfo.environment["ARCHIVEDESK_TEST_ZIP_HELPER"] == nil { continue }
            let stage = try ExtractionStaging.create(in: r)
            let args = try ArchiveCommands.list(archive, password: "", using: .sevenZip, encoding: encoding)
            let rows = try await runner.run(executable: seven, arguments: args, update: log).archiveEntries(backend: .sevenZip)
            let selection = Array(names.dropLast())
            try await ExtractionStaging.extract(archive, entries: rows, stage: stage, destination: r, selected: selection,
                                                engine: seven, password: "", encoding: encoding, runner: runner, update: log)
            XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: stage.path)), Set(selection))
        }
    }
}

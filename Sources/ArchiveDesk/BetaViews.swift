import SwiftUI
import AppKit
#if canImport(ArchiveCore)
import ArchiveCore
#endif

struct BatchQueueView: View {
    var closeWindow: (() -> Void)? = nil
    @EnvironmentObject var model: Model
    @EnvironmentObject var language: AppLanguage
    @Environment(\.dismiss) var dismiss
    @State private var secret = ""
    @State private var encoding: ZIPNameEncoding = .auto
    private func badgeColor(_ state: String) -> Color {
        switch state {
        case "completed": return .green
        case "failed": return .red
        case "running": return .accentColor
        case "cancelled": return .orange
        default: return .secondary
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                if let finder = model.finderDestination, let first = model.queue.first {
                    Label(language.text(finder == .here ? "Extract Here" : "Extract to Named Folder"), systemImage: "folder")
                        .font(.title2.weight(.semibold))
                    Text(language.text(finder == .here
                        ? "Extract into {0}. Staging is enabled. Existing files will be skipped."
                        : "Create a folder for each archive in {0}. Staging is enabled. Existing files will be skipped.",
                        first.source.deletingLastPathComponent().path))
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                } else {
                    Label(language.text("Batch extraction queue"), systemImage: "tray.full").font(.title2.weight(.semibold))
                    Text(language.text("Each archive uses a same-name folder. Selected parts are grouped automatically. Missing volumes or failures do not stop other archives.")).font(.caption).foregroundStyle(.secondary)
                }
            }
            List {
                ForEach(Array(model.queue.enumerated()), id: \.element.id) { index, job in
                    HStack(spacing: 10) {
                        Image(systemName: "doc.zipper").foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text(job.source.lastPathComponent).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                                Text(language.text(job.state))
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 7).padding(.vertical, 2)
                                    .background(badgeColor(job.state).opacity(0.14), in: Capsule())
                                    .foregroundStyle(badgeColor(job.state))
                            }
                            if !job.detail.isEmpty { Text(job.archiveError.map { language.message($0) } ?? language.text(job.detail)).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
                            if !job.diagnostics.isEmpty {
                                DisclosureGroup(language.text("Diagnostics")) {
                                    Text(verbatim: job.diagnostics)
                                        .font(.caption.monospaced()).textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }.font(.caption)
                            }
                        }
                        Spacer()
                        if let destination = job.destination { Button(language.text("Show in Finder")) { NSWorkspace.shared.activateFileViewerSelecting([destination]) } }
                        if !model.queueRunning {
                            Button { if index > 0 { model.queue.swapAt(index, index - 1) } } label: { Image(systemName: "arrow.up") }.buttonStyle(.borderless).disabled(index == 0)
                            Button { model.queue.remove(at: index) } label: { Image(systemName: "minus.circle") }.buttonStyle(.borderless).foregroundStyle(.secondary)
                        }
                    }.padding(.vertical, 2)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.separator.opacity(0.45)))
            VStack(alignment: .leading, spacing: 10) {
                if model.finderDestination == nil {
                    Picker(language.text("Existing files"), selection: $model.extractionPolicy) {
                        ForEach(ExtractionPolicy.allCases, id: \.self) { Text(language.text($0.rawValue)).tag($0) }
                    }.disabled(model.queueRunning || !model.extractionUseStaging)
                }
                if model.finderDestination == nil && !model.extractionUseStaging {
                    Text(language.text("Direct mode asks before replacing existing files and keeps originals as backups. Failed or cancelled tasks may leave incomplete files."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Picker(language.text("ZIP filename encoding"), selection: $encoding) {
                    ForEach(ZIPNameEncoding.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.disabled(model.queueRunning)
                SecureField(language.text("Password for this batch (not saved)"), text: $secret).textFieldStyle(.roundedBorder).disabled(model.queueRunning)
            }
            .padding(14)
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            if model.queueRunning {
                VStack(alignment: .leading, spacing: 6) {
                    BatchProgressSummary(counts: model.batchCounts)
                    Text(model.status).font(.caption).lineLimit(1)
                    if let progress = model.progress { ProgressView(value: progress) } else { ProgressView().progressViewStyle(.linear) }
                }
            }
            HStack {
                Button(language.text("Close")) {
                    if let closeWindow { closeWindow() } else { dismiss() }
                }.keyboardShortcut(.cancelAction).disabled(closeWindow != nil && model.queueRunning)
                Spacer()
                if model.queueRunning {
                    TaskPauseButton()
                    Button(language.text("Cancel entire queue")) { model.cancelCurrentTask() }.disabled(model.cancellingTask)
                } else {
                    if model.queue.contains(where: { $0.state == "failed" }) {
                        Button(language.text("Retry failed…")) {
                            model.startBatch(secret: secret, encoding: encoding, failedOnly: true)
                            secret = ""
                        }.disabled(model.busy)
                    }
                    Button(language.text(model.finderDestination.map { $0 == .here ? "Extract Here" : "Extract to Named Folder" } ?? "Start queue…")) { model.startBatch(secret: secret, encoding: encoding); secret = "" }
                        .buttonStyle(.borderedProminent).disabled(model.busy || model.queue.isEmpty)
                }
            }
        }.padding(22)
    }
}

struct ChecksumRow: Identifiable {
    let id = UUID()
    let file: String
    let algorithm: ChecksumAlgorithm
    let digest: String
    let state: String
}
@MainActor final class ChecksumModel: ObservableObject {
    @Published var rows: [ChecksumRow] = []
    @Published var busy = false
    @Published var fraction: Double = 0
    @Published var current = ""
    @Published var error: String?
    private var task: Task<Void, Never>?
    private var currentFileID: UUID?
    func cancel() { task?.cancel() }
    func calculate(algorithm: ChecksumAlgorithm) {
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = true; panel.canChooseDirectories = false
        guard !busy, panel.runModal() == .OK else { return }
        start(panel.urls.map { ($0, algorithm, Optional<String>.none) })
    }
    func importList() {
        guard !busy else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let file = panel.url else { return }
        do {
            let records = try FileChecksums.manifest(LanguagePack.readFile(file))
            let folder = NSOpenPanel(); folder.canChooseFiles = false; folder.canChooseDirectories = true
            folder.message = AppLanguage.shared.text("Choose the root folder for relative checksum paths.")
            guard folder.runModal() == .OK, let root = folder.url else { return }
            // Validate every parent before reading anything. Final files are opened no-follow.
            let files = try records.map { (try FileChecksums.target($0, root: root), $0.algorithm, Optional($0.expected)) }
            start(files)
        } catch { self.error = AppLanguage.shared.message(error) }
    }
    private func start(_ files: [(URL, ChecksumAlgorithm, String?)]) {
        rows = []; busy = true; fraction = 0; error = nil
        task = Task {
            defer { currentFileID = nil; busy = false }
            for (url, algorithm, expected) in files {
                if Task.isCancelled { current = AppLanguage.shared.text("Cancelled"); break }
                let fileID = UUID()
                currentFileID = fileID; current = url.lastPathComponent; fraction = 0
                do {
                    let work = Task.detached(priority: .utility) {
                        try FileChecksums.digest(url, algorithm: algorithm) { done, total in
                            Task { @MainActor in
                                guard self.currentFileID == fileID else { return }
                                self.fraction = max(self.fraction, total == 0 ? 1 : min(1, Double(done) / Double(total)))
                            }
                        }
                    }
                    let digest = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
                    rows.append(.init(file: url.path, algorithm: algorithm, digest: digest, state: expected.map { $0 == digest ? "Match" : "Mismatch" } ?? "Calculated"))
                } catch is CancellationError { current = AppLanguage.shared.text("Cancelled"); break }
                catch { rows.append(.init(file: url.path, algorithm: algorithm, digest: "", state: AppLanguage.shared.message(error))) }
            }
        }
    }
    func copy() {
        let text = rows.filter { !$0.digest.isEmpty }.map { "\($0.algorithm.rawValue)  \($0.digest)  \($0.file)" }.joined(separator: "\n")
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
    }
}

struct ChecksumView: View {
    @EnvironmentObject var language: AppLanguage
    @Environment(\.dismiss) var dismiss
    @StateObject private var model = ChecksumModel()
    @State private var algorithm: ChecksumAlgorithm = .sha256
    @State private var expected = ""
    private func stateColor(_ state: String) -> Color {
        switch state {
        case "Match": return .green
        case "Mismatch": return .red
        case "Calculated": return .accentColor
        default: return .orange
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(language.text("File checksums"), systemImage: "checkmark.shield").font(.title2.weight(.semibold))
            HStack {
                Picker(language.text("Algorithm"), selection: $algorithm) { ForEach(ChecksumAlgorithm.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.frame(width: 210)
                Button(language.text("Choose files…")) { expected = ""; model.calculate(algorithm: algorithm) }.buttonStyle(.borderedProminent)
                Button(language.text("Import checksum list…")) { expected = ""; model.importList() }
            }.disabled(model.busy)
            Text(language.text("GNU SHA-256 / MD5 lists: hash, two spaces, relative filename. MD5 is for compatibility, not security authentication.")).font(.caption).foregroundStyle(.secondary)
            List(model.rows) { row in
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(row.file).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(row.algorithm.rawValue + " · " + language.text(row.state))
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(stateColor(row.state).opacity(0.14), in: Capsule())
                            .foregroundStyle(stateColor(row.state))
                    }
                    HStack {
                        Text(row.digest).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                        Spacer()
                        if !row.digest.isEmpty {
                            Button { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(row.digest, forType: .string) } label: { Image(systemName: "doc.on.doc") }
                                .buttonStyle(.borderless)
                                .help(language.text("Copy results"))
                        }
                    }
                }.padding(.vertical, 3)
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.separator.opacity(0.45)))
            if model.rows.count == 1, let row = model.rows.first, !row.digest.isEmpty {
                HStack(spacing: 10) {
                    TextField(language.text("Paste expected checksum"), text: $expected).textFieldStyle(.roundedBorder)
                    if !expected.isEmpty {
                        let normalized = FileChecksums.normalized(expected, algorithm: row.algorithm)
                        let label = normalized == nil ? "Invalid checksum" : normalized == row.digest ? "Match" : "Mismatch"
                        let matched = normalized == row.digest
                        Label(language.text(label), systemImage: matched ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(matched ? .green : .red)
                    }
                }
            }
            if model.busy { Text(model.current).font(.caption).lineLimit(1); ProgressView(value: model.fraction) }
            if let error = model.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Button(language.text("Copy results")) { model.copy() }.disabled(model.rows.isEmpty)
                Spacer()
                if model.busy { Button(language.text("Cancel")) { model.cancel() } }
                Button(language.text("Close")) { model.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(22).onDisappear { model.cancel() }
    }
}

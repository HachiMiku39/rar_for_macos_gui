import SwiftUI
import AppKit
#if canImport(ArchiveCore)
import ArchiveCore
#endif

/// A separate, non-modal panel: never competes with the create/extract/queue sheets.
@MainActor final class TaskProgressWindowController {
    private weak var model: Model?
    private var panel: NSPanel?
    init(model: Model) { self.model = model }
    var isVisible: Bool { panel?.isVisible == true }
    func show() {
        guard let model else { return }
        if panel == nil {
            let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 650, height: 460),
                                 styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: false)
            window.identifier = NSUserInterfaceItemIdentifier("ArchiveDesk.TaskProgress")
            window.contentMinSize = NSSize(width: 520, height: 320)
            window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false
            window.isFloatingPanel = false
            window.level = .normal
            window.worksWhenModal = true
            window.contentView = NSHostingView(rootView: TaskProgressView()
                .environmentObject(model).environmentObject(model.language))
            window.center()
            panel = window
        }
        refreshTitle()
        panel?.makeKeyAndOrderFront(nil)
    }
    func hide() { panel?.orderOut(nil) }
    func refreshTitle() {
        guard let model else { return }
        panel?.title = model.language.text("Task progress") + " — " + model.language.text(model.taskTitle)
    }
}

struct TaskProgressView: View {
    @EnvironmentObject var model: Model
    @EnvironmentObject var language: AppLanguage
    private var stateIcon: String {
        if model.busy { return model.pausedTask ? "pause.circle" : model.cancellingTask ? "stop.circle" : "waveform.path.ecg" }
        switch model.taskResult {
        case "completed": return "checkmark.circle.fill"
        case "failed": return "exclamationmark.triangle.fill"
        default: return "stop.circle"
        }
    }
    private var stateColor: Color {
        if model.busy { return .accentColor }
        switch model.taskResult {
        case "completed": return .green
        case "failed": return .orange
        default: return .secondary
        }
    }
    private var statusDetail: String? {
        let status = language.text(model.status)
        let title = language.text(model.taskTitle)
        guard !status.isEmpty, status != title, status != language.text("{0} · Done", title) else { return nil }
        return status
    }
    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 10) {
                        Image(systemName: stateIcon)
                            .font(.title2.weight(.medium)).foregroundStyle(stateColor)
                            .frame(width: 40, height: 40)
                            .background(stateColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(language.text(model.taskTitle)).font(.title2.weight(.semibold))
                            Text(language.text(model.busy ? (model.cancellingTask ? "Cancelling…" : model.pausedTask ? "Paused" : "running") : model.taskResult))
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    if let statusDetail {
                        Text(statusDetail).font(.callout).textSelection(.enabled)
                    }
                    if model.batchCounts.total > 0 {
                        BatchProgressSummary(counts: model.batchCounts)
                    }
                    TaskMetricsView(detailed: true)
                    if !model.busy {
                        Text(language.text("Final task report · resource values are the last sample."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if !model.busy && model.taskResult == "failed" {
                        Text(verbatim: model.lastBatchFailure ?? language.text(model.error ?? model.stderr))
                            .font(.caption.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(20).frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            HStack {
                if model.busy {
                    Button(language.text(model.cancellingTask ? "Cancelling…" : model.queueRunning ? "Cancel entire queue" : "Cancel Task")) { model.cancelCurrentTask() }
                        .disabled(model.cancellingTask)
                    TaskPauseButton()
                }
                Spacer()
                Button(language.text(model.busy ? "Hide progress" : "Close")) { model.hideTaskProgress() }
                    .keyboardShortcut(.defaultAction)
                    .help(language.text("Hiding this window does not cancel the task."))
            }.padding(.horizontal, 20).padding(.vertical, 12)
        }
        .archiveTheme(miku: model.usesMikuTheme).preferredColorScheme(model.colorScheme).environment(\.locale, language.locale)
    }
}

struct TaskPauseButton: View {
    @EnvironmentObject var model: Model
    @EnvironmentObject var language: AppLanguage
    var body: some View {
        if let id = model.engineTask?.id, model.canPauseTask {
            Button(language.text(model.pausedTask ? "Resume" : "Pause")) { model.toggleTaskPause(for: id) }
                .help(language.text("Pause the current engine phase. Resume from Task progress."))
        }
    }
}

struct BatchProgressSummary: View {
    @EnvironmentObject var language: AppLanguage
    let counts: BatchCounts
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(language.text("Completed: {0} · Failed: {1} · Cancelled: {2} · Total: {3}",
                               String(counts.completed), String(counts.failed), String(counts.cancelled), String(counts.total)))
                .font(.caption).monospacedDigit()
            if counts.total > 0 && counts.finished < counts.total {
                ProgressView(value: Double(counts.finished), total: Double(counts.total))
                    .accessibilityLabel(language.text("Batch extraction queue"))
            }
        }
    }
}

struct TaskMetricsView: View {
    @EnvironmentObject var model: Model
    @EnvironmentObject var language: AppLanguage
    @State private var showResourceDetails = false
    var detailed = false

    private func byteText(_ value: UInt64?) -> String {
        guard let value else { return "—" }
        if value == 0 { return "0 B" }
        return ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .binary)
    }
    private func rateText(_ value: Double?) -> String {
        guard let value, value.isFinite, value >= 0 else { return "—" }
        return byteText(UInt64(min(value, Double(Int64.max / 2)))) + "/s"
    }
    private var explanation: String {
        language.text("CPU capacity: our share of all logical cores (0–100%). Process CPU: Activity Monitor scale, may exceed 100%. Both include ArchiveDesk + active engine, not other apps. RAM/I/O use the same scope; cached reads may be zero. — means unavailable.")
    }
    private func duration(_ seconds: Int) -> String {
        if seconds >= 3600 {
            return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        }
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
    var body: some View {
        let sample = model.resourceSample
        let progress = model.busy ? model.progress : model.lastPhaseProgress
        let elapsed = !model.busy && model.taskElapsed < 1
            ? "\(max(1, Int((model.taskElapsed * 1000).rounded()))) ms"
            : duration(Int(model.busy ? sample.elapsed : model.taskElapsed))
        VStack(alignment: .leading, spacing: detailed ? 12 : 8) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(model.busy ? language.text(model.pausedTask ? "Paused" : model.taskPhase) :
                     model.taskResult == "completed" ? language.text("completed") :
                     language.text("Last phase: {0}", language.text(model.taskPhase)))
                    .font(.headline)
                Spacer()
                Text(language.text("Elapsed: {0}", elapsed))
                    .font(.caption).foregroundStyle(.secondary)
                if let progress {
                    Text(progress.formatted(.percent.precision(.fractionLength(0)).locale(language.locale)))
                        .font(.system(detailed ? .title2 : .headline, design: .rounded, weight: .semibold))
                }
                if !detailed {
                    if model.pausedTask { TaskPauseButton() }
                    Button { showResourceDetails.toggle() } label: {
                        Image(systemName: "info.circle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(language.text("Task progress"))
                    .help(language.text("Task progress"))
                    .popover(isPresented: $showResourceDetails) {
                        resourceDetails(sample).frame(width: 410).padding()
                    }
                }
            }
            if let progress {
                ProgressView(value: progress).accessibilityLabel(language.text("Current phase progress"))
            } else if model.busy {
                ProgressView().progressViewStyle(.linear).accessibilityLabel(language.text("Indeterminate"))
            } else {
                Text(language.text("The engine did not report a final percentage.")).font(.caption).foregroundStyle(.secondary)
            }
            if model.busy, !model.cancellingTask, !model.pausedTask, let remaining = model.estimatedPhaseSeconds {
                Text(language.text("Estimated time left in this phase: {0}", duration(remaining)))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !model.currentTaskFile.isEmpty {
                Text(model.currentTaskFile).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(model.currentTaskFile)
            }
            HStack(alignment: .top, spacing: 10) {
                metric("CPU capacity", sample.cpuCapacityPercent.map { String(format: "%.1f%%", $0) } ?? "—", "cpu")
                metric("RAM", byteText(sample.memory), "memorychip")
                metric("Disk read", rateText(sample.readPerSecond), "arrow.down.circle")
                metric("Disk write", rateText(sample.writePerSecond), "arrow.up.circle")
            }
            if detailed {
                Divider()
                resourceDetails(sample)
            }
        }
        .monospacedDigit()
        .padding(detailed ? 16 : 12).archiveGlass()
        .padding(.horizontal, detailed ? 0 : 10).padding(.top, detailed ? 0 : 6)
    }
    private func resourceDetails(_ sample: ResourceSample) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(language.text("Process CPU: {0} · 100% = one logical core", sample.cpuPercent.map { String(format: "%.1f%%", $0) } ?? "—"))
                .font(.caption)
            if let total = sample.capacity, let free = sample.free, total > 0 {
                let used = total - min(free, total)
                let fraction = min(1, max(0, Double(used) / Double(total)))
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Label(language.text("Destination volume"), systemImage: "externaldrive")
                        Spacer()
                        Text(language.text("Used: {0} · Free: {1}", byteText(used), byteText(free)))
                        Text(fraction.formatted(.percent.precision(.fractionLength(1)).locale(language.locale)))
                    }.font(.caption)
                    ProgressView(value: fraction)
                        .tint(fraction > 0.9 ? .orange : .accentColor)
                }
            } else {
                Text(language.text("Destination volume: unavailable")).font(.caption)
            }
            Text(explanation).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
    private func metric(_ title: String, _ value: String, _ icon: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(language.text(title), systemImage: icon)
                .font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value).font(.system(detailed ? .headline : .callout, design: .rounded, weight: .semibold))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, detailed ? 10 : 8).padding(.vertical, detailed ? 8 : 6)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

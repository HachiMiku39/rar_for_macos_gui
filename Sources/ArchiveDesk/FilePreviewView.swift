import SwiftUI
import AppKit
import AVKit
#if canImport(ArchiveCore)
import ArchiveCore
#endif

@MainActor final class FilePreviewWindowController: NSObject, NSWindowDelegate {
    private weak var model: Model?
    private var window: NSWindow?
    init(model: Model) { self.model = model }
    func show() {
        guard let model else { return }
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 650), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.identifier = NSUserInterfaceItemIdentifier("ArchiveDesk.FilePreview")
            window.isReleasedWhenClosed = false
            window.minSize = NSSize(width: 640, height: 480)
            window.delegate = self
            window.contentView = NSHostingView(rootView: FilePreviewView(session: model.filePreview)
                .environmentObject(model).environmentObject(model.language))
            window.center(); self.window = window
        }
        window?.title = model.language.text("Preview") + " — " + model.filePreview.name
        window?.makeKeyAndOrderFront(nil)
    }
    func hide() { window?.orderOut(nil) }
    func windowWillClose(_ notification: Notification) { model?.closePreview() }
}

/// AppKit's player supplies keyboard-accessible play, pause, scrubbing, volume and full-screen controls.
private struct NativePlayerView: NSViewRepresentable {
    let player: AVPlayer
    let video: Bool
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = video
        view.allowsPictureInPicturePlayback = false
        view.videoGravity = .resizeAspect
        view.player = player
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {
        view.player = player; view.showsFullScreenToggleButton = video
    }
    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) { view.player = nil }
}

struct FilePreviewView: View {
    @ObservedObject var session: PreviewSession
    @EnvironmentObject var model: Model
    @EnvironmentObject var language: AppLanguage
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Label(language.text("Preview"), systemImage: "eye.fill")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                Text(session.name).font(.headline).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                Spacer()
                Button(language.text("Close")) { model.closePreview() }.keyboardShortcut(.cancelAction)
            }.padding(.horizontal, 16).padding(.vertical, 12).background(.bar)
            Divider()
            if session.hasTextData {
                HStack {
                    Picker(language.text("Text encoding"), selection: Binding(get: { session.textEncoding }, set: { session.setTextEncoding($0) })) {
                        ForEach(PreviewTextEncoding.allCases, id: \.self) { encoding in
                            Text(encoding.rawValue).tag(encoding)
                        }
                    }.frame(maxWidth: 310)
                    Text(language.text("Independent of ZIP filename encoding."))
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }.padding(.horizontal, 16).padding(.vertical, 8)
            }
            Group {
                switch session.phase {
                case .preparing:
                    VStack(spacing: 16) {
                        ProgressView()
                        Text(language.text(session.preparingFile ? "Extracting and verifying preview…" : "Loading preview…"))
                        if session.preparingFile, let progress = model.progress { ProgressView(value: progress).frame(width: 280) }
                        Button(language.text("Cancel")) { model.closePreview() }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                case .failed:
                    ContentUnavailableView {
                        Label(language.text("Preview unavailable"), systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(language.text(session.message))
                    } actions: {
                        Text(language.text("Close this window to extract the file, use Quick Look, or open a trusted copy in another app."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                case .ready: previewContent
                case .closed: Color.clear
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            Text(language.text("Read-only preview · Temporary copies are removed when this preview closes. No changes are saved to the archive."))
                .font(.caption).foregroundStyle(.secondary).padding(10)
        }.archiveTheme(miku: model.usesMikuTheme).preferredColorScheme(model.colorScheme).environment(\.locale, language.locale)
    }

    @ViewBuilder private var previewContent: some View {
        if let text = session.text {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text(text.encoding)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                    if text.inferred {
                        Text(language.text("Detected encoding; choose another if the text looks incorrect."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if text.truncated {
                        Text(language.text("Showing the first 256 KiB only."))
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Color.orange.opacity(0.14), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text.text, forType: .string)
                    } label: {
                        Label(language.text("Copy preview text"), systemImage: "doc.on.doc")
                    }
                }
                ScrollView([.horizontal, .vertical]) {
                    Text(verbatim: text.text).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .padding(14)
                }
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.separator.opacity(0.5)))
            }.padding(16)
        } else if let player = session.player, let details = session.media {
            if details.hasVideo {
                NativePlayerView(player: player, video: true)
            } else {
                HSplitView {
                    VStack(spacing: 16) {
                        artwork.frame(maxWidth: .infinity, maxHeight: .infinity)
                        if details.artworkUnavailable {
                            Text(language.text("Album artwork is damaged or exceeds preview limits. Audio playback is still available."))
                                .font(.caption).foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        AudioPreviewControls(session: session)
                    }.padding(18).frame(minWidth: 300)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            Label(language.text("Music information"), systemImage: "music.note.list").font(.headline)
                            if details.tags.isEmpty {
                                Text(language.text("No readable music tags.")).foregroundStyle(.secondary)
                            } else {
                                VStack(alignment: .leading, spacing: 10) {
                                    ForEach(details.tags) { tag in
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(language.text(tag.label)).font(.caption).foregroundStyle(.secondary)
                                            Text(verbatim: tag.value).font(.callout).textSelection(.enabled)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        if tag.id != details.tags.last?.id { Divider().opacity(0.5) }
                                    }
                                }
                                .padding(14)
                                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.separator.opacity(0.45)))
                            }
                            if details.tagsLimited { Text(language.text("Some metadata was omitted to keep the preview bounded.")).font(.caption).foregroundStyle(.secondary) }
                        }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(minWidth: 230, idealWidth: 290, maxWidth: 360)
                }
            }
        } else if let image = session.image {
            VStack(spacing: 8) {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
                    .padding(16)
                Text(language.text("Fit-to-window image preview · Animated images show the first frame."))
                    .font(.caption).foregroundStyle(.secondary).padding(.bottom, 10)
            }
        }
    }
    @ViewBuilder private var artwork: some View {
        if let image = session.image {
            Image(decorative: image, scale: 1).resizable().scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(LinearGradient(colors: [Color.accentColor.opacity(0.20), Color.accentColor.opacity(0.06)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.accentColor.opacity(0.22)))
                    .frame(width: 196, height: 196)
                Image(systemName: "music.note")
                    .font(.system(size: 72, weight: .light))
                    .foregroundStyle(Color.accentColor.opacity(0.8))
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(language.text("No album artwork"))
        }
    }
}

private struct AudioPreviewControls: View {
    @ObservedObject var session: PreviewSession
    @EnvironmentObject var language: AppLanguage
    @State private var editing = false
    @State private var didDrag = false
    @State private var scrub: Double = 0
    private var duration: Double { session.media?.duration ?? 0 }
    private func time(_ value: Double) -> String {
        let seconds = Int(max(0, min(value.isFinite ? value : 0, 359999)))
        return seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60) : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 14) {
                Button { session.seek(to: session.position - 15) } label: { Image(systemName: "gobackward.15") }
                    .buttonStyle(.borderless).font(.title3)
                    .help(language.text("Back 15 seconds")).disabled(duration <= 0)
                Button { session.togglePlayback() } label: {
                    Image(systemName: session.isPlaying ? "pause.fill" : "play.fill")
                        .font(.body.weight(.semibold))
                        .frame(width: 34, height: 34)
                        .background(Color.accentColor, in: Circle())
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .help(language.text(session.isPlaying ? "Pause" : "Play")).keyboardShortcut(.space, modifiers: [])
                Button { session.seek(to: session.position + 15) } label: { Image(systemName: "goforward.15") }
                    .buttonStyle(.borderless).font(.title3)
                    .help(language.text("Forward 15 seconds")).disabled(duration <= 0)
                Spacer()
                Image(systemName: "speaker.wave.2").foregroundStyle(.secondary)
                Slider(value: $session.volume, in: 0...1).frame(width: 90).accessibilityLabel(language.text("Volume"))
            }
            Slider(
                value: Binding(
                    get: { min(max(0, editing ? scrub : session.position), max(1, duration)) },
                    set: { value in
                        scrub = value
                        didDrag = true
                        if !editing { session.seek(to: value) }
                    }
                ),
                in: 0...max(1, duration)
            ) { changed in
                if changed {
                    if !didDrag { scrub = session.position }
                    editing = true
                } else {
                    editing = false
                    didDrag = false
                    session.seek(to: scrub)
                }
            }.disabled(duration <= 0).accessibilityLabel(language.text("Playback position"))
            HStack {
                Text(time(editing ? scrub : session.position)); Spacer(); Text(duration > 0 ? time(duration) : "—")
            }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }.padding(14).archiveGlass()
    }
}

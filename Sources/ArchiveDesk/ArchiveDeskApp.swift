import SwiftUI
import AppKit

/// Load the bundled bitmap explicitly as well as declaring CFBundleIconFile.
/// Use the prepared legacy ICNS (rounded silhouette + transparent margins), never
/// the full-bleed source artwork: explicit Dock image assignment shows its raw shape.
@MainActor final class ArchiveDeskAppDelegate: NSObject, NSApplicationDelegate {
    // Keep file URLs in memory only. A restored SwiftUI window has no pending
    // operation, so opening the app never replays a Finder extraction.
    private var requests: [UUID: (Model) -> Void] = [:]
    private var openWindow: OpenWindowAction?
    private var serviceWindows: [NSWindow] = []
    func connect(_ action: OpenWindowAction, id: UUID?, model: Model) {
        openWindow = action
        if let id, let request = requests.removeValue(forKey: id) { request(model) }
    }
    func newWindow(_ action: OpenWindowAction, request: @escaping (Model) -> Void) {
        let id = UUID()
        requests[id] = request
        action(id: "archive", value: id)
    }
    @objc(extractArchives:userData:error:)
    func extractArchives(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !files.isEmpty, userData == "here" || userData == "named" else {
            error.pointee = AppLanguage.shared.text("Select archive files in the same folder.") as NSString
            return
        }
        let destination: Model.FinderDestination = userData == "here" ? .here : .namedFolder
        let request: (Model) -> Void = { $0.receiveFinderArchives(files, destination: destination) }
        NSApp.activate(ignoringOtherApps: true)
        if let openWindow { newWindow(openWindow, request: request); return }
        // A Services-only launch can arrive before the first SwiftUI scene.
        // Present a real confirmation window even when there is no scene to target.
        let model = Model()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 690, height: 530),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "ArchiveDesk"
        window.contentMinSize = NSSize(width: 540, height: 420)
        model.hostWindow = window
        request(model)
        guard model.error == nil else {
            error.pointee = model.error as NSString?
            return
        }
        window.contentView = NSHostingView(rootView: ServiceQueue(model: model))
        serviceWindows.append(window)
        NotificationCenter.default.addObserver(self, selector: #selector(serviceClosed(_:)), name: NSWindow.willCloseNotification, object: window)
        window.center(); window.makeKeyAndOrderFront(nil)
    }
    @objc private func serviceClosed(_ note: Notification) {
        guard let window = note.object as? NSWindow else { return }
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: window)
        serviceWindows.removeAll { $0 === window }
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = self
        NSDocumentController.shared.clearRecentDocuments(nil)
        guard let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
              let icon = NSImage(contentsOf: url), icon.isValid else { return }
        icon.isTemplate = false
        NSApplication.shared.applicationIconImage = icon
        NSApplication.shared.dockTile.display()
    }

    func applicationWillTerminate(_ notification: Notification) {
        Model.cleanDetachedCopies()
        NSDocumentController.shared.clearRecentDocuments(nil)
    }
}

private struct ServiceQueue: View {
    @ObservedObject var model: Model
    @ObservedObject private var language = AppLanguage.shared
    var body: some View {
        BatchQueueView(closeWindow: { model.hostWindow?.performClose(nil) })
            .environmentObject(model).environmentObject(language).environment(\.locale, language.locale)
            .preferredColorScheme(model.colorScheme).archiveTheme(miku: model.usesMikuTheme)
            .onChange(of: model.busy) { _, busy in model.hostWindow?.standardWindowButton(.closeButton)?.isEnabled = !busy }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
                if let window = event.object as? NSWindow, window === model.hostWindow { model.endWindowSession() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in model.endWindowSession(terminating: true) }
    }
}

private struct WindowAttachment: NSViewRepresentable {
    @ObservedObject var model: Model
    final class Attachment: NSView {
        weak var model: Model?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window, let model {
                model.hostWindow = window
                window.standardWindowButton(.closeButton)?.isEnabled = !model.busy
            }
        }
    }
    func makeNSView(context: Context) -> Attachment {
        let view = Attachment()
        view.model = model
        return view
    }
    func updateNSView(_ view: Attachment, context: Context) {
        if let window = view.window { model.hostWindow = window }
        view.window?.standardWindowButton(.closeButton)?.isEnabled = !model.busy
    }
}

private struct ArchiveWorkspace: View {
    let id: UUID?
    let delegate: ArchiveDeskAppDelegate
    @StateObject private var model = Model()
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        ContentView()
            .environmentObject(model)
            .focusedSceneObject(model)
            .preferredColorScheme(model.colorScheme)
            .background(WindowAttachment(model: model))
            .onAppear {
                model.syncWindowPreferences(includePaths: true)
                delegate.connect(openWindow, id: id, model: model)
            }
            .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).receive(on: RunLoop.main)) { _ in
                model.syncWindowPreferences(includePaths: true)
            }
            .onReceive(NotificationCenter.default.publisher(for: Model.recentChanged)) { _ in model.objectWillChange.send() }
            .onOpenURL { url in
                if model.busy || model.archive != nil || model.hostWindow?.attachedSheet != nil {
                    delegate.newWindow(openWindow) { $0.receive([url]) }
                } else { model.receive([url]) }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
                if let window = event.object as? NSWindow, window === model.hostWindow { model.endWindowSession() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                model.clearRecent(); model.endWindowSession(terminating: true)
            }
    }
}

private struct ArchiveCommandsMenu: Commands {
    let delegate: ArchiveDeskAppDelegate
    @ObservedObject var language: AppLanguage
    @FocusedObject private var current: Model?
    @Environment(\.openWindow) private var openWindow
    private func perform(_ request: @escaping (Model) -> Void) {
        if let current, !current.busy, current.hostWindow?.attachedSheet == nil { request(current) }
        else { delegate.newWindow(openWindow, request: request) }
    }
    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(language.text("New Window")) { openWindow(id: "archive", value: UUID()) }.keyboardShortcut("n", modifiers: [.command, .shift])
            Button(language.text("Open Archive…")) { perform { $0.chooseArchive() } }.keyboardShortcut("o")
            Button(language.text("Create Archive…")) { perform { $0.chooseInputs() } }.keyboardShortcut("n")
        }
    }
}

@main struct ArchiveDeskApp: App {
    @NSApplicationDelegateAdaptor(ArchiveDeskAppDelegate.self) private var appDelegate
    @StateObject private var settings = Model()
    @StateObject private var language = AppLanguage.shared
    var body: some Scene {
        WindowGroup(id: "archive", for: UUID.self) { $id in
            ArchiveWorkspace(id: id, delegate: appDelegate)
                .environmentObject(language)
                .environment(\.locale, language.locale)
        }
        .defaultSize(width: 1080, height: 740)
        .commands { ArchiveCommandsMenu(delegate: appDelegate, language: language) }
        Settings {
            SettingsView().environmentObject(settings).environmentObject(language)
                .environment(\.locale, language.locale)
                .archiveTheme(miku: settings.usesMikuTheme).preferredColorScheme(settings.colorScheme)
                .onAppear { settings.syncWindowPreferences(includePaths: true) }
                .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).receive(on: RunLoop.main)) { _ in
                    settings.syncWindowPreferences(includePaths: false)
                }
        }
    }
}

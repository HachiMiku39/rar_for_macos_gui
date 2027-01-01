import SwiftUI
import UniformTypeIdentifiers
import QuickLook
#if canImport(ArchiveCore)
import ArchiveCore
#endif

struct ContentView: View {
    @EnvironmentObject var model: Model
    @EnvironmentObject var language: AppLanguage
    @Environment(\.colorScheme) private var colorScheme
    @State private var showLog = false
    @State private var isDropTargeted = false
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var wideColumnVisibility: NavigationSplitViewVisibility = .all
    @State private var windowSize = CGSize(width: 1080, height: 740)
    private var compactWindow: Bool { windowSize.width < 920 }

    private var splitView: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar.disabled(model.busy).navigationSplitViewColumnWidth(min: 170, ideal: 228, max: 300)
        } detail: {
            GeometryReader { geometry in
                detail(in: geometry.size)
            }
        }
    }

    private func detail(in size: CGSize) -> some View {
        VStack(spacing: 0) {
            if let archive = model.archive { navigationBar(for: archive) }
            if model.archive != nil && !model.editRefusal.isEmpty {
                Text(language.text(model.editRefusal)).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 14)
            }
            if let kind = model.packageKind {
                HStack(spacing: 10) {
                    Label(language.text(kind.rawValue), systemImage: kind == .ipa ? "iphone" : "apps.iphone")
                        .font(.callout.weight(.semibold))
                    Text(language.text("Read-only package · Extraction does not remove protection"))
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(language.text(model.inspecting ? "Inspection in progress…" : "Inspect Package")) { model.inspectPackage() }
                        .buttonStyle(.borderedProminent).controlSize(.small).disabled(model.busy)
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.horizontal, 16).padding(.bottom, 6)
                if kind != .ipa && kind != .apk {
                    Text(language.text("Package structure does not match IPA or APK. It can still be browsed as an archive.")).font(.caption).foregroundStyle(.orange).padding(.horizontal, 18).padding(.bottom, 4)
                }
            }
            if model.archive == nil {
                welcome(compact: size.width < 640 || size.height < 560)
            } else {
                entryTable(width: size.width)
                if model.visible.count < model.visibleTotal {
                    Button(language.text("Show more items ({0} of {1})", String(model.visible.count), String(model.visibleTotal))) { model.showMoreRows() }.padding(6)
                }
            }
            if let archive = model.archive {
                HStack(spacing: 10) {
                    passwordControls
                    if ["zip", "zipx", "z01"].contains(archive.pathExtension.lowercased()) {
                        Divider().frame(height: 18)
                        if size.width < 740 {
                            Menu {
                                encodingPicker
                                if let detected = model.detectedZIPEncoding { Text("Auto → " + detected.rawValue) }
                            } label: {
                                Label(language.text("ZIP filename encoding"), systemImage: "character.book.closed")
                            }
                            .labelStyle(.iconOnly)
                            .help(language.text("ZIP filename encoding"))
                        } else {
                            encodingPicker.frame(maxWidth: 245)
                            if let detected = model.detectedZIPEncoding {
                                Text("Auto → " + detected.rawValue).font(.caption).foregroundStyle(.secondary)
                                    .help(language.text("Detected encoding; choose another if the text looks incorrect."))
                            }
                        }
                    }
                    Spacer(minLength: 0)
                }
                .controlSize(.small)
                .padding(10)
                .archiveGlass(cornerRadius: 16)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
                .disabled(model.busy)
            }
            if showLog {
                HSplitView {
                    logPane(language.text("Standard output · stdout"), text: model.stdout)
                    logPane(language.text("Error output · stderr"), text: model.stderr)
                }.frame(height: min(170, size.height * 0.22))
            }
            if model.busy { TaskMetricsView() }
            statusBar
        }
    }

    @ViewBuilder private var passwordControls: some View {
        Image(systemName: "key.fill").foregroundStyle(.secondary).accessibilityHidden(true)
        SecureField(language.text("Archive password (this session only)"), text: $model.password)
            .textFieldStyle(.plain)
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .frame(maxWidth: 300)
        Button { model.browse() } label: { Label(language.text("Reload"), systemImage: "arrow.clockwise") }
            .labelStyle(.iconOnly)
            .help(language.text("Reload"))
        Button(language.text("Clear Password")) { model.password = "" }.foregroundStyle(.secondary)
    }

    private var encodingPicker: some View {
        Picker(language.text("ZIP filename encoding"), selection: Binding(
            get: { model.zipEncoding },
            set: { encoding in
                guard model.zipEncoding != encoding else { return }
                model.zipEncoding = encoding
                model.browse()
            }
        )) {
            ForEach(ZIPNameEncoding.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
    }

    private var archiveInfoButton: some View {
        Button { model.archiveInfo() } label: { Label(language.text("Archive Information"), systemImage: "info.circle") }
            .disabled(model.archive == nil || model.busy)
    }

    private var appearanceMenu: some View {
        Menu {
            Picker(language.text("Appearance"), selection: $model.appearance) {
                Text(language.text("System Default")).tag("system")
                Text(language.text("Light")).tag("light")
                Text(language.text("Dark")).tag("dark")
            }
            Divider()
            ArchiveThemePicker()
        } label: { Label(language.text("Appearance"), systemImage: "circle.lefthalf.filled") }
    }

    var body: some View {
        splitView.navigationTitle(model.archive?.lastPathComponent ?? "ArchiveDesk")
        .searchable(text: $model.filter, prompt: language.text("Filter paths"))
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { model.chooseArchive() } label: {
                    Label(language.text("Open"), systemImage: "folder.badge.plus")
                }
                .help(language.text("Open Archive…"))
                Button { model.chooseInputs() } label: {
                    Label { Text(language.text("Create")) } icon: { ArchiveBoxIcon.sealed.frame(width: 18, height: 18) }
                }
                .help(language.text("Create Archive"))
                Button { model.extract(selected: false) } label: {
                    Label { Text(language.text("Extract All")) } icon: { ArchiveBoxIcon.open.frame(width: 18, height: 18) }
                }
                .disabled(model.entries.isEmpty)
                .help(language.text("Extract All"))
                Menu {
                    Button(language.text("Extract Selected")) { model.extract(selected: true) }
                        .disabled(model.selection.isEmpty)
                    Button(language.text("Test")) { model.test() }
                        .disabled(model.archive == nil)
                    Divider()
                    Menu {
                        Button(language.text("Add to Archive…")) { model.addToArchive() }
                        Button(language.text("Delete from Archive…")) { model.deleteFromArchive() }.disabled(model.selection.isEmpty)
                        Button(language.text("Rename in Archive…")) { model.renameInArchive() }.disabled(model.selectedEntry == nil || model.selectedEntry?.isDirectory == true)
                    } label: { Label(language.text("Edit Archive"), systemImage: "square.and.pencil") }
                    .disabled(!model.canEdit)
                    Menu {
                        Button(language.text("Repair RAR Archive…")) { model.repairRAR() }
                        Button(language.text("RAR Comment…")) { model.openRARComment() }
                            .disabled(!model.canEdit)
                        Divider()
                        Button(language.text("Add 3% Recovery Record…")) { model.recovery("rr3p") }
                        Button(language.text("Create 10% Recovery Volumes…")) { model.recovery("rv10p") }
                    } label: { Label(language.text("Recovery Data"), systemImage: "cross.case") }
                    .disabled(model.busy || model.archive?.pathExtension.lowercased() != "rar")
                } label: {
                    Label(language.text("Archive Browser"), systemImage: "ellipsis.circle")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button(language.text("Batch extract…")) { model.chooseBatch() }.disabled(model.busy)
                    Button(language.text("Task queue")) { model.showQueue = true }
                    Button(language.text("Task progress")) { model.showTaskProgress() }.disabled(!model.hasTaskReport)
                    Button(language.text("File checksums")) { model.showChecksums = true }.disabled(model.busy)
                    Divider()
                    Button(language.text("Preview")) { if let item = model.selectedEntry { model.preview(item) } }.disabled(model.busy || model.selectedEntry == nil)
                    Button(language.text("Quick Look")) { if let item = model.selectedEntry { model.quickLook(item) } }.disabled(model.busy || model.selectedEntry?.canOpenCopy != true)
                    if compactWindow {
                        Divider()
                        archiveInfoButton
                        appearanceMenu
                    }
                } label: { Label(language.text("Tools"), systemImage: "slider.horizontal.3") }
            }
            if !compactWindow {
                ToolbarItem(placement: .primaryAction) { archiveInfoButton }
                ToolbarItem(placement: .primaryAction) { appearanceMenu }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in guard !model.busy else { return false }; model.receive(urls); return true } isTargeted: { targeted in
            isDropTargeted = targeted && !model.busy
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, dash: [8, 5]))
                    .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .padding(10)
                    .allowsHitTesting(false)
            }
        }
        .sheet(isPresented: $model.showCreate) {
            CreateView().environmentObject(model).environmentObject(language).environment(\.locale, language.locale)
                .archiveTheme(miku: model.usesMikuTheme).preferredColorScheme(model.colorScheme)
                .frame(width: sheetWidth(660), height: sheetHeight(600))
        }
        .sheet(item: $model.rarCommentDraft, onDismiss: model.finishRARComment) { draft in
            RARCommentView(draft: draft).environmentObject(model).environmentObject(language).environment(\.locale, language.locale)
                .archiveTheme(miku: model.usesMikuTheme).preferredColorScheme(model.colorScheme)
                .frame(width: sheetWidth(570), height: sheetHeight(390))
        }
        .sheet(isPresented: $model.showExtraction) {
            ExtractionOptionsView().environmentObject(model).environmentObject(language).environment(\.locale, language.locale)
                .archiveTheme(miku: model.usesMikuTheme).preferredColorScheme(model.colorScheme)
        }
        .sheet(isPresented: $model.showPackage) {
            PackageInspectionView().environmentObject(model).environmentObject(language).environment(\.locale, language.locale)
                .archiveTheme(miku: model.usesMikuTheme).preferredColorScheme(model.colorScheme)
                .frame(width: sheetWidth(740), height: sheetHeight(640))
        }
        .sheet(isPresented: $model.showQueue) {
            BatchQueueView().environmentObject(model).environmentObject(language).environment(\.locale, language.locale)
                .archiveTheme(miku: model.usesMikuTheme).preferredColorScheme(model.colorScheme)
                .frame(width: sheetWidth(690), height: sheetHeight(530))
        }
        .sheet(isPresented: $model.showChecksums) {
            ChecksumView().environmentObject(language).environment(\.locale, language.locale)
                .archiveTheme(miku: model.usesMikuTheme).preferredColorScheme(model.colorScheme)
                .frame(width: sheetWidth(720), height: sheetHeight(540))
        }
        .quickLookPreview($model.quickLookURL)
        .alert(language.text("Operation Unsuccessful"), isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) { Button(language.text("OK")) { model.error = nil } } message: { Text(language.text(model.error ?? "")) }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            let wasCompact = compactWindow
            windowSize = size
            if size.width < 920 && !wasCompact {
                wideColumnVisibility = columnVisibility
                columnVisibility = .detailOnly
            } else if size.width >= 920 && wasCompact {
                columnVisibility = wideColumnVisibility
            }
        }
        .frame(minWidth: 640, minHeight: 440)
        .archiveTheme(miku: model.usesMikuTheme)
    }
    private func sheetWidth(_ preferred: CGFloat) -> CGFloat { min(preferred, windowSize.width - 32) }
    private func sheetHeight(_ preferred: CGFloat) -> CGFloat { min(preferred, windowSize.height - 24) }

    private func welcome(compact: Bool) -> some View {
        GeometryReader { area in
            ScrollView {
                welcomeCard(compact: compact)
                    .frame(minHeight: area.size.height)
            }
        }
    }

    private func welcomeCard(compact: Bool) -> some View {
        let secondaryInk = Color(white: colorScheme == .dark ? 0.82 : 0.32)
        return VStack(spacing: compact ? 16 : 26) {
            ArchiveBrandMark(size: compact ? 56 : 88)
            VStack(spacing: 9) {
                Text("ArchiveDesk")
                    .font(.system(size: compact ? 32 : 42, weight: .bold, design: .rounded))
                    .tracking(-1.1)
                Text(language.text("Open an archive, or drop files to create one"))
                    .font(.title3)
                    .foregroundStyle(secondaryInk)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 14) {
                ArchiveWelcomeAction(title: language.text("Open Archive…"), formats: "ZIP · 7Z · RAR · TAR · ISO", icon: .open, primary: true, secondaryInk: secondaryInk, action: model.chooseArchive)
                ArchiveWelcomeAction(title: language.text("Create Archive…"), formats: "ZIP · 7Z · RAR5 · TAR", icon: .sealed, primary: false, secondaryInk: secondaryInk, action: model.chooseInputs)
            }
            Label(language.text("History is cleared when ArchiveDesk quits."), systemImage: "lock.shield")
                .font(.caption)
                .foregroundStyle(secondaryInk)
                .multilineTextAlignment(.center)
        }
        .padding(compact ? 20 : 40)
        .frame(maxWidth: 700)
        .archiveGlass(cornerRadius: 32)
        .padding(compact ? 16 : 36)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func navigationBar(for archive: URL) -> some View {
        let components = model.directory.isEmpty ? [String]() : model.directory.split(separator: "/").map(String.init)
        let totalSize = ByteCountFormatter.string(fromByteCount: Int64(clamping: model.totalUncompressedBytes), countStyle: .file)
        return HStack(spacing: 12) {
            ArchiveBoxIcon.open
                .frame(width: 25, height: 25)
                .foregroundStyle(.white)
                .frame(width: 42, height: 42)
                .background(
                    MikuPalette.primaryGradient(miku: model.usesMikuTheme, dark: colorScheme == .dark),
                    in: RoundedRectangle(cornerRadius: 13, style: .continuous)
                )
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        Button(language.text("Archive Root")) { model.navigate("") }
                            .buttonStyle(.plain)
                            .font(.headline.weight(components.isEmpty ? .semibold : .regular))
                            .foregroundStyle(components.isEmpty ? .primary : .secondary)
                        ForEach(Array(components.enumerated()), id: \.offset) { index, segment in
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                            let targetPath = components[0...index].joined(separator: "/")
                            let isCurrent = index == components.count - 1
                            Button(segment) { model.navigate(targetPath) }
                                .buttonStyle(.plain)
                                .font(.headline.weight(isCurrent ? .semibold : .regular))
                                .foregroundStyle(isCurrent ? .primary : .secondary)
                                .lineLimit(1)
                        }
                    }
                }
                Text(archive.path).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(archive.path)
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                Text(language.text("{0} items", String(model.visibleTotal)))
                if model.preparingRows { ProgressView().controlSize(.mini) }
            }
            .font(.caption.weight(.medium)).monospacedDigit().foregroundStyle(.secondary)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(.quaternary.opacity(0.65), in: Capsule())
            .help(language.text("Entire archive: {0}", totalSize))
            ControlGroup {
                Button { model.goBack() } label: { Label(language.text("Back"), systemImage: "chevron.left") }
                    .disabled(model.backPaths.isEmpty).help(language.text("Back")).keyboardShortcut("[", modifiers: .command)
                Button { model.goForward() } label: { Label(language.text("Forward"), systemImage: "chevron.right") }
                    .disabled(model.forwardPaths.isEmpty).help(language.text("Forward")).keyboardShortcut("]", modifiers: .command)
                Button { model.goUp() } label: { Label(language.text("Up One Level"), systemImage: "chevron.up") }
                    .disabled(model.directory.isEmpty).help(language.text("Up One Level")).keyboardShortcut(.upArrow, modifiers: .command)
                Button { model.navigate("") } label: { Label(language.text("Archive Root"), systemImage: "house") }
                    .help(language.text("Archive Root"))
            }
            .labelStyle(.iconOnly)
            .controlSize(.small)
            Button { if let item = model.selectedEntry { model.activate(item) } } label: {
                Label(language.text("Open Selected Item"), systemImage: "arrow.up.forward.app")
            }
                .labelStyle(.iconOnly)
                .help(language.text("Open Selected Item"))
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(model.selectedEntry == nil || model.selectedEntry?.category == "Archive")
        }
        .padding(12)
        .archiveGlass(cornerRadius: 20)
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 8)
        .disabled(model.busy)
    }

    private var statusBar: some View {
        HStack(spacing: 9) {
            Circle()
                .fill(model.busy ? Color.orange : Color.secondary.opacity(0.55))
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            if !model.busy && !model.selection.isEmpty {
                Text(language.text("{0} selected · {1}", String(model.selection.count), model.selectionSize.map { ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .file) } ?? "…"))
                    .font(.caption).monospacedDigit()
            } else {
                Text(language.text(model.status)).font(.caption).lineLimit(2)
                if !model.busy && !model.entries.isEmpty {
                    Text(language.text("Entire archive: {0}", ByteCountFormatter.string(fromByteCount: Int64(clamping: model.totalUncompressedBytes), countStyle: .file)))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            if let task = model.engineTask, model.busy, task.state == .running {
                Text(language.text(model.pausedTask ? "Paused" : task.state.rawValue)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button { showLog.toggle() } label: {
                Label(language.text("Task Log"), systemImage: showLog ? "terminal.fill" : "terminal")
            }
            .foregroundStyle(showLog ? Color.accentColor : Color.secondary)
            .buttonStyle(.borderless)
            if model.hasTaskReport { Button(language.text("Task progress")) { model.showTaskProgress() } }
            if model.busy { Button(language.text("Cancel Task")) { model.cancelCurrentTask() } }
        }
        .controlSize(.small)
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }
    private func entryColor(for item: ArchiveEntry) -> Color {
        if item.isDirectory { return .accentColor }
        switch item.category {
        case "Image": return .pink
        case "Video": return .purple
        case "Audio": return .orange
        case "Archive": return .indigo
        case "PDF document": return .red
        case "Text": return .teal
        case "Office document": return .blue
        default: return .secondary
        }
    }
    private var nameColumn: some TableColumnContent<ArchiveEntry, ArchiveSort> {
        TableColumn(language.text("Name / Path"), sortUsing: ArchiveSort(.path)) { (item: ArchiveEntry) in
            HStack(spacing: 10) {
                let iconColor = entryColor(for: item)
                Image(systemName: item.symbol)
                    .symbolRenderingMode(.hierarchical)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(iconColor)
                    .frame(width: 28, height: 28)
                    .background(iconColor.opacity(0.11), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(alignment: .bottomTrailing) {
                        if item.isEncrypted {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(.orange)
                                .padding(2)
                                .background(.background, in: Circle())
                                .offset(x: 2, y: 2)
                        }
                    }
                    .accessibilityHidden(true)
                Text(model.filter.isEmpty ? item.name : item.path)
                    .fontWeight(item.isDirectory ? .semibold : .regular).lineLimit(1)
            }.help(item.category == "Archive" ? language.text("Opening nested archives is not supported yet.") : item.path)
                .onDrag { model.dragProvider(item) }
        }.width(min: 150)
    }

    private var sizeColumn: some TableColumnContent<ArchiveEntry, ArchiveSort> {
        TableColumn(language.text("Size"), sortUsing: ArchiveSort(.size)) { (item: ArchiveEntry) in
            Group {
                if item.isDirectory {
                    Text("—").foregroundStyle(.tertiary)
                } else {
                    Text(Int64(item.size).map { $0.formatted(.byteCount(style: .file).locale(language.locale)) } ?? item.size)
                        .monospacedDigit().help(item.size)
                }
            }.frame(maxWidth: .infinity, alignment: .trailing)
        }.width(92)
    }

    private func entryTable(width: CGFloat) -> some View {
        Group {
            if width < 610 {
                Table(model.visible, selection: $model.selection, sortOrder: $model.sortOrder) {
                    nameColumn
                    sizeColumn
                }
            } else {
                Table(model.visible, selection: $model.selection, sortOrder: $model.sortOrder) {
                    nameColumn
                    TableColumn(language.text("Kind"), sortUsing: ArchiveSort(.kind)) { (item: ArchiveEntry) in
                        Text(item.isDirectory || item.suffix.isEmpty ? language.text(item.category) : item.suffix.uppercased() + " · " + language.text(item.category))
                            .foregroundStyle(.secondary)
                    }.width(min: 105, ideal: 140)
                    sizeColumn
                    TableColumn(language.text("Modified"), sortUsing: ArchiveSort(.modified)) { (item: ArchiveEntry) in
                        Text(item.modified).monospacedDigit().lineLimit(1).foregroundStyle(.secondary).help(item.modified)
                    }.width(152)
                }
            }
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .scrollContentBackground(.hidden)
        .padding(.horizontal, 10)
        .contextMenu(forSelectionType: String.self) { ids in
            Button(language.text("Preview")) {
                if let item = model.visible.first(where: { ids.contains($0.id) }) { model.preview(item) }
            }.disabled(ids.count != 1 || model.busy)
            Button(language.text("Quick Look")) {
                if let item = model.visible.first(where: { ids.contains($0.id) }) { model.quickLook(item) }
            }.disabled(ids.count != 1 || model.busy)
            Button(language.text("Open Selected Item")) {
                if let item = model.visible.first(where: { ids.contains($0.id) }) { model.activate(item) }
            }.disabled(ids.count != 1 || model.busy || model.visible.contains { ids.contains($0.id) && $0.category == "Archive" })
            Button(language.text("Extract Selected…")) { model.selection = ids; model.extract(selected: true) }.disabled(ids.isEmpty || model.busy)
            Divider()
            Button(language.text("Delete from Archive…")) { model.selection = ids; model.deleteFromArchive() }.disabled(!model.canEdit || ids.isEmpty)
            Button(language.text("Rename in Archive…")) { model.selection = ids; model.renameInArchive() }.disabled(!model.canEdit || ids.count != 1 || model.visible.contains { ids.contains($0.id) && $0.isDirectory })
        } primaryAction: { ids in
            if ids.count == 1, let item = model.visible.first(where: { ids.contains($0.id) }) { model.activateInBrowser(item) }
        }
        .onKeyPress(.return) {
            guard let item = model.selectedEntry else { return .ignored }
            model.activateInBrowser(item); return .handled
        }
        .onKeyPress(.space) {
            guard !model.busy, let item = model.selectedEntry, !item.isDirectory else { return .ignored }
            model.preview(item); return .handled
        }
    }
    private var sidebar: some View {
        List {
            Section {
                HStack(spacing: 11) {
                    ArchiveBrandMark(size: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("ArchiveDesk").font(.headline.weight(.semibold))
                        Text("ARCHIVE WORKSPACE")
                            .font(.system(size: 9, weight: .semibold, design: .rounded))
                            .tracking(1.1)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 8)
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            }
            Section {
                Label(language.text("Archive Browser"), systemImage: "archivebox.fill")
                    .foregroundStyle(Color.accentColor)
                Button { model.chooseInputs() } label: {
                    Label { Text(language.text("Create Archive")) } icon: { ArchiveBoxIcon.sealed.frame(width: 16, height: 16) }
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                SettingsLink {
                    Label(language.text("Engine Settings"), systemImage: "gearshape")
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
            } header: {
                HStack {
                    Text(language.text("Workspace"))
                    if model.usesMikuTheme { MikuThemeBadge() }
                }
            }
            Section(language.text("Recent Archives")) {
                ForEach(model.recent, id: \.self) { url in
                    Button { model.open(url) } label: {
                        Label(url.lastPathComponent, systemImage: "doc.zipper")
                            .lineLimit(1).truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.help(url.path)
                }
                if !model.recent.isEmpty || !NSDocumentController.shared.recentDocumentURLs.isEmpty {
                    Button { model.clearRecent() } label: {
                        Label(language.text("Clear History"), systemImage: "clock.badge.xmark")
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }
                }
                Text(language.text("History is cleared when ArchiveDesk quits."))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section(language.text("Supported Formats")) {
                Label("ZIP · RAR · 7z · TAR · ISO", systemImage: "shippingbox")
                Label("CAB · ARJ · LZH · GZ · UUE", systemImage: "doc.on.doc")
                Label("IPA · APK", systemImage: "apps.iphone")
                Text(language.text("7-Zip 26.03 included")).padding(.top, 3)
            }
            .foregroundStyle(.secondary)
            .font(.caption)
        }
        .listStyle(.sidebar)
        .buttonStyle(.plain)
        .scrollContentBackground(.hidden)
    }
    func logPane(_ title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            ScrollView([.vertical, .horizontal]) { Text(text.isEmpty ? "—" : text).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
        }.padding(10).frame(minWidth: 180, maxWidth: .infinity)
    }
}

private struct ArchiveWelcomeAction: View {
    let title: String
    let formats: String
    let icon: ArchiveBoxIcon
    let primary: Bool
    let secondaryInk: Color
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.mikuTheme) private var miku
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    icon
                        .frame(width: 30, height: 30)
                        .foregroundStyle(primary ? Color.white : Color.accentColor)
                        .frame(width: 46, height: 46)
                        .background {
                            if primary {
                                MikuPalette.primaryGradient(miku: miku, dark: colorScheme == .dark)
                                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            } else {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(Color.accentColor.opacity(0.11))
                            }
                        }
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                Text(title)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(formats)
                    .font(.caption.monospaced())
                    .foregroundStyle(secondaryInk)
            }
            .padding(18)
            .frame(maxWidth: .infinity, minHeight: 142, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .buttonStyle(.plain)
        .archiveGlass(cornerRadius: 22)
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(hovering ? 0.40 : 0), lineWidth: 1.2)
        }
        .scaleEffect(hovering && !reduceMotion ? 1.012 : 1)
        .animation(reduceMotion ? nil : .smooth(duration: 0.20), value: hovering)
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
        .accessibilityHint(formats)
    }
}

private struct RARCommentView: View {
    @EnvironmentObject private var model: Model
    @EnvironmentObject private var language: AppLanguage
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @FocusState private var editing: Bool
    let draft: Model.RARCommentDraft

    init(draft: Model.RARCommentDraft) {
        self.draft = draft
        _text = State(initialValue: draft.text)
    }

    var body: some View {
        let bytes = text.utf8.count
        let invalid = bytes > 65_535 || text.contains("\0")
        VStack(alignment: .leading, spacing: 12) {
            Label(language.text("RAR Comment"), systemImage: "text.bubble")
                .font(.title2.weight(.semibold))
            Text(draft.archive.lastPathComponent).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(.body).focused($editing)
                .accessibilityLabel(language.text("RAR Comment"))
                .padding(6).background(.background, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
            HStack {
                Text(language.text("Clear the text to remove the comment."))
                Spacer()
                Text(language.text("{0} / 65535 UTF-8 bytes", String(bytes))).monospacedDigit()
                    .foregroundStyle(invalid ? Color.red : Color.secondary)
            }.font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button(language.text("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(language.text("Save Comment…")) { model.saveRARComment(text, draft: draft) }
                    .buttonStyle(.borderedProminent).keyboardShortcut("s", modifiers: .command)
                    .disabled(invalid || text == draft.text || !model.canEdit || model.archive != draft.archive)
            }
        }.padding(24).onAppear { editing = true }
    }
}

struct ExtractionOptionsView: View {
    @EnvironmentObject var model: Model
    @EnvironmentObject var language: AppLanguage
    @Environment(\.dismiss) var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label { Text(language.text("Extraction Options")).font(.title2.weight(.semibold)) } icon: {
                ArchiveBoxIcon.open.frame(width: 27, height: 27).foregroundStyle(.tint)
            }
            Text(language.text(model.extractionUseStaging ? "Staging uses the destination disk. Files are verified before publication." : "Direct mode asks before replacing existing files and keeps originals as backups. Failed or cancelled tasks may leave incomplete files.")).font(.caption).foregroundStyle(.secondary)
            Picker(language.text("When files already exist"), selection: $model.extractionPolicy) {
                ForEach(ExtractionPolicy.allCases, id: \.self) { Text(language.text($0.rawValue)).tag($0) }
            }.disabled(model.extractionNewFolder || !model.extractionUseStaging)
            if model.extractionUseStaging {
                Text(language.text("Update mode adds missing files and replaces existing files only when the extracted copy is newer. Replaced files are kept as backups. Folder/file conflicts and links are refused.")).font(.caption).foregroundStyle(.secondary)
            }
            Toggle(language.text("Open destination after extraction"), isOn: $model.extractionOpenFolder)
            HStack {
                Spacer()
                Button(language.text("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(language.text("Choose Extraction Location")) { model.performExtraction() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 530)
    }
}

struct PackageInspectionView: View {
    @EnvironmentObject var model: Model
    @EnvironmentObject var language: AppLanguage
    @Environment(\.dismiss) var dismiss
    private func protectionColor(_ protection: String) -> Color {
        switch protection {
        case "Encrypted", "Packer suspected": return .red
        case "Mixed": return .orange
        case "No active FairPlay encryption detected", "No known packer signatures detected", "No active encryption flag", "No encryption command": return .green
        default: return .secondary
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(language.text("Package Inspection"), systemImage: "shippingbox.fill").font(.title2.weight(.semibold))
                Spacer()
                if model.inspecting { ProgressView().controlSize(.small); Button(language.text("Cancel Task")) { model.cancelInspection() } }
                Button(language.text("Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(model.archive?.lastPathComponent ?? "").font(.callout.weight(.medium)).foregroundStyle(.secondary)
            Text(language.text("Inspection uses a temporary copy and never runs package code. You can close this panel and continue browsing.")).font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let report = model.packageReport {
                        let statusColor = protectionColor(report.protection)
                        HStack(spacing: 10) {
                            Text(language.text(report.kind.rawValue)).font(.headline)
                            Spacer()
                            Label(language.text(report.protection), systemImage: statusColor == .green ? "checkmark.shield.fill" : statusColor == .red ? "lock.shield.fill" : "exclamationmark.shield.fill")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10).padding(.vertical, 4)
                                .background(statusColor.opacity(0.14), in: Capsule())
                                .foregroundStyle(statusColor)
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(report.fields) { field in
                                HStack(alignment: .top) {
                                    Text(language.text(field.label)).foregroundStyle(.secondary).frame(width: 190, alignment: .leading)
                                    Text(language.text(field.value)).textSelection(.enabled)
                                    Spacer()
                                }
                                if field.id != report.fields.last?.id { Divider().opacity(0.4) }
                            }
                        }
                        .padding(14)
                        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.separator.opacity(0.4)))
                        ForEach(Array(report.warnings.enumerated()), id: \.offset) { _, warning in
                            Label(language.text(warning), systemImage: "exclamationmark.triangle.fill")
                                .font(.callout).foregroundStyle(.orange).textSelection(.enabled)
                        }
                        ForEach(Array(report.evidence.enumerated()), id: \.offset) { _, evidence in Text(evidence).font(.caption.monospaced()).textSelection(.enabled) }
                        ForEach(report.slices) { slice in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(slice.path).font(.caption.monospaced()).textSelection(.enabled)
                                Text(slice.architecture + " · " + language.text(slice.state)).font(.callout.weight(.medium))
                                if let cryptid = slice.cryptid { Text("cryptid=\(cryptid) · cryptoff=\(slice.cryptoff ?? 0) · cryptsize=\(slice.cryptsize ?? 0)").font(.caption).foregroundStyle(.secondary) }
                            }
                            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.separator.opacity(0.35)))
                        }
                    } else { Text(language.text(model.inspecting ? "Reading metadata and protection markers…" : "Inspection cancelled. You can retry.")).foregroundStyle(.secondary) }
                    DisclosureGroup(language.text("Task Log")) { Text(model.inspectionLog).font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button(language.text("Scan Again")) { model.inspectPackage() }.disabled(model.inspecting || model.busy)
                Spacer()
            }
        }.padding(24)
    }
}

struct CreateView: View {
    @EnvironmentObject var model: Model
    @EnvironmentObject var language: AppLanguage
    @Environment(\.dismiss) var dismiss
    @State private var password = ""
    @State private var confirmation = ""
    @State private var headers = true
    @State private var volume = "100"
    @State private var split = false
    @State private var volumeGiB = false
    @State private var recovery = 0
    @State private var options = Self.savedProfile()
    @State private var profileSaved = false
    @State private var profiles = Self.namedProfiles()
    @State private var profileName = ""
    @State private var namingProfile = false
    @State private var deletingProfile: String?
    @State private var section = 0
    private static let profilesKey = "namedCreationProfilesV1"
    private static func namedProfiles() -> [String: CreationOptions] {
        guard let data = UserDefaults.standard.data(forKey: profilesKey),
              let values = try? JSONDecoder().decode([String: CreationOptions].self, from: data) else { return [:] }
        return values.filter { (try? $0.value.validatedPatterns()) != nil }
    }
    private var trimmedName: String { profileName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var profileNames: [String] { profiles.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending } }
    private var existingName: String? { profiles.keys.first { $0.caseInsensitiveCompare(trimmedName) == .orderedSame } }
    private var validName: Bool {
        !trimmedName.isEmpty && trimmedName.count <= 48 && trimmedName.utf8.count <= 192 &&
        trimmedName.rangeOfCharacter(from: .controlCharacters) == nil
    }
    private func storeProfile(_ value: CreationOptions?, named name: String) {
        var next = profiles
        next[name] = value
        guard let data = try? JSONEncoder().encode(next) else { return }
        UserDefaults.standard.set(data, forKey: Self.profilesKey)
        profiles = next
        profileSaved = value != nil
    }
    private var profilesMenu: some View {
        Menu {
            Button(language.text("Load Default Profile")) { options = Self.savedProfile(); profileSaved = false }
            ForEach(profileNames, id: \.self) { name in
                Button {
                    if let value = profiles[name] { options = value; profileSaved = false }
                } label: { Text(verbatim: name + "  ·  " + (profiles[name]?.format.title ?? "")) }
            }
            Divider()
            Button(language.text("Save Profile As…")) { profileName = ""; namingProfile = true }
                .disabled((try? options.validatedPatterns()) == nil)
            Button(language.text("Save as Default Profile")) {
                if (try? options.validatedPatterns()) != nil, let data = try? JSONEncoder().encode(options) {
                    UserDefaults.standard.set(data, forKey: "creationProfileV1"); profileSaved = true
                }
            }.disabled((try? options.validatedPatterns()) == nil)
            if !profiles.isEmpty {
                Menu(language.text("Delete Profile…")) {
                    ForEach(profileNames, id: \.self) { name in
                        Button(role: .destructive) { deletingProfile = name } label: { Text(verbatim: name) }
                    }
                }
            }
        } label: { Label(language.text("Profiles"), systemImage: "slider.horizontal.3") }
        .fixedSize()
        .popover(isPresented: $namingProfile) {
            VStack(alignment: .leading, spacing: 12) {
                Text(language.text("Save Profile As…")).font(.headline)
                TextField(language.text("Profile Name"), text: $profileName)
                if let name = existingName {
                    Text(language.text("Replace the saved settings for “{0}”?", name)).foregroundStyle(.orange)
                } else {
                    Text(language.text("Use 1–48 characters. Only compression settings are saved.")).foregroundStyle(.secondary)
                }
                HStack {
                    Spacer()
                    Button(language.text("Cancel")) { namingProfile = false }.keyboardShortcut(.cancelAction)
                    Button(language.text(existingName == nil ? "Save" : "Replace")) {
                        storeProfile(options, named: existingName ?? trimmedName); namingProfile = false
                    }.buttonStyle(.borderedProminent).disabled(!validName || (try? options.validatedPatterns()) == nil)
                }
            }.frame(width: 310).padding()
        }
        .alert(language.text("Delete profile “{0}”?", deletingProfile ?? ""),
               isPresented: Binding(get: { deletingProfile != nil }, set: { if !$0 { deletingProfile = nil } }),
               presenting: deletingProfile) { name in
            Button(language.text("Delete"), role: .destructive) { storeProfile(nil, named: name) }
            Button(language.text("Cancel"), role: .cancel) { }
        }
    }
    private static func savedProfile() -> CreationOptions {
        guard let data = UserDefaults.standard.data(forKey: "creationProfileV1"),
              let value = try? JSONDecoder().decode(CreationOptions.self, from: data),
              (try? value.validatedPatterns()) != nil else { return CreationOptions() }
        return value
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                ArchiveBoxIcon.sealed.frame(width: 28, height: 28).foregroundStyle(.tint)
                    .padding(8).background(.tint.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(language.text("Create Archive")).font(.title2.weight(.semibold))
                    Text(language.text("{0} source items · Folder structure preserved", String(model.inputs.count)))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(language.text("Reset Options")) { options = CreationOptions(); profileSaved = false }
                profilesMenu
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(model.inputs, id: \.self) { url in
                        HStack(spacing: 8) {
                            Image(systemName: url.hasDirectoryPath ? "folder" : "doc").foregroundStyle(.secondary).frame(width: 16)
                            Text(url.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 8)
                            Text(url.deletingLastPathComponent().path).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }.help(url.path).textSelection(.enabled)
                    }
                }.padding(.horizontal, 10).padding(.vertical, 6)
            }
            .frame(height: model.inputs.count == 1 ? 30 : 52)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            Picker("", selection: $section) {
                Text(language.text("General")).tag(0)
                Text(language.text("Security & Recovery")).tag(1)
                Text(language.text("File")).tag(2)
                Text(language.text("Advanced & Times")).tag(3)
            }.pickerStyle(.segmented)
            Group {
                switch section {
                case 0:
                Form {
                    Picker(language.text("Archive Format"), selection: $options.format) {
                        ForEach(CreationFormat.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Picker(language.text("Compression Level"), selection: $options.level) {
                        ForEach(Array(["Store Only", "Fastest", "Fast", "Normal", "Good", "Best"].enumerated()), id: \.offset) { i, key in Text(language.text(key)).tag(i) }
                    }
                    Toggle(language.text("Solid Archive"), isOn: $options.solid).disabled(options.format == .zip || options.format.isTar)
                    Picker(language.text("RAR Dictionary Size"), selection: $options.dictionaryMB) {
                        ForEach([4,8,16,32,64,128,256], id: \.self) { Text("\($0) MB").tag($0) }
                    }.disabled(options.format != .rar)
                    Toggle(language.text("Split into volumes"), isOn: $split).disabled(options.format.isTar)
                    if split {
                        HStack {
                            TextField(language.text("Volume size (maximum 4 GiB)"), text: $volume)
                            Picker("", selection: $volumeGiB) { Text("MiB").tag(false); Text("GiB").tag(true) }.frame(width: 100)
                        }
                        if (try? VolumeSize.mebibytes(volume, gibibytes: volumeGiB)) == nil {
                            Label(language.text("Volume size must be positive and at most 4 GiB."), systemImage: "exclamationmark.triangle.fill")
                                .font(.caption).foregroundStyle(.orange)
                        }
                        Text(language.text("1 GiB = 1024 MiB. The final volume may be smaller. ZIP volumes use the 7-Zip split format.")).font(.caption).foregroundStyle(.secondary)
                    }
                    if options.format.isTar { Text(language.text("TAR preserves Unix modes and times. Passwords, split volumes, ACLs and extended attributes are not supported here.")).font(.caption) }
                    Toggle(language.text("Test After Archiving"), isOn: $options.testAfter)
                    Text(language.text("Solid mode can improve compression of similar files, but single-file extraction may be slower. Volumes use a new separate folder.")).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                case 1:
                Form {
                    SecureField(language.text("Password (optional)"), text: $password).disabled(options.format.isTar)
                    SecureField(language.text("Confirm password"), text: $confirmation).disabled(options.format.isTar)
                    if password != confirmation {
                        Label(language.text("Confirm password"), systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    Toggle(language.text("Encrypt file names"), isOn: $headers).disabled(password.isEmpty || options.format == .zip)
                    Text(language.text("ZIP uses AES-256 but cannot encrypt filenames; some system extractors do not support it. RAR5 / 7z support filename encryption.")).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Picker(language.text("Recovery record"), selection: $recovery) {
                        Text(language.text("None")).tag(0); Text("3%").tag(3); Text("5%").tag(5); Text("10%").tag(10)
                    }.disabled(options.format != .rar)
                    Toggle(language.text("BLAKE2 File Checksums"), isOn: $options.blake2).disabled(options.format != .rar)
                }
                case 2:
                VStack(alignment: .leading, spacing: 10) {
                    Text(language.text("Exclude Patterns (one per line)"))
                    TextEditor(text: $options.exclusions).font(.system(.body, design: .monospaced))
                        .accessibilityLabel(language.text("Exclude Patterns (one per line)")).border(.secondary.opacity(0.3))
                    Text(language.text("Examples: *.tmp or *.DS_Store. Supports * and ?. No absolute paths, .. or @ list files.")).font(.caption).foregroundStyle(.secondary)
                    Toggle(language.text("Store Already-compressed Types (RAR)"), isOn: $options.storeCompressed).disabled(options.format != .rar)
                }.padding(18)
                default:
                Form {
                    Picker(language.text("Thread Limit"), selection: $options.threads) {
                        Text(language.text("Automatic")).tag(0)
                        ForEach([1,2,4,8,16,32,64], id: \.self) { Text(String($0)).tag($0) }
                    }
                    Picker(language.text("Quick Open Information (RAR)"), selection: $options.quickOpen) {
                        Text(language.text("Automatic")).tag(0); Text(language.text("Do Not Add")).tag(1); Text(language.text("All Files")).tag(2)
                    }.disabled(options.format != .rar)
                    Section(language.text("RAR File Times")) {
                        Toggle(language.text("Store Modification Time"), isOn: $options.modifiedTime)
                        Toggle(language.text("Store Access Time"), isOn: $options.accessTime)
                        Toggle(language.text("High-precision Times"), isOn: $options.highPrecision)
                    }.disabled(options.format != .rar)
                    Text(language.text("On macOS, ctime means status-change time, not creation time. The Windows creation-time switch is omitted. ZIP / 7z use engine defaults.")).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                }
            }.formStyle(.grouped).frame(maxWidth: .infinity, maxHeight: .infinity)
            Text(language.text(profileSaved ? "Profile saved (without passwords, source paths, volume size or recovery ratio)." : "Passwords stay in memory. Creates new archives only; never replaces archives or deletes source files."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(language.text("Cancel")) { dismiss() }
                Button(language.text("Choose Save Location…")) {
                    model.create(password: password, headers: headers, volume: split ? ((try? VolumeSize.mebibytes(volume, gibibytes: volumeGiB)) ?? -1) : 0, recovery: options.format == .rar ? recovery : 0, options: options)
                }.buttonStyle(.borderedProminent)
                    .disabled(password != confirmation || (split && (try? VolumeSize.mebibytes(volume, gibibytes: volumeGiB)) == nil) || model.inputs.isEmpty || (try? options.validatedPatterns()) == nil)
            }
        }.padding(22)
            .onDisappear { password = ""; confirmation = "" }
            .onChange(of: options) { _, _ in profileSaved = false }
            .onChange(of: options.format) { _, format in if format.isTar { password = ""; confirmation = ""; split = false; recovery = 0 } }
    }
}

struct SettingsView: View {
    @EnvironmentObject var model: Model
    @EnvironmentObject var language: AppLanguage
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Form {
                    Section(language.text("Appearance")) {
                        ArchiveThemePicker()
                        Picker(language.text("Appearance"), selection: $model.appearance) {
                            Text(language.text("System Default")).tag("system")
                            Text(language.text("Light")).tag("light")
                            Text(language.text("Dark")).tag("dark")
                        }
                        Picker(language.text("Language"), selection: $language.selected) {
                            Text(language.text("System Default")).tag("system")
                            ForEach(language.packs) { pack in Text(pack.name).tag(pack.id) }
                        }
                        HStack {
                            Button(language.text("Import Language Pack…")) { language.importPack() }
                            Button(language.text("Localization Demo")) { language.showDemo() }
                        }
                        Text(language.text("Language packs contain text only; missing entries fall back to English. System dialogs and raw CLI logs may use the system or tool language.")).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Section(language.text("Extraction settings")) {
                        Toggle(language.text("Create a new subfolder (random name)"), isOn: $model.extractionNewFolder)
                        Toggle(language.text("Use extraction staging"), isOn: $model.extractionUseStaging)
                        Text(language.text("Both options are off by default. Direct extraction asks before replacing files; replaced originals are kept as backups.")).font(.caption).foregroundStyle(.secondary)
                        Picker(language.text("Memory Usage"), selection: $model.memoryMode) {
                            ForEach(MemoryMode.allCases, id: \.self) { Text(language.text($0.rawValue)).tag($0) }
                        }
                        Text(language.text("Budgets are ceilings, not preallocated RAM. Critical memory pressure or low disk space stops the task safely.")).font(.caption).foregroundStyle(.secondary)
                    }
                    Section(language.text("Archive Engines")) {
                        Text(language.text("7-Zip is included for browsing, extraction and testing. RAR creation and recovery require a separately licensed RARLAB tool.")).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 10) {
                            Label(model.sevenZip.isEmpty ? language.text("Using the built-in extraction engine") : language.text("Using a custom extraction engine"), systemImage: "checkmark.seal.fill")
                                .foregroundStyle(.green)
                            Spacer()
                            Button(language.text("Check Engine")) { model.check(model.resolvedSevenZip) }
                            Button(language.text("Use Built-in")) { model.sevenZip = ""; model.savePaths() }.disabled(model.sevenZip.isEmpty)
                        }
                        pathRow(language.text("RAR (creation and recovery)"), path: $model.rar, optional: false)
                        HStack {
                            Link(language.text("Download RAR for macOS…"), destination: URL(string: "https://www.rarlab.com/download.htm")!)
                            Link(language.text("RAR License"), destination: URL(string: "https://www.rarlab.com/license.htm")!)
                        }
                        Text(language.text("Choose macOS ARM (Apple Silicon) or x64 (Intel) on the download page. Unpack it, then select the rar executable above.")).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        pathRow(language.text("Optional custom 7zz path (blank = built-in)"), path: $model.sevenZip, optional: true)
                        HStack {
                            Button(language.text("Third-party Licenses & Source")) { if let url = Bundle.main.resourceURL?.appendingPathComponent("ThirdParty") { NSWorkspace.shared.open(url) } }
                            Spacer()
                            Text(language.text(model.status)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .formStyle(.grouped)
            }.padding(12)
        }
        .frame(width: 700, height: 640).disabled(model.busy).onDisappear { model.savePaths() }
        .alert(language.text("Operation Unsuccessful"), isPresented: Binding(get: { language.importError != nil }, set: { if !$0 { language.importError = nil } })) { Button("OK") { language.importError = nil } } message: { Text(language.importError ?? "") }
    }
    func pathRow(_ title: String, path: Binding<String>, optional: Bool) -> some View {
        let valid = (optional && path.wrappedValue.isEmpty) || FileManager.default.isExecutableFile(atPath: path.wrappedValue)
        return VStack(alignment: .leading, spacing: 6) {
            Text(title)
            HStack {
                TextField(language.text("Absolute path"), text: path).textFieldStyle(.roundedBorder)
                Button(language.text("Choose…")) { let p = NSOpenPanel(); p.canChooseDirectories = false; if p.runModal() == .OK, let url = p.url { path.wrappedValue = url.path; model.savePaths() } }
                Button(language.text("Check")) { model.check(optional && path.wrappedValue.isEmpty ? model.resolvedSevenZip : path.wrappedValue) }
                Image(systemName: valid ? "checkmark.circle.fill" : "exclamationmark.circle").foregroundStyle(valid ? .green : .orange)
            }
        }
    }
}


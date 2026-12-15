import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum WorkspacePage: String, CaseIterable, Identifiable {
    case overview, association, deletion, connection, advanced, settings, uploads
    var id: String {rawValue}
    var title: String {switch self {case .overview:return "Overview";case .association:return "Association";case .deletion:return "Deletion & Recovery";case .connection:return "Connection";case .advanced:return "Advanced";case .settings:return "Settings";case .uploads:return "Mac Upload"}}
    var symbol: String {switch self {case .overview:return "square.grid.2x2";case .association:return "link";case .deletion:return "trash";case .connection:return "network";case .advanced:return "slider.horizontal.3";case .settings:return "gearshape";case .uploads:return "arrow.up.circle"}}
}

struct ContentView: View {
    @State private var selectedPage: WorkspacePage? = .overview
    init(initialPage: WorkspacePage? = nil) {
        _selectedPage = State(initialValue:initialPage ?? .overview)
    }
    @AppStorage("interfaceLanguage") private var interfaceLanguage = "system"
    @EnvironmentObject private var model: PhotoBackupViewModel
    @EnvironmentObject private var scheduler: BackupScheduler
    @State private var immichAutoTestTask: Task<Void, Never>?
    @State private var isLogDrawerOpen: Bool = false
    @State private var showErrorsSheet: Bool = false
    @State private var connectionExpanded = TestEnvironmentBoundary.productionAccess

    @ViewBuilder private var workspaceContent: some View {
                    switch selectedPage ?? .overview {
                    case .overview:
                        RuntimeStatusView(sync:model.deletionSync,compact:true)
                        if let c = model.deletionSync.state.catalog, let m = c.matching {
                            let p = m.progress(in:c)
                            GroupBox("Library overview") {
                                VStack(alignment:.leading,spacing:14) {
                                    ProgressView(value:p.fractionComplete,total:1)
                                    Text("已核对 \(p.completedSources) / \(p.totalSources) 个项目")
                                    HStack(spacing:32) {
                                        Label("\(p.unassociatedSources ?? 0) unassociated",systemImage:"photo")
                                        Label("\(p.missingPairSources ?? 0) incomplete pairs",systemImage:"livephoto")
                                    }
                                    Button("查看关联进度") {selectedPage = .association}
                                }.frame(maxWidth:.infinity,alignment:.leading).padding(12)
                            }
                        }
                        if model.deletionSync.state.pausedReason != nil {
                            Button("查看暂停原因与处理项") {selectedPage = .deletion}.buttonStyle(.borderedProminent)
                        }
                    case .association: ForwardSyncView(sync:model.deletionSync,page:.association)
                    case .deletion: ForwardSyncView(sync:model.deletionSync,page:.deletion)
                    case .connection: connectionStatusCard
                    case .advanced: ForwardSyncView(sync:model.deletionSync,page:.advanced)
                    case .settings:
                        GroupBox("Interface") {
                            Picker("Language",selection:$interfaceLanguage) {
                                Text("System default").tag("system")
                                Text("English").tag("en")
                                Text("简体中文").tag("zh-Hans")
                            }.pickerStyle(.segmented).padding(12)
                        }
                        GroupBox("Mac Upload") {
                            VStack(alignment:.leading,spacing:10) {
                                Toggle("允许 Mac 上传／补传（独立功能，默认关闭）",isOn:$model.macUploadEnabled).disabled(TestEnvironmentBoundary.productionReadOnly)
                                Text("New media is normally uploaded by the official Immich client. This switch only controls PhotoWeft uploads.").font(.caption).foregroundStyle(.secondary)
                            }.padding(12)
                        }
                        GroupBox("Notifications") {NotificationSettingsView().padding(12)}
                    case .uploads:
                        Text("这些选项仅影响独立上传，不改变持续匹配和删除规则；上传不会自动替换删除已有资产。")
                        HStack(alignment:.top,spacing:26) {sourcesCard;destinationsCard}
                        ScheduleSettingsView()
                        Button("执行 Mac 上传任务") {model.start()}.disabled(!model.canStart)
                    }
    }

    var body: some View {
        HStack(spacing:0) {
            VStack(alignment:.leading,spacing:8) {
                Text("PhotoWeft").font(.title3.weight(.semibold)).padding(.vertical,12)
                ForEach(WorkspacePage.allCases.filter {$0 != .uploads || model.macUploadEnabled || model.isRunning}) {page in
                    Button {selectedPage = page} label: {
                        Label(LocalizedStringKey(page.title),systemImage:page.symbol)
                            .frame(maxWidth:.infinity,alignment:.leading).padding(10)
                            .background((selectedPage ?? .overview) == page ? DesignSystem.Colors.accentPrimary.opacity(0.22):Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius:8))
                    }.buttonStyle(.plain)
                }
                Spacer()
            }.padding(16).frame(width:200).frame(maxHeight:.infinity).background(DesignSystem.Colors.windowBackground)
        Divider()
        ZStack(alignment: .bottom) {
            DashboardBackground()
                .ignoresSafeArea()

            ScrollView {
                VStack(spacing: 22) {
                    workspaceContent
                    Spacer(minLength: 0)
                }
                .padding(28)
            }
            .safeAreaInset(edge: .top) { topTitleBar }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 12) {
                    if selectedPage == .association {
                        runBackupNowButton.frame(maxWidth:360).frame(maxWidth:.infinity)
                    }

                    if model.macUploadEnabled || model.isRunning {
                        progressStrip
                    } else {
                        HStack {
                            Text(UIStrings.display(model.deletionSync.busy ? model.deletionSync.activity : "匹配与删除独立控制 · 默认不上传")).font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("查看日志") { isLogDrawerOpen.toggle() }
                        }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 12)
                .padding(.bottom, 18)
                .background {
                    Rectangle()
                        .fill(.thinMaterial)
                        .overlay(alignment: .top) {
                            Divider()
                                .overlay(DesignSystem.Colors.separator.opacity(0.7))
                        }
                        .ignoresSafeArea(edges: .bottom)
                }
            }

            CollapsibleBottomDrawer(isOpen: $isLogDrawerOpen, height: 300) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 12) {
                        Spacer()
                        HStack(spacing: 8) {
                            Text("Timeout (sec)")
                                .foregroundStyle(DesignSystem.Colors.textSecondary)
                            TextField("", value: $model.timeoutSeconds, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 90)
                        }
                        .help("Maximum time in seconds to wait for each photo/file download from iCloud before timing out and moving to the next item. Can be changed while a backup is running.")
                    }

                    HStack(alignment: .top, spacing: 14) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("Log")
                                    .font(.system(.headline, design: .rounded))
                                    .foregroundStyle(DesignSystem.Colors.textSecondary)
                                Spacer()
                                Button("Download") {
                                    saveLogs()
                                }
                                .buttonStyle(.bordered)
                                .disabled(model.logLines.isEmpty)
                            }
                            LogConsoleView(lines: model.logLines, isActive: isLogDrawerOpen)
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Text("Preview")
                                .font(.system(.headline, design: .rounded))
                                .foregroundStyle(DesignSystem.Colors.textSecondary)
                            previewPanel
                        }
                        .frame(width: 280)
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 18)
            .onChange(of: isLogDrawerOpen) { isOpen in
                model.setLogVisible(isOpen)
            }
        }
        }
        .environment(\.locale,UIStrings.locale(for:interfaceLanguage))
        .tint(DesignSystem.Colors.accentPrimary)
        .onChange(of:interfaceLanguage) { _ in NotificationCenter.default.post(name:Notification.Name("PhotoWeftLanguageChanged"),object:nil) }
        .preferredColorScheme(.dark)
        .frame(minWidth: 900, minHeight: 750)
        .onAppear {
            model.deletionSync.bindAutomatic(to:model)
            #if IMMIBRIDGE_GUI_PREVIEW
            if let name = UserDefaults.standard.string(forKey:"previewPage"), let page = WorkspacePage(rawValue:name) {selectedPage = page}
            #endif
            connectionExpanded = model.deletionSync.state.catalog == nil
            model.refreshPhotosAuthorizationStatus()
            model.checkForResumableSession()
            model.setLogVisible(isLogDrawerOpen)
            scheduleImmichAutoTest()
            scheduler.bind(to: model)
        }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in
            model.deletionSync.refreshAndRecheckPrerequisites()
        }
        .onChange(of: model.destinationMode) { newMode in
            if newMode == .immich || newMode == .both {
                scheduleImmichAutoTest()
            }
        }
        .onChange(of:model.macUploadEnabled) { enabled in
            if !enabled && selectedPage == .uploads {selectedPage = .settings}
        }
        .onChange(of: model.immichApiKey) { _ in
            scheduleImmichAutoTest()
        }
        .onChange(of: model.immichServerURL) { _ in
            scheduleImmichAutoTest()
        }
        .alert("Immich Connection Failed", isPresented: $model.showImmichConnectionError) {
            if model.showLocalNetworkPermissionNeeded {
                Button("Open System Settings") {
                    model.openLocalNetworkSettings()
                }
                Button("Try Again") {
                    model.testImmich()
                }
                Button("Cancel", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: {
            Text(UIStrings.display(model.immichConnectionErrorMessage))
        }
        .sheet(isPresented: $model.showAlbumPicker) {
            AlbumPickerView()
                .environmentObject(model)
        }
    }
}

private extension ContentView {
    var topTitleBar: some View {
        ZStack {
            Rectangle()
                .fill(.thinMaterial)
                .allowsHitTesting(false)

            // Drag region (skip traffic lights area so window controls remain clickable).
            WindowDragHandle()
                .padding(.leading, 74)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            Text(LocalizedStringKey((selectedPage ?? .overview).title))
                .font(.system(.headline, design: .rounded).bold())
                .foregroundStyle(DesignSystem.Colors.textPrimary.opacity(0.9))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                .padding(.horizontal, 96) // Keep clear of traffic lights and right edge
                .offset(y: -2) // Align visually with traffic lights
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            Divider()
                .overlay(DesignSystem.Colors.separator.opacity(0.7))
        }
        .frame(height: 44)
    }

    var sourcesCard: some View {
        let badge: StatusBadge = {
            switch model.sourceMode {
            case .photos:
                return StatusBadge(kind: model.photosIsConnected ? .success : .warning, text: model.photosConnectionText)
            case .files:
                return model.customFolderPaths.isEmpty
                    ? StatusBadge(kind: .muted, text: "No Folders")
                    : StatusBadge(kind: .success, text: "\(model.customFolderPaths.count) folder(s)")
            case .both:
                if !model.photosIsConnected {
                    return StatusBadge(kind: .warning, text: model.photosConnectionText)
                }
                return model.customFolderPaths.isEmpty
                    ? StatusBadge(kind: .info, text: "Photos Only")
                    : StatusBadge(kind: .success, text: "Ready")
            }
        }()

        let showPhotos = model.sourceMode == .photos || model.sourceMode == .both
        let showFiles = model.sourceMode == .files || model.sourceMode == .both

        return BackupCardView(
            title: "Sources: Photos & Files",
            badge: badge,
            leadingIcon: AnyView(IconPlate(systemName: "photo.on.rectangle.angled")),
            isDisabled: false
        ) {
            VStack(alignment: .leading, spacing: 16) {
                Picker("Sources", selection: $model.sourceMode) {
                    Text("Photos").tag(PhotoBackupViewModel.SourceMode.photos)
                    Text("Files").tag(PhotoBackupViewModel.SourceMode.files)
                    Text("Both").tag(PhotoBackupViewModel.SourceMode.both)
                }
                .pickerStyle(.segmented)
                .controlSize(.large)
                .disabled(model.isRunning)

                if showPhotos {
                    photosSection
                        .transition(.asymmetric(
                            insertion: .opacity.combined(with: .move(edge: .top)),
                            removal: .opacity.combined(with: .move(edge: .top))
                        ))
                }

                if showPhotos && showFiles {
                    Divider()
                        .overlay(DesignSystem.Colors.separator)
                        .transition(.opacity)
                }

                if showFiles {
                    filesSection
                        .transition(.asymmetric(
                            insertion: .opacity.combined(with: .move(edge: .bottom)),
                            removal: .opacity.combined(with: .move(edge: .bottom))
                        ))
                }

                Spacer(minLength: 0)
            }
            .animation(.easeInOut(duration: 0.25), value: model.sourceMode)
        }
    }

    var photosSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(
                systemName: "photo.fill",
                title: "macOS Photos Library",
                trailing: AnyView(
                    HStack(spacing: 10) {
                        if model.photosConnectionText == "需要授权读取" {
                            Button("Grant Access") {
                                model.requestPhotosAccess()
                            }
                            .disabled(model.isRunning)
                        } else if model.photosConnectionText == "未获照片权限" {
                            Button("Open Settings") {
                                model.openPhotosPrivacySettings()
                            }
                            .disabled(model.isRunning)
                        }

                        Button {
                            model.refreshPhotosAuthorizationStatus()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(.title3, design: .rounded))
                                .foregroundStyle(DesignSystem.Colors.textSecondary)
                        }
                        .buttonStyle(.plain)
                        .help("Refresh Photos permission status.")
                    }
                )
            )

            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Text("Mode:")
                        .foregroundStyle(DesignSystem.Colors.textSecondary)
                        .frame(width: 70, alignment: .leading)
                    Picker("", selection: $model.mode) {
                        Text("Originals").tag(PhotoBackupViewModel.Mode.originals)
                        Text("Edited").tag(PhotoBackupViewModel.Mode.edited)
                        Text("Both").tag(PhotoBackupViewModel.Mode.both)
                    }
                    .pickerStyle(.segmented)
                    .disabled(model.isRunning)
                }

                HStack(spacing: 12) {
                    Text("Media:")
                        .foregroundStyle(DesignSystem.Colors.textSecondary)
                        .frame(width: 70, alignment: .leading)
                    Picker("", selection: $model.media) {
                        Text("All").tag(PhotoBackupViewModel.Media.all)
                        Text("Images").tag(PhotoBackupViewModel.Media.images)
                        Text("Videos").tag(PhotoBackupViewModel.Media.videos)
                    }
                    .pickerStyle(.segmented)
                    .disabled(model.isRunning)
                }

                HStack(spacing: 12) {
                    Text("Order:")
                        .foregroundStyle(DesignSystem.Colors.textSecondary)
                        .frame(width: 70, alignment: .leading)
                    Picker("", selection: $model.order) {
                        Text("Oldest").tag(PhotoBackupViewModel.Order.oldest)
                        Text("Newest").tag(PhotoBackupViewModel.Order.newest)
                    }
                    .pickerStyle(.segmented)
                    .disabled(model.isRunning)
                }

                HStack(spacing: 12) {
                    Text("Albums:")
                        .foregroundStyle(DesignSystem.Colors.textSecondary)
                        .frame(width: 70, alignment: .leading)
                    Picker("", selection: $model.albumSource) {
                        Text("All Photos").tag(PhotoBackupViewModel.AlbumSource.allPhotos)
                        Text("Selected").tag(PhotoBackupViewModel.AlbumSource.selectedAlbums)
                    }
                    .pickerStyle(.segmented)
                    .disabled(model.isRunning)
                }

                if model.albumSource == .selectedAlbums {
                    HStack(spacing: 12) {
                        Text("")
                            .frame(width: 70, alignment: .leading)
                        HStack(spacing: 10) {
                            Button("Choose…") {
                                model.showAlbumPicker = true
                            }
                            .disabled(model.isRunning || !model.photosIsConnected)

                            Text("\(model.selectedAlbumIds.count) selected")
                                .font(.system(.caption, design: .rounded))
                                .foregroundStyle(DesignSystem.Colors.textSecondary)

                            Spacer()

                            Button("Refresh") {
                                model.refreshAlbumsIfPossible()
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(DesignSystem.Colors.textSecondary)
                            .disabled(model.isRunning || !model.photosIsConnected)
                        }
                    }
                }
                
                HStack(spacing: 12) {
                    Text("Filter:")
                        .foregroundStyle(DesignSystem.Colors.textSecondary)
                        .frame(width: 70, alignment: .leading)

                    VStack(alignment: .leading, spacing: 6) {
                        Toggle("Enable Date Range", isOn: $model.dateFilterEnabled)
                            .toggleStyle(.switch)
                            .disabled(model.isRunning)

                        if model.dateFilterEnabled {
                            Picker("Mode", selection: $model.useRelativeDateRange) {
                                Text("Custom Range").tag(false)
                                Text("Last X Days").tag(true)
                            }
                            .pickerStyle(.segmented)
                            .disabled(model.isRunning)

                            if model.useRelativeDateRange {
                                Stepper("Last \(model.relativeDaysBack) days", value: $model.relativeDaysBack, in: 1...3650)
                                    .disabled(model.isRunning)
                            } else {
                                HStack(spacing: 8) {
                                    DatePicker("From", selection: $model.filterStartDate, displayedComponents: .date)
                                        .labelsHidden()
                                        .accessibilityLabel("From")
                                        .disabled(model.isRunning)
                                        .frame(maxWidth: 180)

                                    DatePicker("To", selection: $model.filterEndDate, displayedComponents: .date)
                                        .labelsHidden()
                                        .accessibilityLabel("To")
                                        .disabled(model.isRunning)
                                        .frame(maxWidth: 180)
                                }
                            }
                        }
                    }
                    .font(.system(.subheadline, design: .rounded))
                }

                HStack(spacing: 12) {
                    Text("Backup:")
                        .foregroundStyle(DesignSystem.Colors.textSecondary)
                        .frame(width: 70, alignment: .leading)
                    Picker("", selection: $model.backupMode) {
                        Text("Smart").tag(PhotoBackupViewModel.BackupModeUI.smartIncremental)
                        Text("Full").tag(PhotoBackupViewModel.BackupModeUI.full)
                        Text("Mirror").tag(PhotoBackupViewModel.BackupModeUI.mirror)
                    }
                    .pickerStyle(.segmented)
                    .disabled(model.isRunning)
                    .help(backupModeHelpText(model.backupMode))
                }

                HStack(spacing: 12) {
                    Text("Library:")
                        .foregroundStyle(DesignSystem.Colors.textSecondary)
                        .frame(width: 70, alignment: .leading)
                    Picker("", selection: $model.libraryScope) {
                        Text("Personal").tag(PhotoBackupViewModel.LibraryScope.personalOnly)
                        Text("Both").tag(PhotoBackupViewModel.LibraryScope.personalAndShared)
                        Text("Shared").tag(PhotoBackupViewModel.LibraryScope.sharedOnly)
                    }
                    .pickerStyle(.segmented)
                    .disabled(model.isRunning || model.albumSource == .selectedAlbums)
                    .help("Applies when Albums is set to All Photos. 'Shared' uses shared albums only; 'Both' includes personal library + shared albums.")
                }

                Toggle("Include Adjustment Data", isOn: $model.includeAdjustmentData)
                    .disabled(model.isRunning)
                    .help("When on, also exports the original photo's edit instructions (a sidecar .aae/.plist file with crop, filters, and markup) into the destination folder next to the photo. Adjustment sidecars are folder-only and are never uploaded to Immich.")

                Toggle("Include Hidden Photos", isOn: $model.includeHiddenPhotos)
                    .disabled(model.isRunning)

                Picker("Filename Format", selection: $model.filenameFormat) {
                    Text("Date + ID (default)").tag(FilenameFormat.dateAndId)
                    Text("Date + Original Name").tag(FilenameFormat.dateAndOriginal)
                    Text("Original Name Only").tag(FilenameFormat.originalOnly)
                }
                .disabled(model.isRunning)
                Text("Controls how exported files are named. 'Date + ID' uses capture date and asset ID. 'Date + Original Name' uses capture date and the original Photos filename. 'Original Name Only' uses just the original filename.")
                    .font(.caption)
                    .foregroundColor(.secondary)

            }
            .padding(14)
            .background(Color.black.opacity(0.14))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.white.opacity(0.06), lineWidth: 1)
            }
        }
    }

    var filesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(
                systemName: "folder.fill",
                title: "Files (iCloud Drive / Custom)",
                trailing: AnyView(
                    HStack(spacing: 10) {
                        Button("Add…") { model.addCustomFolders() }
                            .disabled(model.isRunning)
                        Button("Clear") { model.clearCustomFolders() }
                            .disabled(model.isRunning || model.customFolderPaths.isEmpty)
                    }
                )
            )

            VStack(alignment: .leading, spacing: 10) {
                if model.customFolderPaths.isEmpty {
                    Text("No folders selected.")
                        .foregroundStyle(DesignSystem.Colors.textSecondary)
                } else {
                    ForEach(Array(model.customFolderPaths.enumerated()), id: \.offset) { idx, path in
                        HStack(spacing: 10) {
                            Text(path)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .foregroundStyle(DesignSystem.Colors.textPrimary.opacity(0.92))
                            Spacer()
                            Button {
                                model.removeCustomFolder(at: idx)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(DesignSystem.Colors.textSecondary)
                            }
                            .buttonStyle(.plain)
                            .disabled(model.isRunning)
                        }
                    }
                }
            }
            .padding(14)
            .background(Color.black.opacity(0.14))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.white.opacity(0.06), lineWidth: 1)
            }
        }
    }

    var destinationsCard: some View {
        let badge: StatusBadge = {
            switch model.destinationMode {
            case .folder:
                return model.destinationPath.isEmpty
                    ? StatusBadge(kind: .muted, text: "Choose Folder")
                    : StatusBadge(kind: .success, text: "Ready")
            case .immich:
                if model.immichServerURL.isEmpty || model.immichApiKey.isEmpty {
                    return StatusBadge(kind: .muted, text: "Needs Setup")
                }
                return model.immichIsConnected ? StatusBadge(kind: .success, text: "Connected") : StatusBadge(kind: .info, text: model.immichTestStatus)
            case .both:
                if !model.canStartBoth {
                    return StatusBadge(kind: .muted, text: "Needs Setup")
                }
                return model.immichIsConnected ? StatusBadge(kind: .success, text: "Ready") : StatusBadge(kind: .info, text: model.immichTestStatus)
            }
        }()

        let showFolder = model.destinationMode == .folder || model.destinationMode == .both
        let showImmich = model.destinationMode == .immich || model.destinationMode == .both

        return BackupCardView(
            title: "Destinations: Folder & Immich",
            badge: badge,
            leadingIcon: AnyView(IconPlate(systemName: "externaldrive.fill")),
            isDisabled: false
        ) {
            VStack(alignment: .leading, spacing: 16) {
                Picker("Destinations", selection: $model.destinationMode) {
                    Text("Folder").tag(PhotoBackupViewModel.DestinationMode.folder)
                    Text("Immich").tag(PhotoBackupViewModel.DestinationMode.immich)
                    Text("Both").tag(PhotoBackupViewModel.DestinationMode.both)
                }
                .pickerStyle(.segmented)
                .controlSize(.large)
                .disabled(model.isRunning)

                if showFolder {
                    folderSection
                        .transition(.asymmetric(
                            insertion: .opacity.combined(with: .move(edge: .top)),
                            removal: .opacity.combined(with: .move(edge: .top))
                        ))
                }

                if showFolder && showImmich {
                    Divider()
                        .overlay(DesignSystem.Colors.separator)
                        .transition(.opacity)
                }

                if showImmich {
                    immichSection
                        .transition(.asymmetric(
                            insertion: .opacity.combined(with: .move(edge: .bottom)),
                            removal: .opacity.combined(with: .move(edge: .bottom))
                        ))
                }

                Spacer(minLength: 0)
            }
            .animation(.easeInOut(duration: 0.25), value: model.destinationMode)
        }
    }

    var folderSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(systemName: "folder.fill", title: "Folder")

            VStack(alignment: .leading, spacing: 10) {
                Text("Path")
                    .foregroundStyle(DesignSystem.Colors.textSecondary)
                HStack(spacing: 12) {
                    Text(UIStrings.display(model.destinationPath.isEmpty ? "Not set" : model.destinationPath))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(DesignSystem.Colors.textPrimary.opacity(0.92))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Change…") {
                        model.chooseDestination()
                    }
                    .disabled(model.isRunning)
                }

                Divider()
                    .overlay(DesignSystem.Colors.separator.opacity(0.6))

                VStack(alignment: .leading, spacing: 6) {
                    Text("Organize Files By")
                        .foregroundStyle(DesignSystem.Colors.textSecondary)
                    Picker("", selection: $model.folderOrganization) {
                        ForEach(PhotoBackupViewModel.FolderOrganizationUI.allCases) { opt in
                            Text(UIStrings.display(opt.displayName)).tag(opt)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(model.isRunning)
                    Text(UIStrings.display(model.folderOrganization == .byAlbum
                         ? "Files are placed in subfolders named after each Photos album. Photos in multiple albums are copied into each. Photos in no album go to _Unsorted/."
                         : "Files are placed in YYYY/MM/DD subfolders by capture date."))
                        .font(.caption)
                        .foregroundStyle(DesignSystem.Colors.textSecondary.opacity(0.85))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .background(Color.black.opacity(0.14))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.white.opacity(0.06), lineWidth: 1)
            }
        }
    }

    var immichSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(systemName: "network", title: "Immich Server")

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Text("Server URL")
                        .foregroundStyle(DesignSystem.Colors.textSecondary)
                        .frame(width: 84, alignment: .leading)
                    TextField("http://host:2283", text: Binding(
                        get: { model.immichServerURL },
                        set: { model.setImmichServerURL($0) }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .disabled(model.isRunning)
                }

                HStack(spacing: 12) {
                    Text("API Key")
                        .foregroundStyle(DesignSystem.Colors.textSecondary)
                        .frame(width: 84, alignment: .leading)
                    SecureField("x-api-key", text: $model.immichApiKey)
                        .textFieldStyle(.roundedBorder)
                        .disabled(model.isRunning)
                    if model.immichApiKey.isEmpty && !model.immichServerURL.isEmpty {
                        Button("Get Key") {
                            model.openImmichApiKeysPage()
                        }
                        .disabled(model.isRunning)
                    }
                }

                HStack {
                    Spacer()
                    Button("Test Connection") {
                        model.testImmich()
                    }
                    .disabled(model.isRunning || model.immichServerURL.isEmpty || model.immichApiKey.isEmpty)
                }

                Divider()
                    .overlay(DesignSystem.Colors.separator.opacity(0.6))

                Toggle("Sync Photos albums to Immich albums", isOn: $model.immichSyncAlbums)
                    .toggleStyle(.switch)
                    .disabled(model.isRunning)

                Toggle("Overwrite existing metadata in Immich", isOn: $model.immichMetadataOverwrite)
                    .toggleStyle(.switch)
                    .disabled(model.isRunning)
                    .help("When OFF (default): only add missing metadata (location, favorites). When ON: overwrite all metadata with Apple Photos values.")

                Divider()
                    .overlay(DesignSystem.Colors.separator.opacity(0.6))

                HStack(spacing: 12) {
                    Text("Parallel Uploads")
                        .foregroundStyle(DesignSystem.Colors.textSecondary)
                    Stepper(value: $model.immichUploadConcurrency, in: 1...16) {
                        Text("\(model.immichUploadConcurrency)")
                            .monospacedDigit()
                            .frame(width: 24)
                    }
                    .disabled(model.isRunning)
                }
                .help("Number of simultaneous uploads to Immich. Photos from iCloud Photos must be fetched one at a time before upload, so higher values mainly help with local Photos libraries.")

            }
            .padding(14)
            .background(Color.black.opacity(0.14))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(Color.white.opacity(0.06), lineWidth: 1)
            }
        }
    }

    var previewPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let img = model.thumbnail {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 280, height: 180)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(Color.white.opacity(0.06), lineWidth: 1)
                    }
                Text(model.thumbnailCaption)
                    .font(.system(.caption, design: .rounded))
                    .foregroundStyle(DesignSystem.Colors.textSecondary)
                    .lineLimit(2)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(Color.white.opacity(0.06), lineWidth: 1)
                        }
                    Text("No preview yet")
                        .font(.system(.subheadline, design: .rounded))
                        .foregroundStyle(DesignSystem.Colors.textSecondary)
                }
                .frame(width: 280, height: 180)
            }
        }
    }

    var runBackupNowButton: some View {
        Button {
            model.deletionSync.issueControl(ImmiBridgeControlRequest(command:.check), model:model)
        } label: {
            Text("立即继续关联（保留进度）")
        }
        .buttonStyle(PrimaryButtonStyle(isDestructive: false, height: 56))
        .disabled(model.deletionSync.busy || model.isRunning || !model.photosIsConnected || !model.immichIsConnected || !model.deletionSync.safetyReady || model.deletionSync.state.effectiveServiceMode != .running || model.deletionSync.state.catalog == nil)
    }

    var connectionStatusCard: some View {
        GroupBox("连接与图库") {
            VStack(alignment: .leading, spacing: 10) {
                Text("新增照片、视频由 Immich 官方客户端上传；Mac 上传为独立功能，默认关闭。")
                TextField("Immich 服务器地址", text: $model.immichServerURL).textFieldStyle(.roundedBorder).disabled(model.isRunning || model.deletionSync.busy || model.immichIsSigningIn)
                if TestEnvironmentBoundary.productionAccess {
                    Picker("登录方式",selection:$model.immichSignInMethod) {
                        ForEach(PhotoBackupViewModel.SignInMethod.allCases) {method in Text(UIStrings.display(method.label)).tag(method)}
                    }.pickerStyle(.segmented).disabled(model.immichIsSigningIn)
                }
                if TestEnvironmentBoundary.productionAccess && model.immichSignInMethod == .account {
                    TextField("Immich 账户邮箱",text:$model.immichLoginEmail).textFieldStyle(.roundedBorder).disabled(model.immichIsSigningIn)
                    SecureField("Immich 账户密码",text:$model.immichLoginPassword).textFieldStyle(.roundedBorder).disabled(model.immichIsSigningIn)
                    HStack {
                        Button(UIStrings.display(model.immichIsSigningIn ? "正在登录…":"登录 Immich")) {model.signInToImmich()}
                            .disabled(model.immichIsSigningIn || model.immichServerURL.isEmpty || model.immichLoginEmail.isEmpty || model.immichLoginPassword.isEmpty)
                        if model.immichIsConnected {Button("清除本机登录") {model.clearImmichLogin()}}
                    }
                    Text("使用 Immich 邮箱和密码；密码不保存，只在 Keychain 保存登录会话。网页登录状态与 App 独立。仅 OAuth 登录的账号可切换到 API Key。")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    SecureField("Immich API Key（不是账户密码）", text: $model.immichApiKey).textFieldStyle(.roundedBorder).disabled(model.isRunning || model.deletionSync.busy)
                }
                HStack {
                    Button("检查连接") { model.testImmich() }
                        .help("验证 App 中的会话或 API Key，不使用浏览器的登录状态。")
                        .disabled(!model.canCheckImmichCredential || model.immichServerURL.isEmpty || model.immichApiKey.isEmpty || model.immichIsSigningIn)
                    Text(UIStrings.display(model.immichTestStatus)).font(.caption)
                    Button("打开 Immich 网页") { model.deletionSync.issueControl(ImmiBridgeControlRequest(command:.openWeb), model:model) }
                        .help("只打开网页；浏览器是否已登录，与 App 是否认证成功无关。")
                    Spacer()
                    Button(UIStrings.display(model.photosIsConnected ? "刷新照片权限状态":(model.photosConnectionText == "未获照片权限" || model.photosConnectionText.contains("部分访问") ? "打开照片权限设置":"授权读取照片库"))) { model.requestPhotosAccess() }
                        .help("由你在 macOS 权限弹窗中授权；当前版本读取照片用于关联，不修改 Photos 内容。")
                }
                Text("Photos: " + UIStrings.display(model.photosConnectionText)).font(.caption)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
        }
    }

    var progressStrip: some View {
        let total = Int(model.progressTotal)
        let current = Int(model.progressValue)
        let percent: Double = (model.progressTotal > 0) ? (model.progressValue / model.progressTotal) : 0
        let immichHasExistProgress = model.isRunning && model.immichSyncInProgress && model.immichExistTotal > 0
        let immichPercent: Double = model.immichExistTotal > 0 ? (Double(model.immichExistChecked) / Double(model.immichExistTotal)) : 0

        return HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    if model.isPaused {
                        // Paused indicator
                        Image(systemName: "pause.circle.fill")
                            .foregroundStyle(Color.orange)
                        Text(UIStrings.display(total > 0 ? String(format: "Backup Paused %.1f%% (%d/%d items)", percent * 100, current, total) : "Backup Paused"))
                            .font(.system(.headline, design: .rounded).bold())
                            .foregroundStyle(Color.orange)
                    } else {
                        Text(UIStrings.display(model.isRunning && total > 0 ? String(format: "Backup Running %.1f%% (%d/%d items)", percent * 100, current, total) : "PhotoBackupUtility"))
                            .font(.system(.headline, design: .rounded).bold())
                            .foregroundStyle(DesignSystem.Colors.textPrimary.opacity(0.92))
                    }
                }

                ProgressView(value: model.progressTotal > 0 ? percent : 0)
                    .progressViewStyle(.linear)
                    .tint(model.isPaused ? Color.orange : DesignSystem.Colors.accentPrimary)

                if immichHasExistProgress {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(UIStrings.display(String(format: "Syncing with Immich %.1f%% (%d/%d)", immichPercent * 100, model.immichExistChecked, model.immichExistTotal)))
                            .font(.system(.caption, design: .rounded))
                            .foregroundStyle(DesignSystem.Colors.textSecondary)
                            .lineLimit(1)
                        ProgressView(value: immichPercent)
                            .progressViewStyle(.linear)
                            .tint(DesignSystem.Colors.textSecondary.opacity(0.7))
                    }
                }

                // iCloud download progress row
                if model.isDownloadingFromiCloud {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 4) {
                            Image(systemName: "icloud.and.arrow.down")
                                .foregroundStyle(DesignSystem.Colors.accentPrimary)
                            Text("Downloading from iCloud: \(model.iCloudDownloadAssetName)")
                            if model.iCloudDownloadAttempt > 1 {
                                Text("(retry #\(model.iCloudDownloadAttempt))")
                                    .foregroundStyle(DesignSystem.Colors.textSecondary.opacity(0.7))
                            }
                            Spacer()
                            Text("\(Int(model.iCloudDownloadProgress * 100))%")
                            Text("timeout: \(Int(model.timeoutSeconds))s")
                                .foregroundStyle(DesignSystem.Colors.textSecondary.opacity(0.6))
                            if let remaining = model.iCloudTimeoutRemaining, remaining < model.timeoutSeconds * 0.5 {
                                Text("(\(Int(remaining))s left)")
                                    .foregroundStyle(.orange)
                            }
                        }
                        .font(.system(.caption, design: .rounded))
                        .foregroundStyle(DesignSystem.Colors.textSecondary)
                        .lineLimit(1)
                        ProgressView(value: model.iCloudDownloadProgress)
                            .progressViewStyle(.linear)
                            .tint(DesignSystem.Colors.accentPrimary.opacity(0.7))
                    }
                }

                Text(UIStrings.display(model.isRunning ? model.statusText : "Idle"))
                    .font(.system(.subheadline, design: .rounded))
                    .foregroundStyle(DesignSystem.Colors.textSecondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()
                .overlay(DesignSystem.Colors.separator)
                .frame(height: 64)

            HStack(spacing: 12) {
                Group {
                    if let img = model.thumbnail {
                        Image(nsImage: img)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Color.white.opacity(0.06)
                    }
                }
                .frame(width: 54, height: 54)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.white.opacity(0.08), lineWidth: 1)
                }

                HStack(spacing: 16) {
                    VStack(spacing: 2) {
                        Text("\(model.uploadedCount)")
                            .font(.system(.title2, design: .rounded).bold())
                            .foregroundStyle(DesignSystem.Colors.accentPrimary)
                        Text("Uploaded")
                            .font(.system(.caption2, design: .rounded))
                            .foregroundStyle(DesignSystem.Colors.textSecondary)
                    }
                    VStack(spacing: 2) {
                        Text("\(model.skippedCount)")
                            .font(.system(.title2, design: .rounded).bold())
                            .foregroundStyle(Color.orange)
                        Text("Skipped")
                            .font(.system(.caption2, design: .rounded))
                            .foregroundStyle(DesignSystem.Colors.textSecondary)
                    }
                    VStack(spacing: 2) {
                        Text("\(model.replacedCount)")
                            .font(.system(.title2, design: .rounded).bold())
                            .foregroundStyle(DesignSystem.Colors.textSecondary)
                        Text("Replaced")
                            .font(.system(.caption2, design: .rounded))
                            .foregroundStyle(DesignSystem.Colors.textSecondary)
                    }
                    VStack(spacing: 2) {
                        Button {
                            showErrorsSheet = true
                        } label: {
                            VStack(spacing: 2) {
                                Text("\(model.errorCount)")
                                    .font(.system(.title2, design: .rounded).bold())
                                    .foregroundStyle(model.errorCount > 0 ? Color.red : DesignSystem.Colors.textSecondary)
                                Text("Errors")
                                    .font(.system(.caption2, design: .rounded))
                                    .foregroundStyle(DesignSystem.Colors.textSecondary)
                            }
                        }
                        .buttonStyle(.plain)
                        .help("View errors and failed uploads")
                    }
                }
                .frame(width: 220, alignment: .center)

                HStack(spacing: 10) {
                    Button {
                        isLogDrawerOpen.toggle()
                    } label: {
                        Image(systemName: "gearshape.fill")
                            .font(.system(.title3, design: .rounded))
                            .foregroundStyle(DesignSystem.Colors.textPrimary.opacity(0.85))
                            .frame(width: 36, height: 36)
                            .background(Color.white.opacity(0.08))
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(isLogDrawerOpen ? "Hide logs" : "Show logs")
                }
            }
        }
        .padding(18)
        .cardBackground()
        .frame(height: 110)
        .sheet(isPresented: $showErrorsSheet) {
            ErrorsSheetView()
                .environmentObject(model)
        }
    }

    func scheduleImmichAutoTest() {
        immichAutoTestTask?.cancel()
        guard !model.isRunning else { return }
        guard model.canCheckImmichCredential, !model.immichServerURL.isEmpty, !model.immichApiKey.isEmpty else { return }

        immichAutoTestTask = Task {
            try? await Task.sleep(nanoseconds: 700_000_000)
            if Task.isCancelled { return }
            await MainActor.run {
                model.maybeAutoTestImmich()
            }
        }
    }

    func saveLogs() {
        let text = model.logLines.map { $0.text }.joined(separator: "\n")
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmmss"
        let defaultName = "immibridge-log-\(df.string(from: Date())).txt"

        let panel = NSSavePanel()
        panel.nameFieldStringValue = defaultName
        panel.allowedContentTypes = [.plainText]
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                // best-effort: ignore write errors
            }
        }
    }
}

private func backupModeHelpText(_ mode: PhotoBackupViewModel.BackupModeUI) -> String {
    switch mode {
    case .smartIncremental:
        return "Smart Incremental: only exports items that are new or changed since the last run (tracked via a manifest in the destination)."
    case .full:
        return "Full: re-exports everything every run (no manifest-based skipping)."
    case .mirror:
        return "Mirror: like Smart Incremental, but also deletes files from the backup destination when the source no longer contains them. Never deletes from Photos/iCloud."
    }
}

private struct ErrorsSheetView: View {
    @EnvironmentObject private var model: PhotoBackupViewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Errors")
                    .font(.system(.title2, design: .rounded).bold())
                Spacer()
                Button("Copy") {
                    model.copyErrorsToClipboard()
                }
                Button("Open Failed Uploads Log") {
                    model.openFailedUploadsFolder()
                }
                .disabled(model.failedUploadCount == 0)
                Button(model.isExportingFailedUploads ? "Exporting…" : "Export Failed Assets…") {
                    model.exportFailedUploadsToFolder()
                }
                .disabled(model.isRunning || model.isExportingFailedUploads || model.failedUploadCount == 0)
                Button("Close") { dismiss() }
            }

            Text("\(model.failedUploadCount) failed upload(s) recorded (no files saved)")
                .font(.system(.subheadline, design: .rounded))
                .foregroundStyle(DesignSystem.Colors.textSecondary)

            if model.errorLines.isEmpty {
                Text("No errors captured yet.")
                    .foregroundStyle(DesignSystem.Colors.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                List(model.errorLines) { line in
                    Text(UIStrings.display(line.text))
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
        }
        .padding(16)
        .frame(minWidth: 900, minHeight: 520)
    }
}

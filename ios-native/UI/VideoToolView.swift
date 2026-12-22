import CoreTransferable
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import AVKit
import UserNotifications
import ImageIO

struct VideoToolView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @StateObject private var model: VideoToolModel
    @StateObject private var library = TranscriptLibrary()
    @StateObject private var archive = ToolArchive()
    @State private var activeTool: ToolRoute?
    @State private var ocrDraftWriteFailed = false
    @State private var archivedOCRDraftWriteFailed = false
    @State private var confirmsClosingOCR = false
    fileprivate struct ToolRoute: Identifiable {
        let id = UUID()
        let tool: MediaTool
        let source: URL?
        let name: String
        var time = 0.0
    }
    fileprivate enum MediaTool: String {
        case ocr = "图片提文案", record = "现场录音", subtitles = "视频去字幕", audio = "提取视频音频"
        case rewrite = "AI 改写去重", teleprompter = "AI 提词器", photoErase = "图片擦除", photoCutout = "一键抠图"
    }
    fileprivate enum CreateSection: String, CaseIterable, Identifiable {
        case rewrite = "AI 改写", teleprompter = "提词器", photo = "图片工作室"
        var id: String { rawValue }
    }
    fileprivate enum HistoryFilter: String, CaseIterable, Identifiable {
        case all = "全部", transcript = "文案", media = "音视频", image = "图片"
        var id: String { rawValue }
    }
    @StateObject private var appearance = BackgroundPreferences()
    @State private var backgroundPhoto: PhotosPickerItem?
    @State private var loadingBackground = false
    @State private var backgroundError: String?
    @State private var tab = 0
    @State private var pendingShares = 0
    @State private var retryableShares = 0
    @State private var quarantinedShares = 0
    @State private var shareStatus: String?
    @State private var isBackupOpen = false
    @State private var receivedInSession = false
    @State private var showReview = false
    @State private var sharedBrief: BriefEntry?
    @State private var photo: PhotosPickerItem?
    @State private var importingPhoto = false
    @State private var photoImportGeneration = 0
    @State private var photoImportTask: Task<Void, Never>?
    @State private var showFiles = false
    @State private var associatingMedia = false
    fileprivate struct ShareSheetItem: Identifiable {
        let id = UUID()
        let url: URL
    }
    @State private var shareSheetItem: ShareSheetItem?
    @State private var lastExportedURL: URL?
    @State private var query = ""
    private enum HistoryRecordID: Hashable {
        case tool(UUID), transcript(UUID)
    }
    @State private var selectingHistory = false
    @State private var selectedHistory: Set<HistoryRecordID> = []
    @State private var pendingHistoryDeletion: Set<HistoryRecordID> = []
    @State private var confirmsHistoryDeletion = false
    @State private var historyDeletionError: String?
    @State private var lastFailure: String?
    @State private var retryAction: RetryAction?
    @State private var photoPermissionDeniedFailure = false
    fileprivate enum RetryAction { case download, transcribe, saveCurrent, archive }
    @State private var historyMode = 2
    @State private var showRenewalSteps = false
    @State private var archiveFailure: String?
    @State private var receivingShare = false
    @State private var pendingAction = false
    @State private var activeActionGeneration: UInt64 = 0
    @State private var confirmsClosingReview = false
    @State private var backgroundImportGeneration = 0
    @State private var reminderGeneration = 0
    @ObservedObject private var automaticRenewal = AutomaticRenewalReminder.shared
    @State private var reminderDate = Date().addingTimeInterval(4 * 86400)
    @State private var reminderStatus = ""
    @State private var reminderIsScheduled = false
    @State private var reminderPermissionBlocked = false
    @State private var reminderTask: Task<Void, Never>?
    @AppStorage("renewalReminderRequestID") private var reminderRequestID = "videoscribe.renewal"
    @AppStorage("renewalReminderDate") private var reminderTimestamp = 0.0
    @State private var recordingActive = false
    @State private var clipboardHasContent = false
    @State private var pasteEmptyHint = false
    @State private var deferredImportedFile: (url: URL, name: String)?
    @FocusState private var shareInputFocused: Bool
    @StateObject private var networkMonitor = NetworkReachabilityMonitor()
    @StateObject private var byokStore = BYOKSettingsStore()
    @StateObject private var teleprompterStore = TeleprompterScriptStore()
    @State private var createSection: CreateSection = .rewrite
    @State private var copywritingDraft = ""
    @State private var historyFilter: HistoryFilter = .all
    @State private var showBYOKSettings = false
    @State private var copywritingBYOKOpen = false
    @State private var showTeleprompterRunner = false
    @State private var toolBusy = false
    @State private var sharedImagePending: (url: URL, name: String)?
    private let accent = Color(red: 0.0, green: 0.478, blue: 1.0)
    private let accentDeep = Color(red: 0.04, green: 0.25, blue: 0.56)
    private let glassBorder = Color(red: 0.0, green: 0.478, blue: 1.0).opacity(0.14)
    private var hasEmbeddedShareExtension: Bool {
        let appexExists = Bundle.main.builtInPlugInsURL
            .map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("VideoScribeShare.appex").path) } ?? false
        return appexExists && GroupContainer.url() != nil
    }
    private let showDeferredWorkspaces: Bool = {
        #if DEBUG
        ProcessInfo.processInfo.environment["VIDEO_SCRIBE_UITEST_WORKSPACES"] == "1"
        #else
        false
        #endif
    }()
    private var reviewTitle: String {
        guard let url = model.videoURL,
              UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) == true else { return "视频文案" }
        return model.sourceForArchiving == "现场录音" ? "录音文稿" : "音频文案"
    }

    init(transcriber: (any OnDeviceTranscribing)? = nil,
         downloader: (any PlatformVideoDownloading)? = nil,
         videoSaver: (any VideoSaving)? = nil) {
        _model = StateObject(wrappedValue: VideoToolModel(transcriber: transcriber, downloader: downloader, videoSaver: videoSaver))
    }
    private var reviewContent: AnyView {
        AnyView(
            NavigationStack {
                ReviewEditorView(model: model, library: library,
                                 save: { archiveCurrent($0) },
                                 saveTextOnly: { archiveCurrent($0, includeMedia: false) },
                                 export: export,
                                 selectMedia: { associatingMedia = true; showFiles = true },
                                 frameAction: { time in openTool(.ocr, source: model.videoURL, time: time) },
                                 subtitleAction: { openTool(.subtitles, source: model.videoURL) },
                                 audioAction: { openTool(.audio, source: model.videoURL) },
                                 rewriteAction: { text in
                                     if model.draftError != nil {
                                         confirmsClosingReview = true
                                     } else {
                                         copywritingDraft = text
                                         showReview = false
                                         tab = 5
                                         createSection = .rewrite
                                     }
                                 },
                                 teleprompterAction: { text in
                                     if model.draftError != nil {
                                         confirmsClosingReview = true
                                     } else {
                                         teleprompterStore.script = ComplianceChecker.formatForTeleprompter(text)
                                         showReview = false
                                         tab = 5
                                         createSection = .teleprompter
                                     }
                                 })
                    .id(model.transcriptID)
                    .navigationTitle("").navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .principal) {
                            HStack {
                                Text(reviewTitle).bold()
                                Text(model.shortSourceTitle).font(.caption).lineLimit(1)
                                    .truncationMode(.middle).foregroundStyle(.secondary)
                            }
                        }
                        ToolbarItem(placement: .cancellationAction) {
                            Button("返回") {
                                if model.draftError != nil {
                                    confirmsClosingReview = true
                                } else {
                                    showReview = false
                                }
                            }
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            Menu {
                                if showDeferredWorkspaces {
                                    NavigationLink("分析作品作者") {
                                        PublicReports(source: model.sourceForArchiving, lookupOnly: true)
                                    }.disabled(!model.sourceForArchiving.contains("http"))
                                }
                                Button("清除文案和重点", role: .destructive) {
                                    clearFailureState()
                                    model.clearResult()
                                    resetShareSessionIfCleared()
                                }
                                    .disabled(model.result == nil || model.isBusy || pendingAction)
                            } label: {
                                Image(systemName: "ellipsis.circle")
                            }.accessibilityLabel("文案操作")
                        }
                    }
                    .alert("草稿尚未完整保存", isPresented: $confirmsClosingReview) {
                        if model.isMediaArchiveError, let result = model.result {
                            Button("仅保存文字并返回") {
                                confirmsClosingReview = false
                                Task { @MainActor in
                                    await Task.yield()
                                    archiveCurrent(result, includeMedia: false)
                                    if model.draftError == nil { showReview = false }
                                }
                            }
                        }
                        Button("继续留在此页", role: .cancel) {}
                        Button("放弃未保存改动并返回", role: .destructive) {
                            model.discardFailedDraftChanges(in: library)
                            clearFailureState()
                            showReview = false
                        }
                    } message: {
                        Text(model.draftError ?? "当前改动暂未写入本机，可先复制文字或重试保存。")
                    }
            }
        )
    }

    private func handleFileImport(_ outcome: Result<URL, Error>) {
        let isAssociating = associatingMedia
        associatingMedia = false
        switch outcome {
        case .success(let url):
            clearFailureState()
            photo = nil
            if isAssociating {
                let expectedTranscriptID = model.transcriptID
                photoImportGeneration += 1
                let generation = photoImportGeneration
                photoImportTask?.cancel()
                importingPhoto = true
                photoImportTask = Task {
                    defer {
                        if photoImportGeneration == generation {
                            importingPhoto = false
                            photoImportTask = nil
                        }
                    }
                    do {
                        let copy = try await Task.detached(priority: .userInitiated) {
                            let access = url.startAccessingSecurityScopedResource()
                            defer { if access { url.stopAccessingSecurityScopedResource() } }
                            return try VideoToolModel.copyToPrivateTemporaryFile(url)
                        }.value
                        guard !Task.isCancelled, photoImportGeneration == generation,
                              model.transcriptID == expectedTranscriptID else {
                            try? FileManager.default.removeItem(at: copy)
                            return
                        }
                        if model.associateCopiedMedia(copy), let result = model.result {
                            archiveCurrent(result)
                            if model.draftError == nil && library.storageError == nil
                                && archive.loadError == nil && archive.deletionError == nil && historyDeletionError == nil {
                                library.pruneOrphanMedia(keeping: protectedMediaURLs())
                            }
                        } else {
                            try? FileManager.default.removeItem(at: copy)
                        }
                    } catch is CancellationError {
                    } catch {
                        if photoImportGeneration == generation {
                            model.errorMessage = "关联视频失败，文案已保留：" + error.localizedDescription
                        }
                    }
                }
            } else {
                photoImportGeneration += 1
                let generation = photoImportGeneration
                photoImportTask?.cancel()
                importingPhoto = true
                model.prepareForNewLocalSelection()
                photoImportTask = Task {
                    defer {
                        if photoImportGeneration == generation {
                            importingPhoto = false
                            photoImportTask = nil
                        }
                    }
                    do {
                        let copy = try await Task.detached(priority: .userInitiated) {
                            let access = url.startAccessingSecurityScopedResource()
                            defer { if access { url.stopAccessingSecurityScopedResource() } }
                            return try VideoToolModel.copyToPrivateTemporaryFile(url)
                        }.value
                        guard !Task.isCancelled, photoImportGeneration == generation,
                              !showReview, !model.isBusy else {
                            try? FileManager.default.removeItem(at: copy)
                            return
                        }
                        model.selectVideo(copy, sourceName: url.lastPathComponent)
                    } catch is CancellationError {
                        if photoImportGeneration == generation {
                            clearFailureState()
                            model.failLocalSelection("已取消读取所选视频。")
                        }
                    } catch {
                        if photoImportGeneration == generation {
                            clearFailureState()
                            model.failLocalSelection("无法读取所选视频：\(error.localizedDescription)")
                        }
                    }
                }
            }
        case .failure(let error):
            guard (error as NSError).code != NSUserCancelledError else { return }
            clearFailureState()
            model.errorMessage = error.localizedDescription
        }
    }

    private func handlePhotoPickerChange(_ item: PhotosPickerItem?) {
        guard let item else { return }
        clearFailureState()
        photoImportTask?.cancel()
        photoImportGeneration += 1
        let generation = photoImportGeneration
        importingPhoto = true
        model.prepareForNewLocalSelection()
        photoImportTask = Task {
            defer {
                if photoImportGeneration == generation {
                    importingPhoto = false
                    photo = nil
                    photoImportTask = nil
                }
            }
            do {
                let video = try await ImportedMovie.loadFromAlbum(item)
                guard !Task.isCancelled, photoImportGeneration == generation,
                      !showReview, !model.isBusy else {
                    try? FileManager.default.removeItem(at: video.url)
                    return
                }
                model.selectVideo(video.url, sourceName: video.originalName)
            } catch is CancellationError {
                if photoImportGeneration == generation {
                    clearFailureState()
                    model.failLocalSelection("已取消读取所选视频。")
                }
            } catch {
                if photoImportGeneration == generation {
                    clearFailureState()
                    model.failLocalSelection(error.localizedDescription)
                }
            }
        }
    }

    private func runStartupTasks() async {
        if reminderTimestamp > Date().timeIntervalSince1970 {
            reminderDate = Date(timeIntervalSince1970: reminderTimestamp)
        }
        await receiveSharedContentAsync()
        resumeHistoryDeletion()
        #if DEBUG
        if let filename = ProcessInfo.processInfo.environment["VIDEO_SCRIBE_UITEST_MEDIA"], ["sample.wav", "review.mp4", "subtitle-qa.mp4", "audio-cancel-qa.m4a"].contains(filename) {
            let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            model.importFile(root.appendingPathComponent(filename))
        }
        if ProcessInfo.processInfo.environment["VIDEO_SCRIBE_UITEST_NOTIFY"] == "1" { reminderDate = Date().addingTimeInterval(70) }
        if let platform = ProcessInfo.processInfo.environment["VIDEO_SCRIBE_UITEST_LINK"] {
            if platform == "douyin" { model.shareText = "https://v.douyin.com/2DjnuTxID58/" }
            if platform == "xhs" { model.shareText = "https://xhslink.cn/o/12QoG22xZZy" }
            if platform == "kuaishou" { model.shareText = "https://v.kuaishou.com/JlzUsGd8" }
        }
        if let routeTab = ProcessInfo.processInfo.environment["VIDEO_SCRIBE_UITEST_TAB"] {
            switch routeTab {
            case "create-rewrite":
                tab = 5
                createSection = .rewrite
            case "create-teleprompter":
                tab = 5
                createSection = .teleprompter
            case "create-photo":
                tab = 5
                createSection = .photo
            case "teleprompter-runner":
                tab = 5
                createSection = .teleprompter
                let env = ProcessInfo.processInfo.environment
                if let script = env["VIDEO_SCRIBE_UITEST_TELEPROMPTER_SCRIPT"], !script.isEmpty {
                    teleprompterStore.script = script
                }
                if let speedStr = env["VIDEO_SCRIBE_UITEST_TELEPROMPTER_SPEED"], let sp = Double(speedStr) {
                    teleprompterStore.speed = min(3.0, max(0.5, sp))
                }
                if let fontStr = env["VIDEO_SCRIBE_UITEST_TELEPROMPTER_FONT"], let fs = Double(fontStr) {
                    teleprompterStore.fontSize = min(56, max(20, fs))
                }
                if let countdownStr = env["VIDEO_SCRIBE_UITEST_TELEPROMPTER_COUNTDOWN"], let cd = Int(countdownStr) {
                    teleprompterStore.countdownSeconds = max(0, cd)
                }
                if let theme = env["VIDEO_SCRIBE_UITEST_TELEPROMPTER_THEME"] {
                    teleprompterStore.darkTheme = (theme != "light")
                }
                if let mirror = env["VIDEO_SCRIBE_UITEST_TELEPROMPTER_MIRROR"] {
                    teleprompterStore.mirrored = (mirror == "1")
                }
                teleprompterStore.cameraBackdrop = false
                showTeleprompterRunner = true
            case "records":
                tab = 4
            case "settings":
                tab = 3
            default:
                break
            }
        }
        #endif
        cleanupStartupStorage()
        refreshClipboardState()
        await refreshReminderState()
    }

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if showReview {
                    reviewContent
                } else {
                    switch tab {
                    case 0:
                        page("自媒体助手") { home }
                    case 5:
                        createTabContent
                    case 4:
                        page("记录") { history }
                    case 2:
                        page("商单管理") {
                            GroupBox("接商单") {
                                VStack(alignment: .leading, spacing: 16) {
                                    NavigationLink("读取飞书商单") { BriefReaderView() }.accessibilityIdentifier("openBrief")
                                    NavigationLink("商单记录与清单") { SavedBriefs() }
                                    NavigationLink("离线商单资料库") { OfflineBriefs() }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }
                            GroupBox("拍摄与结算") {
                                VStack(alignment: .leading, spacing: 16) {
                                    NavigationLink("拍摄指南与分镜") { ShotLibrary() }
                                    NavigationLink("商单账款") { LedgerView() }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    case 1:
                        AnyView(
                            NavigationStack {
                                AccountWorkspace(source: "")
                                    .scrollContentBackground(.hidden)
                                    .background(AppBackground().ignoresSafeArea())
                            }
                        )
                    default:
                        page("设置", showsBackToTools: false, backupDestination: true) {
                            settings
                            Button("导出数据与备份") {
                                isBackupOpen = true
                            }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 6)
                            .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 16))
                            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.black.opacity(0.06), lineWidth: 1))
                            .disabled(model.isBusy || pendingAction || importingPhoto || loadingBackground || reminderTask != nil || model.draftError != nil || receivingShare)
                            if showDeferredWorkspaces {
                                NavigationLink("数据连接设置") { CreatorServiceSettings() }
                                NavigationLink("商单读取规则") { BriefRuleSettings() }
                            }
                            VStack(spacing: 4) {
                                Text("软件开发：无锋")
                                    .accessibilityIdentifier("settingsDeveloperCredit")
                                Text(appVersionLabel)
                                    .accessibilityIdentifier("settingsAppVersion")
                            }
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 12))
                        }
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            if let expiration = automaticRenewal.expiration, automaticRenewal.isEnabled,
               !automaticRenewal.isAcknowledged, !isBackupOpen {
                TimelineView(.everyMinute) { context in
                    let remaining = expiration.timeIntervalSince(context.date)
                    if remaining > 0, remaining < 24 * 3_600 {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("签名即将到期，\(renewalTimeRemaining(remaining))", systemImage: "clock.badge.exclamationmark")
                                .accessibilityIdentifier("renewalUrgentBanner")
                            stopRenewalButton(expiration, identifier: "renewalAcknowledgeBanner")
                        }
                        .font(.footnote)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(Color.white.opacity(0.94))
                        .overlay(alignment: .top) { Divider() }
                    }
                }
            }
            bottomNavigation.disabled(isBackupOpen || receivingShare || toolBusy || (showReview && model.draftError != nil))
        }
        .background(AppBackground().ignoresSafeArea())
        .environmentObject(appearance)
        .tint(accent)
        .groupBoxStyle(UpgradeCardStyle())
        .preferredColorScheme(.light)
        .modifier(VideoToolStateObserversModifier(
            model: model,
            photo: $photo,
            importingPhoto: importingPhoto,
            isBackupOpen: isBackupOpen,
            reminderRequestID: reminderRequestID,
            onPhotoChange: handlePhotoPickerChange,
            onClearFailureState: clearFailureState,
            onClearLastFailure: { lastFailure = nil },
            onSetLastFailure: { lastFailure = $0 },
            onResetPhotoPermissionFailure: { photoPermissionDeniedFailure = false },
            onResetPasteHint: { pasteEmptyHint = false },
            onApplyDeferredAndReceive: {
                applyDeferredSharedFileIfPossible()
                receiveSharedContent()
            },
            onReceiveShared: { receiveSharedContent() },
            onRefreshReminder: { await refreshReminderState() },
            onRefreshClipboard: refreshClipboardState,
            onFinishReminder: { finishReminder(delivered: true) },
            onStartupTask: runStartupTasks
        ))
        .modifier(VideoToolShareRefreshModifier(
            archivedOCRDraftWriteFailed: archivedOCRDraftWriteFailed,
            activeToolID: activeTool?.id,
            showReview: showReview,
            sharedBriefID: sharedBrief?.id,
            showRenewalSteps: showRenewalSteps,
            shareSheetItemID: shareSheetItem?.id,
            showFiles: showFiles,
            confirmsHistoryDeletion: confirmsHistoryDeletion,
            loadingBackground: loadingBackground,
            toolBusy: toolBusy,
            showBYOKSettings: showBYOKSettings || copywritingBYOKOpen,
            showTeleprompterRunner: showTeleprompterRunner,
            draftErrorIsNil: model.draftError == nil,
            errorMessageIsNil: model.errorMessage == nil,
            onToolClosed: {
                recordingActive = false
                toolBusy = false
                if !model.isBusy && !importingPhoto && !receivingShare {
                    VideoToolModel.cleanupTemporaryFiles(keeping: protectedTemporaryURLs())
                }
                applyDeferredSharedFileIfPossible()
                receiveSharedContent()
            },
            onReceiveShared: { receiveSharedContent() }
        ))
        .modifier(VideoToolPresentationsModifier(
            model: model,
            appearance: appearance,
            showFiles: $showFiles,
            activeTool: $activeTool,
            ocrDraftWriteFailed: ocrDraftWriteFailed,
            recordingActive: recordingActive,
            toolBusy: toolBusy,
            confirmsClosingOCR: $confirmsClosingOCR,
            sharedBrief: $sharedBrief,
            showRenewalSteps: $showRenewalSteps,
            shareSheetItem: $shareSheetItem,
            retryAction: retryAction,
            archiveFailure: archiveFailure,
            photoPermissionDeniedFailure: photoPermissionDeniedFailure,
            onFileImporterResult: handleFileImport,
            toolContent: toolPage,
            onArchiveFull: { archiveCurrent($0) },
            onArchiveTextOnly: { archiveCurrent($0, includeMedia: false) },
            onOpenSystemSettings: openSystemSettings
        ))
        .sheet(isPresented: $showBYOKSettings) {
            BYOKSettingsSheet(store: byokStore)
        }
        .fullScreenCover(isPresented: $showTeleprompterRunner) {
            TeleprompterRunnerView(store: teleprompterStore) { recordedURL in
                showTeleprompterRunner = false
                guard !isInteractionLocked else { return }
                do {
                    let copied = try VideoToolModel.copyToPrivateTemporaryFile(recordedURL)
                    clearFailureState()
                    model.selectVideo(copied, sourceName: "提词器录制")
                    tab = 0
                } catch {
                    clearFailureState()
                    model.errorMessage = "载入录制视频失败：\(error.localizedDescription)"
                }
            }
            .environmentObject(appearance)
        }
    }
    private func page<Content: View>(_ title: String, showsBackToTools: Bool = false, backupDestination: Bool = false, @ViewBuilder content: () -> Content) -> VideoToolPageShell {
        VideoToolPageShell(
            title: title,
            showsBackToTools: showsBackToTools,
            backupDestination: backupDestination,
            tab: $tab,
            isBackupOpen: $isBackupOpen,
            onBackupRestored: {
                library.reloadFromDisk()
                archive.reloadFromDisk()
                appearance.reloadAfterRestore()
                if !reminderIsScheduled && reminderTimestamp > Date().timeIntervalSince1970 {
                    reminderDate = Date(timeIntervalSince1970: reminderTimestamp)
                }
                resumeHistoryDeletion()
            },
            content: AnyView(VStack(alignment: .leading, spacing: title == "自媒体助手" ? 13 : 20, content: content))
        )
    }
    private var createTabContent: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("创作功能", selection: $createSection) {
                    ForEach(CreateSection.allCases) { sec in
                        Text(sec.rawValue).tag(sec)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 6)
                .disabled(toolBusy)
                .accessibilityIdentifier("createSectionPicker")

                switch createSection {
                case .rewrite:
                    ScrollView {
                        CopywritingStudioView(
                            draftText: $copywritingDraft,
                            recentTranscripts: library.reviewRecords,
                            currentTranscriptText: model.result?.transcript,
                            byokStore: byokStore,
                            isOnline: networkMonitor.isOnline,
                            onSaveTranscript: { text, sourceName in
                                library.save(TranscriptResult(transcript: text, keyPoints: [], warnings: []), source: sourceName)
                                return library.storageError == nil
                            },
                            onSendToTeleprompter: { text in
                                teleprompterStore.script = ComplianceChecker.formatForTeleprompter(text)
                                createSection = .teleprompter
                            },
                            onBYOKSheetChange: { copywritingBYOKOpen = $0 }
                        )
                        .padding()
                    }
                    .scrollDismissesKeyboard(.interactively)
                case .teleprompter:
                    ScrollView {
                        TeleprompterSetupView(
                            store: teleprompterStore,
                            currentTranscriptText: model.result?.transcript,
                            recentTranscripts: library.reviewRecords,
                            onLaunchRunner: { showTeleprompterRunner = true }
                        )
                        .padding()
                    }
                    .scrollDismissesKeyboard(.interactively)
                case .photo:
                    PhotoStudioView(
                        initialMode: .erase,
                        initialImageURL: nil,
                        onBusyChange: { toolBusy = $0 },
                        onSaveRecord: { url, title, name in
                            try archive.save(url, title: title, kind: .image, sourceName: name)
                        }
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(AppBackground().ignoresSafeArea(edges: .top))
            .navigationTitle("创作")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private var bottomNavigation: some View {
        HStack(spacing: 4) {
            navigationButton("首页", symbol: "house.fill", inactiveSymbol: "house", index: 0)
            navigationButton("创作", symbol: "sparkles", inactiveSymbol: "sparkles", index: 5)
            navigationButton("记录", symbol: "clock.fill", inactiveSymbol: "clock", index: 4)
            navigationButton("设置", symbol: "gearshape.fill", inactiveSymbol: "gearshape", index: 3)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial)
        .background(Color.white.opacity(0.86))
        .clipShape(Capsule())
        .overlay(Capsule().stroke(Color.black.opacity(0.06), lineWidth: 1))
        .shadow(color: Color.black.opacity(0.08), radius: 14, y: 4)
        .padding(.horizontal, 18)
        .padding(.top, 4)
        .padding(.bottom, 6)
    }

    private func navigationButton(_ title: String, symbol: String, inactiveSymbol: String, index: Int) -> some View {
        let selected = tab == index
        return Button {
            showReview = false
            tab = index
        } label: {
            VStack(spacing: 3) {
                Image(systemName: selected ? symbol : inactiveSymbol)
                    .font(.system(size: 19, weight: selected ? .semibold : .regular))
                Text(title)
                    .font(.system(size: 11, weight: selected ? .semibold : .medium))
            }
            .foregroundStyle(selected ? accent : Color(red: 0.39, green: 0.45, blue: 0.55))
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(selected ? accent.opacity(0.11) : Color.clear, in: Capsule())
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(index == 4 ? "tab-records" : (index == 5 ? "tab-create" : "tab-" + String(index)))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var appVersionLabel: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        return "版本 V\(version)"
    }

    private var isInteractionLocked: Bool {
        model.isBusy || pendingAction || importingPhoto || receivingShare
    }

    private var home: some View {
        Group {
            B1HomeTopBar(
                appVersionLabel: appVersionLabel,
                usesCustomPhoto: appearance.usesCustomPhoto,
                isOnline: networkMonitor.isOnline,
                engineSummary: byokStore.hasSavedKey ? byokStore.provider.displayName : "免费引擎",
                onTapStatus: { showBYOKSettings = true },
                onOpenSettings: { tab = 3 }
            )

            B1HomeHeroLinkCard(
                model: model,
                clipboardHasContent: clipboardHasContent,
                isInteractionLocked: isInteractionLocked,
                pendingAction: pendingAction,
                importingPhoto: importingPhoto,
                receivingShare: receivingShare,
                shareInputFocused: $shareInputFocused,
                pasteEmptyHint: $pasteEmptyHint,
                accent: accent,
                glassBorder: glassBorder,
                shareQueueView: AnyView(shareQueueControls(onAccent: false)),
                onPasteAccepted: { text in
                    guard !isInteractionLocked else { return }
                    pasteEmptyHint = false
                    clearFailureState()
                    model.shareText = text
                },
                onStartDownload: { startDownloadToPhotos() },
                onStartTranscribe: { recognize() },
                onClearLink: {
                    clearFailureState()
                    model.clearLink()
                    resetShareSessionIfCleared()
                }
            )

            if let sharedImg = sharedImagePending {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label("已接收共享图片：\(sharedImg.name)", systemImage: "photo.badge.checkmark")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Spacer()
                        Button("清除") {
                            let target = sharedImg.url
                            sharedImagePending = nil
                            if activeTool?.source != target {
                                try? FileManager.default.removeItem(at: target)
                            }
                            resetShareSessionIfCleared()
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 10) {
                        Button("图片擦除") { openTool(.photoErase, source: sharedImg.url) }
                            .buttonStyle(B1HeroActionStyle(primary: true))
                        Button("一键抠图") { openTool(.photoCutout, source: sharedImg.url) }
                            .buttonStyle(B1HeroActionStyle(primary: false))
                    }
                }
                .disabled(isInteractionLocked)
                .opacity(isInteractionLocked ? 0.52 : 1)
                .padding(14)
                .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(accent.opacity(0.22), lineWidth: 1))
            }

            B1HomeBentoRow(
                isInteractionLocked: isInteractionLocked,
                accent: accent,
                onOpenSubtitles: { openTool(.subtitles, source: toolSource(for: .subtitles)) },
                onOpenTeleprompter: {
                    createSection = .teleprompter
                    tab = 5
                }
            )

            B1HomeToolGridCard(
                model: model,
                isInteractionLocked: isInteractionLocked,
                photo: $photo,
                accent: accent,
                onOpenPhotoErase: { openTool(.photoErase, source: sharedImagePending?.url) },
                onOpenPhotoCutout: { openTool(.photoCutout, source: sharedImagePending?.url) },
                onOpenRewrite: { openTool(.rewrite, source: nil) },
                onOpenOCR: { openTool(.ocr, source: toolSource(for: .ocr)) },
                onOpenRecord: { openTool(.record, source: toolSource(for: .record)) },
                onOpenAudio: { openTool(.audio, source: toolSource(for: .audio)) },
                onOpenFiles: { associatingMedia = false; showFiles = true }
            )

            if model.isBusy || importingPhoto {
                HStack(spacing: 10) {
                    if let fraction = model.progress { ProgressView(value: fraction) } else { ProgressView() }
                    Button("取消") {
                        if importingPhoto {
                            photoImportGeneration += 1
                            photoImportTask?.cancel()
                            photoImportTask = nil
                            importingPhoto = false
                            photo = nil
                            clearFailureState()
                            model.failLocalSelection("已取消读取所选视频。")
                        } else {
                            activeActionGeneration &+= 1
                            pendingAction = false
                            model.cancelActiveJob()
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.red.opacity(0.10), in: Capsule())
                    .accessibilityIdentifier("cancelActiveJob")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.white.opacity(0.94), in: RoundedRectangle(cornerRadius: 12))
            }
            if model.isBusy || model.videoURL != nil || model.hasLink || lastFailure != nil {
                Text(model.status)
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 12)
                    .background(.white.opacity(0.94), in: RoundedRectangle(cornerRadius: 10))
                    .padding(.top, 2)
            }
            if let error = lastFailure {
                B1HomeFailureCard(
                    error: error,
                    retryAction: retryAction,
                    isMediaArchiveError: model.isMediaArchiveError,
                    result: model.result,
                    pendingAction: pendingAction,
                    isModelBusy: model.isBusy,
                    importingPhoto: importingPhoto,
                    photoPermissionDeniedFailure: photoPermissionDeniedFailure,
                    accent: accent,
                    accentDeep: accentDeep,
                    onRetry: { retryFailure($0) },
                    onSaveTextOnly: { archiveCurrent($0, includeMedia: false) },
                    onOpenSystemSettings: { openSystemSettings() }
                )
            }
            if model.videoURL != nil {
                B1CurrentVideoCard(
                    model: model,
                    isInteractionLocked: isInteractionLocked,
                    pendingAction: pendingAction,
                    onSaveCurrent: { startSaveCurrentVideoToPhotos() },
                    onOpenOCR: { openTool(.ocr, source: $0) },
                    onOpenSubtitles: { openTool(.subtitles, source: $0) },
                    onOpenAudio: { openTool(.audio, source: $0) },
                    onShare: { shareSheetItem = ShareSheetItem(url: $0) },
                    onClearVideo: {
                        clearFailureState()
                        model.clearVideo(keeping: protectedTemporaryURLs(excludingCurrentVideo: true))
                        resetShareSessionIfCleared()
                    }
                )
            }
            B1ContinueCard(
                hasResult: model.result != nil,
                isInteractionLocked: isInteractionLocked,
                firstRecord: library.reviewRecords.first,
                accent: accent,
                onOpenReview: { showReview = true },
                onSelectRecord: { item in
                    photoImportGeneration += 1
                    photoImportTask?.cancel()
                    photoImportTask = nil
                    importingPhoto = false
                    clearFailureState()
                    model.restoreTranscript(item, in: library)
                    showReview = true
                }
            )
            if showDeferredWorkspaces {
                GroupBox("更多工具") {
                    let deferredLayout = typeSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                        : AnyLayout(HStackLayout(spacing: 12))
                    deferredLayout {
                        Button { tab = 2 } label: { Label("商单管理", systemImage: "doc.text").frame(minHeight: 44) }.accessibilityIdentifier("tab-2")
                        if !typeSize.isAccessibilitySize { Spacer() }
                        Button { tab = 1 } label: { Label("抖音数据", systemImage: "chart.bar").frame(minHeight: 44) }.accessibilityIdentifier("tab-1")
                    }.padding(.vertical, 2)
                }
            }
        }
    }

    private func toolSource(for tool: MediaTool) -> URL? {
        switch tool {
        case .ocr, .record, .rewrite, .teleprompter:
            return nil
        case .photoErase, .photoCutout:
            return sharedImagePending?.url
        case .subtitles:
            guard let media = model.videoURL,
                  UTType(filenameExtension: media.pathExtension)?.conforms(to: .movie) == true else {
                return nil
            }
            return media
        case .audio:
            return model.videoURL
        }
    }

    private func openTool(_ tool: MediaTool, source: URL?, time: Double = 0) {
        if tool == .ocr { ocrDraftWriteFailed = false }
        if tool == .record { recordingActive = false }
        toolBusy = false
        if tool == .audio || tool == .subtitles || tool == .photoErase || tool == .photoCutout {
            SherpaSenseVoiceTranscriber.releaseCachedRecognizer()
        }
        let name = source == nil ? "" : model.sourceForArchiving.trimmingCharacters(in: .whitespacesAndNewlines)
        activeTool = ToolRoute(tool: tool, source: source, name: name, time: time)
    }

    private func toolPage(_ route: ToolRoute) -> AnyView {
        switch route.tool {
        case .ocr:
            return AnyView(OCRTool(source: route.source, time: route.time, sourceName: route.name,
                    draftDidFail: $ocrDraftWriteFailed) { url, title, document, correction in
                let record = try archive.save(url, title: title, kind: .textImage, sourceName: document.sourceName,
                                              correction: correction)
                archive.updateOCRText(correction?.text ?? document.text, for: record.id)
                return archive.file(record)
            } onChangeText: { url, text in
                if let id = UUID(uuidString: url.deletingLastPathComponent().lastPathComponent) {
                    archive.updateOCRText(text, for: id)
                }
            })
        case .record:
            return AnyView(RecordingTool(isRecordingActive: $recordingActive, onTranscribe: { _ = beginRecordingTranscript($0) }) { url, title in
                try archive.save(url, title: title, kind: .recording)
            })
        case .subtitles:
            return AnyView(SubtitleTools(source: route.source, sourceName: route.name, onBusyChange: { toolBusy = $0 }) { url, title, name in
                try archive.save(url, title: title, kind: .video, sourceName: name)
            })
        case .audio:
            return AnyView(AudioTools(source: route.source, sourceName: route.name, onBusyChange: { toolBusy = $0 }) { url, title, name in
                try archive.save(url, title: title, kind: .audio, sourceName: name)
            })
        case .photoErase, .photoCutout:
            return AnyView(PhotoStudioView(
                initialMode: route.tool == .photoCutout ? .cutout : .erase,
                initialImageURL: route.source,
                onBusyChange: { toolBusy = $0 },
                onSaveRecord: { url, title, name in
                    try archive.save(url, title: title, kind: .image, sourceName: name)
                }
            ))
        case .rewrite:
            return AnyView(ScrollView {
                CopywritingStudioView(
                    draftText: $copywritingDraft,
                    recentTranscripts: library.reviewRecords,
                    currentTranscriptText: model.result?.transcript,
                    byokStore: byokStore,
                    isOnline: networkMonitor.isOnline,
                    onSaveTranscript: { text, sourceName in
                        library.save(TranscriptResult(transcript: text, keyPoints: [], warnings: []), source: sourceName)
                        return library.storageError == nil
                    },
                    onSendToTeleprompter: { text in
                        teleprompterStore.script = ComplianceChecker.formatForTeleprompter(text)
                        activeTool = nil
                        tab = 5
                        createSection = .teleprompter
                    },
                    onBYOKSheetChange: { copywritingBYOKOpen = $0 }
                )
                .padding()
            }.scrollDismissesKeyboard(.interactively))
        case .teleprompter:
            return AnyView(ScrollView {
                TeleprompterSetupView(
                    store: teleprompterStore,
                    currentTranscriptText: model.result?.transcript,
                    recentTranscripts: library.reviewRecords,
                    onLaunchRunner: {
                        activeTool = nil
                        showTeleprompterRunner = true
                    }
                )
                .padding()
            }.scrollDismissesKeyboard(.interactively))
        }
    }

    @discardableResult
    private func beginRecordingTranscript(_ url: URL) -> Bool {
        guard !model.isBusy, !pendingAction, !importingPhoto, !receivingShare else { return false }
        clearFailureState()
        recordingActive = false
        activeTool = nil
        tab = 0
        model.selectVideo(url, sourceName: "现场录音")
        if model.videoURL == url { recognize() }
        return true
    }

    @ViewBuilder private func archivedResult(_ item: ToolRecord) -> some View {
        let url = archive.file(item)
        if !FileManager.default.isReadableFile(atPath: url.path) {
            Text("原文件无法读取。").padding()
        } else if item.kind == .textImage {
            OCRRecordView(url: url, draftDidFail: $archivedOCRDraftWriteFailed) { text in archive.updateOCRText(text, for: item.id) }
        } else if item.kind == .image {
            SavedImageView(url: url, title: item.title)
        } else {
            SavedMediaView(url: url, title: item.title, isBusy: isInteractionLocked,
                          transcribe: item.kind == .recording ? { beginRecordingTranscript(url) } : nil)
        }
    }

    private var history: some View {
        let entries = library.reviewRecords
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matchingTranscripts = entries.filter {
            search.isEmpty || $0.title.localizedStandardContains(search) ||
                $0.source.localizedStandardContains(search) || $0.result.transcript.localizedStandardContains(search)
        }
        let matchingTools = archive.items.filter { archive.matches($0, query: search) }
        let transcripts: [SavedTranscript] = (historyFilter == .all || historyFilter == .transcript) ? matchingTranscripts : []
        let tools: [ToolRecord] = matchingTools.filter { item in
            switch historyFilter {
            case .all: return true
            case .transcript: return false
            case .media: return item.kind == .video || item.kind == .audio || item.kind == .recording
            case .image: return item.kind == .image || item.kind == .textImage
            }
        }
        let visible = Set(tools.map { HistoryRecordID.tool($0.id) } + transcripts.map { .transcript($0.id) })
        let all = Set(archive.items.map { HistoryRecordID.tool($0.id) } + entries.map { .transcript($0.id) })
        return LazyVStack(alignment: .leading, spacing: 20) {
            Picker("内容", selection: $historyMode) {
                Text("全文").tag(0); Text("重点").tag(1); Text("历史记录").tag(2)
            }.pickerStyle(.segmented)
            if historyMode == 0 {
                if let result = model.result {
                    GroupBox("全文") {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(result.transcript).textSelection(.enabled)
                            HStack(spacing: 12) {
                                Button("复制全文") { UIPasteboard.general.string = result.transcript }
                                    .frame(minHeight: 44)
                                Spacer()
                                Button("进入逐段校对") { showReview = true }
                                    .frame(minHeight: 44)
                            }
                        }
                    }
                } else {
                    GroupBox("全文") {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("当前尚未提取文案。").foregroundStyle(.secondary)
                            Text("可在「工具」提取新文案，或在「历史记录」打开已保存文稿。").font(.caption).foregroundStyle(.secondary)
                            Button("查看历史记录") { historyMode = 2 }.frame(minHeight: 44, alignment: .leading)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } else if historyMode == 1 {
                if let result = model.result {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 14) {
                            Label("重点整理", systemImage: "square.stack").font(.headline)
                            Text("按原句线索分类，请对照原视频核对。 ").font(.caption).foregroundStyle(.secondary)
                            highlightRow("核心观点", points: result.keyPoints.filter { highlightLabel($0) == "核心摘句" }, empty: "暂无独立观点摘句")
                            highlightRow("关键步骤", points: result.keyPoints.filter { highlightLabel($0) == "步骤线索" }, empty: "原文未摘选到明确步骤")
                            highlightRow("重要数字", points: result.keyPoints.filter { highlightLabel($0) == "含数字原句" }, empty: "原文未摘选到明确数字")
                            Button { UIPasteboard.general.string = result.keyPoints.joined(separator: "\n") } label: {
                                Label("复制重点", systemImage: "doc.on.doc").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(UpgradeActionStyle(primary: true))
                            .disabled(result.keyPoints.isEmpty)
                        }
                    }
                } else {
                    GroupBox("重点整理") {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("当前尚未生成重点。").foregroundStyle(.secondary)
                            Text("提取文案或从「历史记录」打开文稿后，可在此查看重点摘句。").font(.caption).foregroundStyle(.secondary)
                            Button("查看历史记录") { historyMode = 2 }.frame(minHeight: 44, alignment: .leading)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } else {
                TextField("搜索标题或文案", text: $query).textFieldStyle(.roundedBorder)
                    .padding(8)
                    .background(.white.opacity(0.94), in: RoundedRectangle(cornerRadius: 12))
                    .task(id: query.isEmpty) { if !query.isEmpty { await archive.loadOCRSearchText() } }
                Picker("分类", selection: $historyFilter) {
                    ForEach(HistoryFilter.allCases) { f in
                        Text(f.rawValue).tag(f)
                    }
                }
                .pickerStyle(.segmented)
                historyActions(visible: visible, all: all, searching: !search.isEmpty)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 12))
                if let error = archive.loadError { Text(error).foregroundStyle(.red).padding(8).background(.white.opacity(0.94), in: RoundedRectangle(cornerRadius: 8)) }
                if let error = archive.deletionError { Text(error).foregroundStyle(.red).padding(8).background(.white.opacity(0.94), in: RoundedRectangle(cornerRadius: 8)) }
                if let warning = archive.deletionWarning { Text(warning).font(.footnote).foregroundStyle(.orange).padding(8).background(.white.opacity(0.94), in: RoundedRectangle(cornerRadius: 8)) }
                if let error = historyDeletionError { Text(error).foregroundStyle(.red).padding(8).background(.white.opacity(0.94), in: RoundedRectangle(cornerRadius: 8)) }
                if let error = library.storageError { Text(error).foregroundStyle(.red).padding(8).background(.white.opacity(0.94), in: RoundedRectangle(cornerRadius: 8)) }
                if let error = library.draftReadError { Text(error).foregroundStyle(.red).padding(8).background(.white.opacity(0.94), in: RoundedRectangle(cornerRadius: 8)) }
                if let warning = library.deletionRecoveryWarning { Text(warning).font(.footnote).foregroundStyle(.orange).padding(8).background(.white.opacity(0.94), in: RoundedRectangle(cornerRadius: 8)) }
                if all.isEmpty {
                    Text("暂无记录").font(.subheadline).foregroundStyle(.secondary)
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading).background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 12))
                } else if visible.isEmpty {
                    Text("没有找到匹配的记录。").font(.subheadline).foregroundStyle(.secondary)
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading).background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 12))
                }
                if !tools.isEmpty {
                    Text("本机处理").font(.headline)
                        .padding(.horizontal, 10).padding(.vertical, 4).background(.white.opacity(0.90), in: Capsule())
                    ForEach(tools) { item in
                        let id = HistoryRecordID.tool(item.id)
                        if selectingHistory {
                            historySelectionRow(id, identifier: "selectToolRecord-" + item.id.uuidString) {
                                toolHistoryLabel(item)
                            }
                        } else {
                            HStack {
                                NavigationLink { archivedResult(item) } label: { toolHistoryLabel(item) }
                                    .accessibilityIdentifier("toolHistoryRecord-" + item.id.uuidString)
                                historyTrash(id, label: "删除" + item.title, identifier: "deleteToolRecord-" + item.id.uuidString)
                            }
                        }
                    }
                }
                if !transcripts.isEmpty {
                    Label("文稿记录", systemImage: "clock").font(.headline)
                        .padding(.horizontal, 10).padding(.vertical, 4).background(.white.opacity(0.90), in: Capsule())
                    ForEach(transcripts) { item in
                        let id = HistoryRecordID.transcript(item.id)
                        if selectingHistory {
                            historySelectionRow(id, identifier: "selectTranscriptRecord-" + item.id.uuidString) {
                                transcriptHistoryLabel(item)
                            }
                        } else {
                            HStack {
                                recordRow(item)
                                historyTrash(id, label: "删除历史记录", identifier: "deleteTranscriptRecord-" + item.id.uuidString)
                            }
                        }
                    }
                }
            }
        }
        .onChange(of: historyMode) { mode in
            if mode != 2 {
                selectedHistory.removeAll()
                selectingHistory = false
            }
        }
        .onChange(of: search) { _ in selectedHistory.removeAll() }
        .onChange(of: historyFilter) { _ in selectedHistory.removeAll() }
        .alert("删除 \(pendingHistoryDeletion.count) 条记录？", isPresented: $confirmsHistoryDeletion) {
            Button("取消", role: .cancel) { pendingHistoryDeletion.removeAll() }
            Button("确认删除", role: .destructive) { deleteHistoryRecords() }
        } message: {
            Text("删除后无法撤销。相册、文件中的原始素材和其他文稿仍引用的录音会保留。")
        }
    }

    @ViewBuilder private func historyActions(visible: Set<HistoryRecordID>, all: Set<HistoryRecordID>, searching: Bool) -> some View {
        let deleteTarget = historyFilter == .all ? all : visible
        if !all.isEmpty {
            if selectingHistory {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) { historySelectionActions(visible: visible) }
                    VStack(alignment: .leading, spacing: 12) { historySelectionActions(visible: visible) }
                }
            } else {
                let layout = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                    : AnyLayout(HStackLayout(spacing: 12))
                layout {
                    Button("选择记录") { selectingHistory = true }
                        .frame(minHeight: 44)
                        .disabled(visible.isEmpty)
                    if !typeSize.isAccessibilitySize { Spacer() }
                    if !searching {
                        Button(historyFilter == .all ? "全部删除" : "删除当前分类", role: .destructive) { confirmHistoryDeletion(deleteTarget) }
                            .frame(minHeight: 44)
                            .disabled(model.isBusy || pendingAction || deleteTarget.isEmpty)
                    }
                }
            }
        }
    }

    @ViewBuilder private func historySelectionActions(visible: Set<HistoryRecordID>) -> some View {
        let visibleSelected = selectedHistory.intersection(visible)
        let hasSelectedAll = !visible.isEmpty && visibleSelected == visible
        Button(hasSelectedAll ? "取消全选" : "全选当前结果") {
            if hasSelectedAll { selectedHistory.subtract(visible) }
            else { selectedHistory.formUnion(visible) }
        }
        .frame(minHeight: 44)
        .disabled(visible.isEmpty)
        Button("删除所选（\(selectedHistory.count)）", role: .destructive) {
            confirmHistoryDeletion(selectedHistory)
        }
        .frame(minHeight: 44)
        .disabled(selectedHistory.isEmpty || model.isBusy || pendingAction)
        Button("完成") {
            selectedHistory.removeAll()
            selectingHistory = false
        }
        .frame(minHeight: 44)
    }

    private func historySelectionRow<Label: View>(_ id: HistoryRecordID, identifier: String,
                                                   @ViewBuilder label: () -> Label) -> some View {
        let selected = selectedHistory.contains(id)
        return Button {
            if selected { selectedHistory.remove(id) }
            else { selectedHistory.insert(id) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .accessibilityHidden(true)
                label()
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(selected ? "已选中" : "未选中")
        .accessibilityIdentifier(identifier)
    }

    private func historyTrash(_ id: HistoryRecordID, label: String, identifier: String) -> some View {
        Button(role: .destructive) { confirmHistoryDeletion([id]) } label: {
            Image(systemName: "trash").frame(width: 44, height: 44)
        }
        .disabled(model.isBusy || pendingAction)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }

    private func toolHistoryLabel(_ item: ToolRecord) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.title).foregroundStyle(.primary)
            if item.kind == .textImage, OCRCorrection.exists(beside: archive.file(item)) {
                Text("校对草稿").font(.caption).foregroundStyle(.secondary)
            }
            if let name = item.sourceName, !name.isEmpty { Text(name).font(.subheadline).lineLimit(2).foregroundStyle(.secondary) }
            Text(item.date.formatted()).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.white.opacity(0.94), in: RoundedRectangle(cornerRadius: 14))
    }

    private func confirmHistoryDeletion(_ ids: Set<HistoryRecordID>) {
        guard !ids.isEmpty, !model.isBusy, !pendingAction else { return }
        pendingHistoryDeletion = ids
        confirmsHistoryDeletion = true
    }

    private func deleteHistoryRecords() {
        let requested = pendingHistoryDeletion
        pendingHistoryDeletion.removeAll()
        guard !model.isBusy, !pendingAction else { return }
        let transcripts: Set<UUID> = Set(requested.compactMap {
            if case .transcript(let id) = $0 { return id }
            return nil
        })
        let tools: Set<UUID> = Set(requested.compactMap {
            if case .tool(let id) = $0 { return id }
            return nil
        })
        do {
            let confirmed = try archive.queueDeletion(HistoryDeletionRequest(transcripts: transcripts, tools: tools))
            applyHistoryDeletion(confirmed)
        } catch {
            historyDeletionError = "无法登记删除，记录已保留。\n" + error.localizedDescription
        }
    }

    private func resumeHistoryDeletion() {
        do {
            if let confirmed = try archive.queuedDeletion() {
                applyHistoryDeletion(confirmed)
            } else {
                archive.finishDeletions(keepRecording: library.retainsMedia)
            }
        } catch {
            historyDeletionError = "无法读取上次删除操作，原记录已保留。"
        }
    }

    private func applyHistoryDeletion(_ confirmed: HistoryDeletionRequest) {
        historyDeletionError = nil
        let currentMedia = model.videoURL
        let wasReadable = currentMedia.map { FileManager.default.isReadableFile(atPath: $0.path) } ?? false
        let deletedCurrentTranscript = model.transcriptID.map { confirmed.transcripts.contains($0) } ?? false
        let deletedTranscripts = library.delete(confirmed.transcripts,
                                                keeping: protectedMediaURLs(excludingCurrentTranscript: deletedCurrentTranscript))
        if let current = model.transcriptID, deletedTranscripts.contains(current) {
            clearFailureState()
            model.clearResult()
            resetShareSessionIfCleared()
        }
        let liveTools = Set(archive.items.map(\.id))
        let deletedTools = archive.delete(confirmed.tools.intersection(liveTools)) { url in
            library.retainsMedia(at: url) || (model.result != nil && model.videoURL?.standardizedFileURL == url.standardizedFileURL)
        }
        if let currentMedia, wasReadable, !FileManager.default.isReadableFile(atPath: currentMedia.path) {
            clearFailureState()
            model.clearVideo(keeping: protectedTemporaryURLs())
            resetShareSessionIfCleared()
        }
        selectedHistory.subtract(deletedTranscripts.map(HistoryRecordID.transcript))
        selectedHistory.subtract(deletedTools.map(HistoryRecordID.tool))
        if selectedHistory.isEmpty { selectingHistory = false }
        do {
            try archive.finishQueuedDeletion(confirmed, library: library)
        } catch {
            historyDeletionError = "删除已处理，重新打开应用后会重新核对结果。"
        }
        if archive.loadError == nil && archive.deletionError == nil && historyDeletionError == nil {
            library.pruneOrphanMedia(keeping: protectedMediaURLs())
        }
    }

    private func highlightRow(_ title: String, points: [String], empty: String) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
        return layout {
            Text(title).font(.caption.bold()).padding(7).background(accent.opacity(0.1), in: Capsule()).fixedSize()
            if points.isEmpty { Text(empty).font(.subheadline).foregroundStyle(.secondary) }
            else { Text(points.prefix(3).joined(separator: "\n")).font(.subheadline).textSelection(.enabled) }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    private func highlightLabel(_ text: String) -> String {
        if text.range(of: "[0-9０-９]", options: .regularExpression) != nil { return "含数字原句" }
        if ["首先", "然后", "最后", "步骤", "第一", "第二", "先", "再"].contains(where: text.contains) { return "步骤线索" }
        return "核心摘句"
    }
    private func recordRow(_ item: SavedTranscript) -> some View {
        Button {
            photoImportGeneration += 1
            photoImportTask?.cancel()
            photoImportTask = nil
            importingPhoto = false
            clearFailureState()
            model.restoreTranscript(item, in: library)
            showReview = true
        } label: {
            transcriptHistoryLabel(item)
        }.buttonStyle(.plain).disabled(model.isBusy || pendingAction || importingPhoto || receivingShare)
            .accessibilityIdentifier("historyRecord-" + item.id.uuidString)
    }

    private func transcriptHistoryLabel(_ item: SavedTranscript) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(item.title).foregroundStyle(.primary).lineLimit(2)
            if library.drafts[item.id] != nil { Text("本机草稿").font(.caption).foregroundStyle(.secondary) }
            Text(item.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.white, in: RoundedRectangle(cornerRadius: 14))
    }

    private var settings: some View {
        Group {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "wand.and.stars").font(.title).foregroundStyle(accent)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("AI 文案引擎与违禁词库").font(.headline)
                        Text("当前激活：\(byokStore.activeEngineSummary)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text("未填 Key 默认免费（含 Apple\u{00A0}智\u{2060}能），支持自备 DeepSeek / 豆包 / Gemini / MiniMax。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                Button("配置模型 Key 与自定义避讳词") {
                    showBYOKSettings = true
                }
                .buttonStyle(UpgradeActionStyle(primary: false))
                .accessibilityIdentifier("openBYOKSettings")
            }
            .padding(16)
            .background(.white.opacity(0.94), in: RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(accent.opacity(0.15), lineWidth: 1))

            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "calendar.badge.clock").font(.title).foregroundStyle(accent)
                    VStack(alignment: .leading, spacing: 5) {
                        Text("续签提醒").font(.headline)
                        if let expiration = automaticRenewal.expiration {
                            TimelineView(.everyMinute) { context in
                                Text("当前签名有效至 \(Self.renewalDateFormatter.string(from: expiration))，\(renewalTimeRemaining(expiration.timeIntervalSince(context.date)))")
                                    .accessibilityIdentifier("renewalSignatureExpiration")
                            }.font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text(reminderIsScheduled ? "已预约：\(Date(timeIntervalSince1970: reminderTimestamp).formatted(date: .abbreviated, time: .shortened))" : "按所选日期提醒一次，续签后请重设。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                }
                if let expiration = automaticRenewal.expiration {
                    Toggle("开启通知", isOn: Binding(get: { automaticRenewal.isEnabled }, set: { enabled in
                        Task { await automaticRenewal.setEnabled(enabled) }
                    })).tint(accent).accessibilityIdentifier("renewalNotificationToggle")
                    Text("到期前 48、24、6 小时提醒。")
                        .font(.caption).foregroundStyle(.secondary)
                    if automaticRenewal.isEnabled {
                        if automaticRenewal.isAcknowledged {
                            Button("恢复本轮提醒") {
                                automaticRenewal.restoreCurrentCycle()
                            }
                            .frame(minHeight: 44, alignment: .leading)
                            .accessibilityIdentifier("renewalRestoreSettings")
                        } else {
                            stopRenewalButton(expiration, identifier: "renewalAcknowledgeSettings")
                        }
                    }
                } else {
                    DatePicker("提醒日期", selection: Binding(get: { reminderDate }, set: { date in
                        let previous = reminderDate
                        reminderDate = date
                        if reminderIsScheduled { scheduleReminder(revertToOnFailure: previous) }
                    }), in: Date()...)
                    .environment(\.calendar, Calendar(identifier: .gregorian))
                    .disabled(reminderTask != nil)
                    .accessibilityIdentifier("renewalManualDate")
                    Toggle("开启通知", isOn: Binding(get: { reminderIsScheduled }, set: { enabled in
                        if enabled { scheduleReminder() } else { disableReminder() }
                    })).tint(accent).disabled(reminderTask != nil).accessibilityIdentifier("renewalNotificationToggle")
                }
                let status = automaticRenewal.expiration == nil ? reminderStatus : automaticRenewal.status
                if !status.isEmpty {
                    Text(status).font(.footnote).accessibilityIdentifier("renewalStatus")
                }
                if automaticRenewal.expiration == nil ? reminderPermissionBlocked : automaticRenewal.permissionBlocked {
                    Button("打开系统通知设置") {
                        guard let url = URL(string: UIApplication.openNotificationSettingsURLString) else { return }
                        UIApplication.shared.open(url)
                    }
                    .frame(minHeight: 44, alignment: .leading)
                }
                Button("查看续签步骤") { showRenewalSteps = true }
                    .frame(minHeight: 44, alignment: .leading)
            }.padding(16).background(.white.opacity(0.94), in: RoundedRectangle(cornerRadius: 18))
                .overlay(RoundedRectangle(cornerRadius: 18).stroke(accent.opacity(0.15), lineWidth: 1))
            appearanceSettings
            GroupBox {
                VStack(alignment: .leading, spacing: 14) {
                    Label("分享导入", systemImage: "square.and.arrow.up").font(.headline)
                    if hasEmbeddedShareExtension {
                        Text("在视频的系统分享菜单中选择“自媒体助手”。找不到时，复制链接并回“首页”点“粘贴”。").font(.subheadline)
                        let diagramLayout = typeSize.isAccessibilitySize
                            ? AnyLayout(VStackLayout(spacing: 12))
                            : AnyLayout(HStackLayout(spacing: 24))
                        diagramLayout {
                            VStack(spacing: 8) { Image(systemName: "link.circle.fill").font(.largeTitle).foregroundStyle(.secondary); Text("分享链接").font(.caption) }
                            Image(systemName: typeSize.isAccessibilitySize ? "arrow.down" : "arrow.right").foregroundStyle(.secondary)
                            VStack(spacing: 8) { Image(systemName: "play.rectangle.fill").font(.largeTitle).foregroundStyle(accent); Text("自媒体助手").font(.caption.bold()) }
                            if !typeSize.isAccessibilitySize { Spacer() }
                            Image(systemName: "ellipsis.circle").font(.title2).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity).padding(18).background(Color.black.opacity(0.03), in: RoundedRectangle(cornerRadius: 14))
                        Button("接收已分享内容") { receiveSharedContent(next: true) }
                            .font(.caption)
                            .frame(minHeight: 44, alignment: .leading)
                            .disabled(isInteractionLocked)
                        shareQueueControls()
                    } else {
                        Text("当前侧载安装包未包含系统分享扩展（避免与个人签名插件冲突）。请在其他应用点“复制链接”，再回到“首页”点击“粘贴”导入。").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private static let renewalDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "yyyy/MM/dd HH:mm"
        return formatter
    }()

    private func renewalTimeRemaining(_ seconds: TimeInterval) -> String {
        guard seconds > 0 else { return "已到期" }
        let hours = Int(seconds / 3_600)
        if hours >= 24 { return "剩余 \(hours / 24) 天 \(hours % 24) 小时" }
        if hours > 0 { return "剩余 \(hours) 小时 \(Int(seconds / 60) % 60) 分钟" }
        return seconds >= 60 ? "剩余 \(Int(seconds / 60)) 分钟" : "剩余不到 1 分钟"
    }

    private func stopRenewalButton(_ expiration: Date, identifier: String) -> some View {
        Button("本轮已续签，停止剩余提醒") {
            Task { await automaticRenewal.acknowledge(expiration) }
        }
        .frame(minHeight: 44, alignment: .leading)
        .accessibilityIdentifier(identifier)
    }
    private var appearanceSettings: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 14) {
                Label("背景设置", systemImage: "paintpalette").font(.headline)
                AppBackground(preview: true)
                    .frame(height: 164)
                    .overlay(alignment: .bottomLeading) {
                        Text(appearance.currentTitle)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(.white, in: RoundedRectangle(cornerRadius: 7))
                            .padding(8)
                            .accessibilityIdentifier("currentBackground")
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 11))
                backgroundChoices("场景照片", presets: [.coast, .portrait, .desk])
                backgroundChoices("质感背景", presets: [.paper, .silk, .linen])
                VStack(alignment: .leading, spacing: 6) {
                    let fadeHeaderLayout = typeSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                        : AnyLayout(HStackLayout(spacing: 8))
                    fadeHeaderLayout {
                        Text("淡化背景")
                        if !typeSize.isAccessibilitySize { Spacer() }
                        Text("\(Int((appearance.fade * 100).rounded()))%").monospacedDigit()
                    }.font(.subheadline)
                    Slider(value: Binding(get: { appearance.fade }, set: { appearance.setFade($0) }),
                           in: BackgroundPreferences.fadeRange, step: 0.05)
                        .accessibilityLabel("淡化背景")
                        .accessibilityIdentifier("backgroundFade")
                }
                PhotosPicker(selection: $backgroundPhoto, matching: .images) {
                    Label(loadingBackground ? "正在处理图片…" : "从相册选图", systemImage: "photo").frame(maxWidth: .infinity)
                }.buttonStyle(UpgradeActionStyle()).disabled(loadingBackground)
                    .accessibilityIdentifier("chooseBackgroundPhoto")
                if appearance.image != nil && !appearance.usesCustomPhoto {
                    Button("使用上次自选照片") {
                        backgroundImportGeneration += 1
                        loadingBackground = false
                        backgroundPhoto = nil
                        appearance.useCustomPhoto()
                    }
                        .frame(minHeight: 44, alignment: .leading)
                        .accessibilityIdentifier("useCustomBackground")
                }
                if let backgroundError { Text(backgroundError).font(.footnote).foregroundStyle(.red) }
                Button("恢复默认背景") {
                    backgroundImportGeneration += 1
                    loadingBackground = false
                    backgroundPhoto = nil
                    appearance.reset()
                    backgroundError = nil
                }.font(.subheadline).frame(minHeight: 44, alignment: .leading)
                Text("自选照片仅保存在本机。").font(.caption).foregroundStyle(.secondary)
            }
        }
        .onChange(of: backgroundPhoto) { item in
            guard let item else { return }
            backgroundImportGeneration += 1
            let generation = backgroundImportGeneration
            loadingBackground = true
            backgroundError = nil
            Task {
                defer {
                    if backgroundImportGeneration == generation {
                        loadingBackground = false
                        backgroundPhoto = nil
                    }
                }
                do {
                    guard let data = try await item.loadTransferable(type: Data.self) else { throw BackgroundFailure.unreadable }
                    guard backgroundImportGeneration == generation else { return }
                    try await appearance.importImage(data, shouldApply: { backgroundImportGeneration == generation })
                } catch is CancellationError {
                } catch {
                    if backgroundImportGeneration == generation {
                        backgroundError = "图片未更换，原背景已保留。" + error.localizedDescription
                    }
                }
            }
        }
    }

    private func backgroundChoices(_ title: String, presets: [BackgroundPreset]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.weight(.semibold))
            let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: typeSize.isAccessibilitySize ? 1 : 3)
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(presets) { preset in
                    let selected = appearance.preset == preset
                    Button {
                        backgroundImportGeneration += 1
                        loadingBackground = false
                        backgroundPhoto = nil
                        appearance.choose(preset)
                    } label: {
                        VStack(spacing: 5) {
                            BackgroundArtwork(image: Image(preset.asset), alignment: .bottom)
                                .frame(height: 62)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                                .overlay(alignment: .topTrailing) {
                                    if selected {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(accent)
                                            .background(.white, in: Circle())
                                            .padding(5)
                                    }
                                }
                                .allowsHitTesting(false)
                            Text(preset.title).font(.caption.weight(.semibold)).foregroundStyle(.primary)
                                .lineLimit(2)
                        }
                        .padding(4)
                        .frame(maxWidth: .infinity)
                        .background(.white, in: RoundedRectangle(cornerRadius: 9))
                        .overlay(RoundedRectangle(cornerRadius: 9).stroke(selected ? accent : Color.black.opacity(0.12),
                                                                         lineWidth: selected ? 1.5 : 1))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .accessibilityLabel(preset.title)
                        .accessibilityIdentifier(preset.asset)
                        .accessibilityValue(selected ? "已选择" : "未选择")
                }
            }
        }
    }

    private func disableReminder() {
        reminderGeneration += 1
        reminderTask?.cancel(); reminderTask = nil
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [reminderRequestID, "videoscribe.renewal"])
        reminderTimestamp = 0
        reminderIsScheduled = false
        reminderStatus = "提醒已关闭。"
    }
    @ViewBuilder private func shareQueueControls(onAccent: Bool = false) -> some View {
        let foreground: Color = onAccent ? .white : .secondary
        if pendingShares > 0 {
            Button("接收下一条分享（待处理 \(pendingShares) 条）") {
                receiveSharedContent(next: true)
            }
            .frame(minHeight: 44)
            .tint(onAccent ? .white : accent)
            .disabled(model.isBusy || pendingAction || importingPhoto || receivingShare)
            .accessibilityIdentifier("receiveNextShare")
        }
        if retryableShares > 0 {
            Button("重试未接收的分享（\(retryableShares) 条）") {
                receiveSharedContent(retry: true)
            }
            .frame(minHeight: 44)
            .tint(onAccent ? .white : accent)
            .disabled(model.isBusy || pendingAction || importingPhoto || receivingShare)
            .accessibilityIdentifier("retrySharedContent")
        }
        if quarantinedShares > 0 {
            Text("有 \(quarantinedShares) 条分享的内容或附件无法读取，已保留并跳过。")
                .font(.caption).foregroundStyle(foreground).accessibilityIdentifier("skippedShares")
        }
        if let shareStatus {
            Text(shareStatus).font(.caption).foregroundStyle(foreground).accessibilityIdentifier("shareQueueStatus")
        }
    }

    private var canReceiveSharedContent: Bool {
        !model.isBusy
            && !pendingAction
            && !importingPhoto
            && !loadingBackground
            && !receivingShare
            && !toolBusy
            && !isBackupOpen
            && !archivedOCRDraftWriteFailed
            && activeTool == nil
            && !showReview
            && sharedBrief == nil
            && !showRenewalSteps
            && shareSheetItem == nil
            && !showFiles
            && !confirmsHistoryDeletion
            && !showBYOKSettings
            && !copywritingBYOKOpen
            && !showTeleprompterRunner
            && model.errorMessage == nil
    }

    private struct ShareReceiveOutcome: Sendable {
        let readyCount: Int
        let retryableCount: Int
        let quarantinedCount: Int
        let unavailableCount: Int
        let consumedPayload: ShareInbox.Payload?
        let copiedFileURL: URL?
        let sourceName: String?
        let statusMessage: String?
    }

    private func refreshClipboardState() {
        clipboardHasContent = UIPasteboard.general.hasStrings || UIPasteboard.general.hasURLs
    }

    private func applyDeferredSharedFileIfPossible() {
        guard let pending = deferredImportedFile, !model.isBusy, !importingPhoto else { return }
        deferredImportedFile = nil
        clearFailureState()
        shareStatus = nil
        model.selectVideo(pending.url, sourceName: pending.name)
    }

    private func receiveSharedContent(next: Bool = false, retry: Bool = false) {
        guard canReceiveSharedContent else { return }
        Task { @MainActor in
            await receiveSharedContentAsync(next: next, retry: retry)
        }
    }

    @MainActor
    private func receiveSharedContentAsync(next: Bool = false, retry: Bool = false) async {
        guard canReceiveSharedContent else { return }
        guard let root = GroupContainer.url() else {
            if next || retry {
                clearFailureState()
                shareStatus = "无法访问系统共享容器，请在“首页”粘贴链接或从相册/文件导入。"
            }
            return
        }
        if model.draftError != nil {
            shareStatus = "请先重试保存当前草稿，再接收分享内容。"
            return
        }
        let shouldConsume = !receivedInSession || next || retry
        receivingShare = true
        defer { receivingShare = false }
        let outcome: ShareReceiveOutcome
        do {
            outcome = try await Task.detached(priority: .userInitiated) {
                let queue = ShareInbox(root: root)
                let snapshot = try queue.scan()
                var statusMessage: String? = snapshot.unavailableCount > 0 ? "部分分享暂时无法读取，其他分享可以继续接收。" : nil
                if !shouldConsume {
                    return ShareReceiveOutcome(
                        readyCount: snapshot.ready.count,
                        retryableCount: snapshot.retryable.count,
                        quarantinedCount: snapshot.quarantinedCount,
                        unavailableCount: snapshot.unavailableCount,
                        consumedPayload: nil,
                        copiedFileURL: nil,
                        sourceName: nil,
                        statusMessage: statusMessage
                    )
                }
                let candidates = retry ? snapshot.retryable : snapshot.ready
                var consumedPayload: ShareInbox.Payload?
                var copiedFileURL: URL?
                var sourceName: String?
                for entry in candidates {
                    var candidateCopy: URL?
                    var candidateName: String?
                    do {
                        let accepted = try queue.receive(entry) { payload in
                            guard case .file(let source) = payload else { return true }
                            do {
                                candidateCopy = try VideoToolModel.copyToPrivateTemporaryFile(source)
                                candidateName = source.lastPathComponent
                                return true
                            } catch {
                                statusMessage = "有视频暂时无法复制，可在分享列表重试。"
                                return false
                            }
                        }
                        if accepted {
                            consumedPayload = entry.payload
                            copiedFileURL = candidateCopy
                            sourceName = candidateName
                            break
                        } else if let candidateCopy {
                            try? FileManager.default.removeItem(at: candidateCopy)
                        }
                    } catch {
                        if let candidateCopy { try? FileManager.default.removeItem(at: candidateCopy) }
                        statusMessage = "有分享暂时无法接收，原内容已保留。"
                    }
                }
                let remaining: ShareInbox.Snapshot?
                do {
                    remaining = try queue.scan()
                } catch {
                    remaining = nil
                }
                if let remaining {
                    if remaining.unavailableCount > 0 {
                        statusMessage = "部分分享暂时无法读取，其他分享可以继续接收。"
                    } else if consumedPayload != nil {
                        statusMessage = nil
                    } else if candidates.isEmpty, remaining.unavailableCount == 0, next || retry {
                        statusMessage = "没有待接收的分享。"
                    }
                    return ShareReceiveOutcome(
                        readyCount: remaining.ready.count,
                        retryableCount: remaining.retryable.count,
                        quarantinedCount: remaining.quarantinedCount,
                        unavailableCount: remaining.unavailableCount,
                        consumedPayload: consumedPayload,
                        copiedFileURL: copiedFileURL,
                        sourceName: sourceName,
                        statusMessage: statusMessage
                    )
                } else {
                    if consumedPayload != nil {
                        statusMessage = "已接收当前分享，其余分享列表稍后刷新。"
                    }
                    return ShareReceiveOutcome(
                        readyCount: snapshot.ready.count,
                        retryableCount: snapshot.retryable.count,
                        quarantinedCount: snapshot.quarantinedCount,
                        unavailableCount: snapshot.unavailableCount,
                        consumedPayload: consumedPayload,
                        copiedFileURL: copiedFileURL,
                        sourceName: sourceName,
                        statusMessage: statusMessage
                    )
                }
            }.value
        } catch {
            shareStatus = "暂时无法接收分享，原内容已保留，可稍后重试。"
            return
        }

        pendingShares = outcome.readyCount
        retryableShares = outcome.retryableCount
        quarantinedShares = outcome.quarantinedCount
        if let payload = outcome.consumedPayload {
            let uiSafeForSwitch = !isBackupOpen && activeTool == nil && !model.isBusy && !importingPhoto && !toolBusy && !showBYOKSettings && !copywritingBYOKOpen && !showTeleprompterRunner
            receivedInSession = true
            clearFailureState()
            if uiSafeForSwitch {
                tab = 0
                showReview = false
            }
            shareStatus = outcome.statusMessage
            switch payload {
            case .text(let text):
                if let url = briefURL(text) {
                    if uiSafeForSwitch { sharedBrief = BriefEntry(url: url) }
                    else { model.shareText = text }
                } else if !model.isBusy {
                    model.shareText = text
                }
            case .file:
                if let copied = outcome.copiedFileURL {
                    let isImage = UTType(filenameExtension: copied.pathExtension)?.conforms(to: .image) == true
                    if isImage {
                        if let oldImg = sharedImagePending?.url, oldImg != copied {
                            try? FileManager.default.removeItem(at: oldImg)
                        }
                        sharedImagePending = (copied, outcome.sourceName ?? copied.lastPathComponent)
                        shareStatus = "已接收共享图片，点击下方按钮即可“图片擦除”或“一键抠图”。"
                    } else if model.isBusy || importingPhoto {
                        if let oldPending = deferredImportedFile?.url, oldPending != copied {
                            try? FileManager.default.removeItem(at: oldPending)
                        }
                        deferredImportedFile = (copied, outcome.sourceName ?? "")
                        shareStatus = "已接收视频，将在当前操作完成后自动载入。"
                    } else {
                        model.selectVideo(copied, sourceName: outcome.sourceName ?? "")
                    }
                }
            }
        } else if let statusMessage = outcome.statusMessage {
            shareStatus = statusMessage
        }
    }

    private func clearFailureState() {
        lastFailure = nil
        retryAction = nil
        archiveFailure = nil
        photoPermissionDeniedFailure = false
        shareStatus = nil
    }

    private func resetShareSessionIfCleared() {
        if model.shareText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && model.videoURL == nil
            && model.result == nil
            && sharedImagePending == nil {
            receivedInSession = false
        }
    }

    private func protectedTemporaryURLs(excludingCurrentVideo: Bool = false) -> Set<URL> {
        var urls: Set<URL> = []
        if !excludingCurrentVideo, let videoURL = model.videoURL { urls.insert(videoURL) }
        if let pending = deferredImportedFile?.url { urls.insert(pending) }
        if let sharedImg = sharedImagePending?.url { urls.insert(sharedImg) }
        if let toolSource = activeTool?.source { urls.insert(toolSource) }
        if let shareURL = shareSheetItem?.url { urls.insert(shareURL) }
        return urls
    }

    private func protectedMediaURLs(excludingCurrentTranscript: Bool = false) -> Set<URL> {
        var urls = protectedTemporaryURLs(excludingCurrentVideo: excludingCurrentTranscript)
        for item in archive.items {
            urls.insert(archive.file(item))
        }
        return urls
    }

    private func cleanupStartupStorage() {
        guard !model.isBusy, !importingPhoto, !receivingShare else { return }
        VideoToolModel.cleanupTemporaryFiles(keeping: protectedTemporaryURLs(), includeAllTemp: true)
        if archive.loadError == nil && archive.deletionError == nil && historyDeletionError == nil {
            library.pruneOrphanMedia(keeping: protectedMediaURLs())
        }
    }

    private func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    private func archiveCurrent(_ result: TranscriptResult, includeMedia: Bool = true) {
        guard model.result == result else { return }
        if let error = model.archiveTranscript(in: library, includeMedia: includeMedia) {
            let message = model.draftError == nil ? "归档未完成，改动已保存到本机草稿。\n\(error)" : error
            retryAction = .archive
            archiveFailure = message
            photoPermissionDeniedFailure = false
            lastFailure = message
            model.errorMessage = message
        } else {
            retryAction = nil
            if model.errorMessage == archiveFailure { model.errorMessage = nil }
            archiveFailure = nil
            lastFailure = nil
            photoPermissionDeniedFailure = false
        }
    }

    private func startDownloadToPhotos() {
        guard !pendingAction, !model.isBusy, !importingPhoto, !receivingShare else { return }
        clearFailureState()
        retryAction = .download
        pendingAction = true
        activeActionGeneration &+= 1
        let generation = activeActionGeneration
        let task = Task {
            defer {
                if activeActionGeneration == generation {
                    pendingAction = false
                    model.setActiveJobTask(nil)
                }
            }
            await model.downloadVideoToPhotos()
            if activeActionGeneration == generation {
                updatePhotoSaveFailureState()
            }
        }
        model.setActiveJobTask(task)
    }

    private func startSaveCurrentVideoToPhotos() {
        guard !pendingAction, !model.isBusy, !importingPhoto, !receivingShare else { return }
        clearFailureState()
        retryAction = .saveCurrent
        pendingAction = true
        activeActionGeneration &+= 1
        let generation = activeActionGeneration
        let task = Task {
            defer {
                if activeActionGeneration == generation {
                    pendingAction = false
                    model.setActiveJobTask(nil)
                }
            }
            await model.saveCurrentVideoToPhotos()
            if activeActionGeneration == generation {
                updatePhotoSaveFailureState()
            }
        }
        model.setActiveJobTask(task)
    }

    private func updatePhotoSaveFailureState() {
        if let message = model.errorMessage ?? lastFailure,
           message.contains(PhotoLibraryVideoSaver.permissionDeniedHint) {
            photoPermissionDeniedFailure = true
        }
    }

    private func retryFailure(_ action: RetryAction) {
        switch action {
        case .download: startDownloadToPhotos()
        case .saveCurrent: startSaveCurrentVideoToPhotos()
        case .transcribe: recognize()
        case .archive: if let result = model.result { archiveCurrent(result) }
        }
    }

    private func recognize() {
        guard !pendingAction, !model.isBusy, !importingPhoto, !receivingShare else { return }
        clearFailureState()
        retryAction = .transcribe
        pendingAction = true
        activeActionGeneration &+= 1
        let generation = activeActionGeneration
        let task = Task {
            defer {
                if activeActionGeneration == generation {
                    pendingAction = false
                    model.setActiveJobTask(nil)
                }
            }
            await model.transcribeVideo()
            guard activeActionGeneration == generation else { return }
            if let result = model.result {
                retryAction = nil
                archiveCurrent(result)
                if tab == 0 { showReview = true }
            }
        }
        model.setActiveJobTask(task)
    }
    private func export(_ text: String, ext: String) {
        do {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("视频文案-\(UUID().uuidString)." + ext)
            try text.write(to: url, atomically: true, encoding: .utf8)
            if let previous = lastExportedURL, previous != url {
                try? FileManager.default.removeItem(at: previous)
            }
            lastExportedURL = url
            shareSheetItem = ShareSheetItem(url: url)
        } catch {
            clearFailureState()
            model.errorMessage = error.localizedDescription
        }
    }
    private func refreshReminderState() async {
        guard automaticRenewal.expiration == nil, reminderTask == nil, !isBackupOpen else { return }
        let timestamp = reminderTimestamp
        let id = reminderRequestID
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        let requests = timestamp > 0 ? await center.pendingNotificationRequests() : []
        let didDeliver = timestamp > 0 && !requests.contains(where: { $0.identifier == id })
            ? await center.deliveredNotifications().contains { $0.request.identifier == id }
            : false
        guard automaticRenewal.expiration == nil, reminderTask == nil, !isBackupOpen,
              reminderTimestamp == timestamp, reminderRequestID == id else { return }
        let wasBlocked = reminderPermissionBlocked
        reminderPermissionBlocked = settings.authorizationStatus == .denied
        if reminderPermissionBlocked {
            reminderIsScheduled = false
            reminderStatus = "系统通知权限已关闭。"
        } else if timestamp > 0 {
            if requests.contains(where: { $0.identifier == id }), timestamp > Date().timeIntervalSince1970 {
                reminderIsScheduled = true
                reminderStatus = notificationStatus(for: settings)
            } else {
                finishReminder(delivered: didDeliver)
            }
        } else if wasBlocked {
            reminderStatus = ""
        }
    }

    private func finishReminder(delivered: Bool) {
        let wasDue = reminderTimestamp <= Date().timeIntervalSince1970
        reminderTimestamp = 0
        reminderIsScheduled = false
        if wasDue || delivered { reminderDate = Date().addingTimeInterval(4 * 86400) }
        if delivered {
            reminderStatus = "本次提醒已送达，可以设置下一次。"
        } else if wasDue {
            reminderStatus = "上次提醒时间已过，可以设置下一次。"
        } else {
            reminderStatus = "系统没有待送达的提醒，请重新开启。"
        }
    }

    private func notificationStatus(for settings: UNNotificationSettings) -> String {
        settings.alertSetting == .disabled
            ? "提醒已设置。系统横幅已关闭，请在通知中心查看。"
            : "提醒已设置，系统通知不保证准时送达。"
    }

    private func scheduleReminder(revertToOnFailure previousDate: Date? = nil) {
        guard automaticRenewal.expiration == nil else { return }
        reminderTask?.cancel()
        reminderTask = nil
        reminderGeneration += 1
        let generation = reminderGeneration
        let date = reminderDate
        let fallbackDate: Date? = previousDate ?? (reminderIsScheduled && reminderTimestamp > Date().timeIntervalSince1970
            ? Date(timeIntervalSince1970: reminderTimestamp)
            : nil)
        guard date > Date().addingTimeInterval(60) else {
            if let fallbackDate { reminderDate = fallbackDate }
            reminderStatus = fallbackDate == nil ? "请选择至少一分钟后的提醒时间。" : "请选择至少一分钟后的提醒时间，已保留原预约。"
            return
        }
        let requestID = "videoscribe.renewal." + UUID().uuidString
        let previousID = reminderRequestID
        reminderTask = Task {
            defer { if reminderGeneration == generation { reminderTask = nil } }
            let center = UNUserNotificationCenter.current()
            do {
                guard try await center.requestAuthorization(options: [.alert, .sound]) else {
                    center.removePendingNotificationRequests(withIdentifiers: [previousID, "videoscribe.renewal"])
                    if !Task.isCancelled && reminderGeneration == generation {
                        reminderPermissionBlocked = true
                        reminderIsScheduled = false
                        reminderTimestamp = 0
                        reminderStatus = "系统通知权限已关闭。"
                    }
                    return
                }
                guard !Task.isCancelled, reminderGeneration == generation, automaticRenewal.expiration == nil else { return }
                reminderPermissionBlocked = false
                let content = UNMutableNotificationContent()
                content.title = "自媒体助手续签提醒"
                content.body = "打开签名工具，查看剩余天数并刷新自媒体助手。"
                content.sound = .default
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = .autoupdatingCurrent
                var components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
                components.calendar = calendar
                components.timeZone = calendar.timeZone
                try await center.add(UNNotificationRequest(identifier: requestID, content: content, trigger: UNCalendarNotificationTrigger(dateMatching: components, repeats: false)))
                let requests = await center.pendingNotificationRequests()
                let settings = await center.notificationSettings()
                guard !Task.isCancelled, reminderGeneration == generation, automaticRenewal.expiration == nil else {
                    center.removePendingNotificationRequests(withIdentifiers: [requestID]); return
                }
                guard requests.contains(where: { $0.identifier == requestID }) else {
                    if let fallbackDate, reminderIsScheduled { reminderDate = fallbackDate }
                    reminderStatus = "系统未登记提醒，请检查通知设置后重试。"
                    return
                }
                center.removePendingNotificationRequests(withIdentifiers: [previousID, "videoscribe.renewal"])
                reminderRequestID = requestID
                reminderTimestamp = date.timeIntervalSince1970
                reminderIsScheduled = true
                reminderStatus = notificationStatus(for: settings)
            } catch {
                if !Task.isCancelled && reminderGeneration == generation {
                    if let fallbackDate, reminderIsScheduled { reminderDate = fallbackDate }
                    reminderStatus = "提醒未保存：\(error.localizedDescription)"
                }
            }
        }
    }

}

struct MovieSourceButtons: View {
    @Binding var albumSelection: PhotosPickerItem?
    let openFiles: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 8))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 8))
        layout {
            PhotosPicker(selection: $albumSelection, matching: .videos, preferredItemEncoding: .current) {
                Label("从相册选择", systemImage: "photo").frame(minHeight: 24)
            }.accessibilityIdentifier("toolAlbumPicker")
            Button(action: openFiles) {
                Label("从文件选择", systemImage: "folder").frame(minHeight: 24)
            }.accessibilityIdentifier("toolFilesPicker")
        }.buttonStyle(UpgradeActionStyle())
    }
}

/// Photos provides a transient URL. Copy it while the transfer is valid.
struct ImportedMovie: Transferable {
    let url: URL
    let originalName: String

    static func loadFromAlbum(_ item: PhotosPickerItem) async throws -> Self {
        guard let movie = try await item.loadTransferable(type: Self.self) else {
            throw UnavailableMovie()
        }
        if Task.isCancelled {
            try? FileManager.default.removeItem(at: movie.url)
            throw CancellationError()
        }
        return movie
    }

    private struct UnavailableMovie: LocalizedError {
        var errorDescription: String? { "无法读取所选相册视频，请重新选择。" }
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { incoming in
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("video-scribe-imports", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let ext = incoming.file.pathExtension.isEmpty ? "mov" : incoming.file.pathExtension
            let target = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
            try FileManager.default.copyItem(at: incoming.file, to: target)
            return ImportedMovie(url: target, originalName: incoming.file.lastPathComponent)
        }
    }
}

private struct VideoShareSheet: UIViewControllerRepresentable {
    let fileURL: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct UpgradeCardStyle: GroupBoxStyle {
    var inset: CGFloat = 18
    var spacing: CGFloat = 16

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: spacing) {
            configuration.label.font(.headline)
            configuration.content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(inset)
        .background(.white, in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.black.opacity(0.06), lineWidth: 1))
    }
}

private struct RenewalStepsView: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                Section("手动刷新") {
                    Label("连接 Wi-Fi", systemImage: "wifi")
                    Label("打开 LocalDevVPN 并连接", systemImage: "network")
                    Label("打开 SideStore → My Apps", systemImage: "square.grid.2x2")
                    Label("点击 Refresh All，检查两个应用的剩余天数", systemImage: "arrow.clockwise")
                }
                Section("iPhone 快捷指令自动刷新") {
                    Text("适用于 LocalDevVPN 1.3.0 和 SideStore 0.7.0。新建快捷指令，依次添加「LocalDevVPN」并选 Enable、「等待」5～10 秒、SideStore 的「Refresh All Apps」、「等待」1 秒，再添加「LocalDevVPN」并选 Disable。")
                    Text("在「快捷指令 → 自动化」选择「特定时间」，设为每周两次或每天在家连 Wi-Fi 的时段，选择「立即运行」并指定刚建好的快捷指令。")
                    Text("保持 SideStore 的「后台 App 刷新」开启，退出时留在后台，避免从 App 切换器划掉。")
                    Text("先手动运行一次，在 SideStore 核对剩余天数。遇到报错时，连上 Wi-Fi 和 LocalDevVPN，再到 SideStore 手动刷新。")
                }
                Section("刷新完成后") {
                    Text("打开自媒体助手，应用会识别新到期时间并自动安排提醒。使用手动日期提醒时，请重新选择下一次提醒日期。")
                    Text("如果暂时不打开应用，可以长按到期通知，点「已完成续签」停止本轮提醒。")
                }
            }.navigationTitle("续签步骤").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}

struct UpgradeActionStyle: ButtonStyle {
    var primary = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let tintBlue = Color(red: 0.0, green: 0.478, blue: 1.0)
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 24)
            .padding(.horizontal, 10).padding(.vertical, 10)
            .foregroundStyle(primary ? Color.white : tintBlue)
            .background(primary ? tintBlue : tintBlue.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(primary ? Color.clear : tintBlue.opacity(0.24), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 12))
            .opacity(enabled ? (configuration.isPressed ? 0.85 : 1) : 0.35)
            .scaleEffect(enabled && configuration.isPressed && !reduceMotion ? 0.96 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}


enum BackgroundPreset: String, Identifiable {
    case coast, portrait, desk, paper, silk, linen
    var id: String { rawValue }
    var asset: String { "background-" + rawValue }
    var title: String {
        switch self {
        case .coast: "海岸公路"
        case .portrait: "街头拍摄"
        case .desk: "创作桌面"
        case .paper: "纸纹"
        case .silk: "丝绸"
        case .linen: "亚麻"
        }
    }

    init(legacyPalette: String?) {
        switch legacyPalette {
        case "lavender", "pink": self = .silk
        case "blue", "mint", "gray": self = .linen
        default: self = .coast
        }
    }
}

private enum BackgroundFailure: LocalizedError {
    case unreadable, tooLarge

    var errorDescription: String? {
        self == .tooLarge ? "请选择小于25兆的图片。" : "无法读取这张图片，请换一张重试。"
    }
}

@MainActor final class BackgroundPreferences: ObservableObject {
    static let fadeRange = 0.15...0.9
    private static let defaultPresetFade = 0.4
    private static let defaultCustomFade = 0.7

    @Published private(set) var preset: BackgroundPreset?
    @Published private(set) var image: UIImage?
    @Published private var presetFade: Double
    @Published private var customFade: Double
    private let defaults: UserDefaults
    private let file: URL

    var usesCustomPhoto: Bool { preset == nil && image != nil }
    var currentTitle: String { usesCustomPhoto ? "自选照片" : (preset ?? .coast).title }
    var fade: Double { usesCustomPhoto ? customFade : presetFade }

    private static func loadDownsampledImage(from file: URL) -> UIImage? {
        guard FileManager.default.isReadableFile(atPath: file.path),
              let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let cg = CGImageSourceCreateThumbnailAtIndex(
                source,
                0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 1600,
                    kCGImageSourceShouldCacheImmediately: true
                ] as CFDictionary
              ) else {
            return nil
        }
        return UIImage(cgImage: cg)
    }

    init(defaults: UserDefaults = .standard, directory: URL? = nil) {
        self.defaults = defaults
        let root = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        file = root.appendingPathComponent("appearance-background.jpg")
        let savedImage = Self.loadDownsampledImage(from: file)
        let selection = defaults.string(forKey: "appearance.background")
        let previouslyCustom = selection == "custom" || (selection == nil && defaults.bool(forKey: "appearance.usesImage"))
        image = savedImage
        if previouslyCustom {
            preset = savedImage == nil ? .coast : nil
        } else {
            preset = selection.flatMap(BackgroundPreset.init(rawValue:))
                ?? BackgroundPreset(legacyPalette: defaults.string(forKey: "appearance.palette"))
        }
        presetFade = Self.clamp(defaults.object(forKey: "appearance.presetFade") as? Double ?? Self.defaultPresetFade)
        customFade = Self.clamp(defaults.object(forKey: "appearance.fade") as? Double ?? Self.defaultCustomFade)
    }

    func reloadAfterRestore() {
        let restored = BackgroundPreferences(defaults: defaults, directory: file.deletingLastPathComponent())
        preset = restored.preset
        image = restored.image
        presetFade = restored.presetFade
        customFade = restored.customFade
    }

    func choose(_ value: BackgroundPreset) {
        preset = value
        defaults.set(value.rawValue, forKey: "appearance.background")
    }

    func useCustomPhoto() {
        guard image != nil else { return }
        preset = nil
        defaults.set("custom", forKey: "appearance.background")
    }

    func setFade(_ value: Double) {
        if usesCustomPhoto {
            customFade = Self.clamp(value)
            defaults.set(customFade, forKey: "appearance.fade")
        } else {
            presetFade = Self.clamp(value)
            defaults.set(presetFade, forKey: "appearance.presetFade")
        }
    }

    func reset() {
        try? FileManager.default.removeItem(at: file)
        image = nil
        customFade = Self.defaultCustomFade
        defaults.removeObject(forKey: "appearance.fade")
        choose(.coast)
        setFade(Self.defaultPresetFade)
    }

    func importImage(_ data: Data, shouldApply: @MainActor () -> Bool = { true }) async throws {
        guard data.count <= 25 * 1024 * 1024 else { throw BackgroundFailure.tooLarge }
        let targetFile = file
        let prepared: (image: UIImage, jpeg: Data) = try await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let cg = CGImageSourceCreateThumbnailAtIndex(
                    source,
                    0,
                    [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 1600,
                        kCGImageSourceShouldCacheImmediately: true
                    ] as CFDictionary
                  ),
                  let jpeg = UIImage(cgImage: cg).jpegData(compressionQuality: 0.85) else {
                throw BackgroundFailure.unreadable
            }
            try Task.checkCancellation()
            return (UIImage(cgImage: cg), jpeg)
        }.value
        guard shouldApply() else { return }
        let tempFile = targetFile.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString + ".jpg")
        try await Task.detached(priority: .userInitiated) {
            try FileManager.default.createDirectory(at: targetFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try prepared.jpeg.write(to: tempFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }.value
        guard shouldApply() else {
            try? FileManager.default.removeItem(at: tempFile)
            return
        }
        try FileManager.default.createDirectory(at: targetFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: targetFile.path) {
            try? FileManager.default.removeItem(at: targetFile)
        }
        try FileManager.default.moveItem(at: tempFile, to: targetFile)
        image = prepared.image
        useCustomPhoto()
    }

    private static func clamp(_ value: Double) -> Double {
        min(fadeRange.upperBound, max(fadeRange.lowerBound, value))
    }
}

private struct BackgroundArtwork: View {
    let image: Image
    var alignment: Alignment = .center

    var body: some View {
        GeometryReader { proxy in
            image.resizable().scaledToFill()
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: alignment)
                .clipped()
        }.accessibilityHidden(true)
    }
}

private struct AppAmbientLightLayer: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drifting = false

    var body: some View {
        GeometryReader { proxy in
            let w = max(proxy.size.width, 320)
            let h = max(proxy.size.height, 480)
            ZStack {
                Color.clear
                Circle()
                    .fill(RadialGradient(
                        colors: [Color(red: 0.16, green: 0.62, blue: 1.0).opacity(0.15), .clear],
                        center: .center,
                        startRadius: 8,
                        endRadius: w * 0.48
                    ))
                    .frame(width: w * 0.96, height: w * 0.96)
                    .position(x: w * 0.84 + (drifting ? -16 : 12), y: h * 0.12 + (drifting ? 14 : -10))

                Circle()
                    .fill(RadialGradient(
                        colors: [Color(red: 0.35, green: 0.34, blue: 0.84).opacity(0.11), .clear],
                        center: .center,
                        startRadius: 8,
                        endRadius: w * 0.44
                    ))
                    .frame(width: w * 0.88, height: w * 0.88)
                    .position(x: w * 0.16 + (drifting ? 14 : -12), y: h * 0.24 + (drifting ? -12 : 10))

                Circle()
                    .fill(RadialGradient(
                        colors: [Color(red: 0.06, green: 0.72, blue: 0.84).opacity(0.10), .clear],
                        center: .center,
                        startRadius: 8,
                        endRadius: w * 0.46
                    ))
                    .frame(width: w * 0.92, height: w * 0.92)
                    .position(x: w * 0.76 + (drifting ? -10 : 12), y: h * 0.70 + (drifting ? -14 : 12))
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            guard !reduceMotion else { return }
            drifting = false
            withAnimation(.easeInOut(duration: 5.8).repeatForever(autoreverses: true)) {
                drifting = true
            }
        }
    }
}

private struct PrimaryButtonSheenBackground: View {
    var cornerRadius: CGFloat = 13
    var tint: Color = Color(red: 0.0, green: 0.478, blue: 1.0)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sweepProgress: CGFloat = -1.15

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius)
            .fill(
                LinearGradient(
                    colors: [
                        Color(red: 0.05, green: 0.51, blue: 0.99),
                        tint,
                        Color(red: 0.0, green: 0.37, blue: 0.88)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay {
                if !reduceMotion {
                    GeometryReader { proxy in
                        let w = max(proxy.size.width, 120)
                        let h = max(proxy.size.height, 44)
                        LinearGradient(
                            colors: [.clear, .white.opacity(0.20), .white.opacity(0.08), .clear],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: max(46, w * 0.32), height: h * 2.4)
                        .rotationEffect(.degrees(22))
                        .position(x: w * 0.5 + sweepProgress * w * 0.85, y: h * 0.5)
                    }
                    .clipped()
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius)
                    .stroke(
                        LinearGradient(
                            colors: [.white.opacity(0.42), .white.opacity(0.06)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.8
                    )
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear {
                guard !reduceMotion else { return }
                sweepProgress = -1.15
                withAnimation(.easeInOut(duration: 3.8).repeatForever(autoreverses: false)) {
                    sweepProgress = 1.15
                }
            }
    }
}

struct AppBackground: View {
    @EnvironmentObject private var appearance: BackgroundPreferences
    var preview = false

    var body: some View {
        Group {
            if appearance.usesCustomPhoto, let image = appearance.image {
                BackgroundArtwork(image: Image(uiImage: image))
                    .overlay(Color.white.opacity(appearance.fade))
                    .overlay {
                        if !preview {
                            AppAmbientLightLayer()
                        }
                    }
            } else {
                let preset = appearance.preset ?? .coast
                let image = Image(preset.asset)
                if preview {
                    BackgroundArtwork(image: image, alignment: .bottom)
                        .overlay(Color.white.opacity(appearance.fade * 0.4))
                } else {
                    GeometryReader { proxy in
                        ZStack {
                            if preset == .portrait {
                                Color(red: 0.94, green: 0.88, blue: 0.82)
                                BackgroundArtwork(image: image)
                                    .offset(y: proxy.size.height * 0.09)
                                    .mask(LinearGradient(stops: [.init(color: .clear, location: 0.09),
                                                                 .init(color: .black, location: 0.16)],
                                                         startPoint: .top, endPoint: .bottom))
                            } else {
                                BackgroundArtwork(image: image)
                            }
                        }
                        .overlay(LinearGradient(stops: [
                            .init(color: .white.opacity(appearance.fade), location: 0),
                            .init(color: .white.opacity(appearance.fade * 0.48), location: 0.62),
                            .init(color: .white.opacity(max(0, appearance.fade - 0.35)), location: 1)
                        ], startPoint: .top, endPoint: .bottom))
                        .overlay {
                            AppAmbientLightLayer()
                        }
                        .clipped()
                    }
                }
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

private struct B1HeroActionStyle: ButtonStyle {
    var primary = true
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let brandBlue = Color(red: 0.0, green: 0.478, blue: 1.0)
    func makeBody(configuration: Configuration) -> some View {
        let fg: Color = {
            if primary { return .white }
            return enabled ? brandBlue : Color(red: 0.34, green: 0.43, blue: 0.56)
        }()
        let bg: Color = {
            if primary {
                return enabled ? brandBlue : Color(red: 0.44, green: 0.63, blue: 0.88)
            }
            return enabled ? Color(red: 0.945, green: 0.968, blue: 1.0) : Color(red: 0.94, green: 0.96, blue: 0.99)
        }()
        let strokeColor: Color = {
            if primary { return .clear }
            return enabled ? brandBlue.opacity(0.28) : Color(red: 0.72, green: 0.80, blue: 0.90)
        }()
        configuration.label
            .padding(.vertical, 11)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .foregroundStyle(fg)
            .background {
                if primary && enabled {
                    PrimaryButtonSheenBackground(cornerRadius: 13, tint: brandBlue)
                } else {
                    RoundedRectangle(cornerRadius: 13).fill(bg)
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 13).stroke(strokeColor, lineWidth: 1))
            .shadow(color: primary && enabled ? brandBlue.opacity(0.22) : Color.clear, radius: 8, y: 3)
            .contentShape(RoundedRectangle(cornerRadius: 13))
            .opacity(enabled && configuration.isPressed ? 0.85 : 1.0)
            .scaleEffect(enabled && configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

private struct LinkSecondaryActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Color(red: 0.28, green: 0.34, blue: 0.43))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(minHeight: 36)
            .background(Color(red: 0.94, green: 0.96, blue: 0.98), in: Capsule())
            .overlay(Capsule().stroke(Color.black.opacity(0.08), lineWidth: 1))
            .contentShape(Capsule())
            .opacity(enabled ? 1 : 0.45)
    }
}

private struct AIEngineStatusPill: View {
    let isOnline: Bool
    let engineSummary: String
    let onTap: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false
    var body: some View {
        let dotColor = isOnline
            ? Color(red: 0.06, green: 0.72, blue: 0.50)
            : Color(red: 0.92, green: 0.55, blue: 0.12)
        let textColor = isOnline
            ? Color(red: 0.02, green: 0.47, blue: 0.34)
            : Color(red: 0.65, green: 0.36, blue: 0.04)
        let label = isOnline ? "AI 引擎在线" : "离线 · 本机引擎"
        Button(action: onTap) {
            HStack(spacing: 5) {
                ZStack {
                    if !reduceMotion && isOnline {
                        Circle()
                            .fill(Color.green.opacity(0.32))
                            .frame(width: 12, height: 12)
                            .scaleEffect(pulsing ? 1.45 : 0.8)
                            .opacity(pulsing ? 0 : 0.8)
                    }
                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                }
                Text(label)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(textColor)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Color.white.opacity(0.92), in: Capsule())
            .overlay(Capsule().stroke(dotColor.opacity(0.28), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(label)，\(engineSummary)")
        .accessibilityIdentifier("aiEngineStatusPill")
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: false)) {
                pulsing = true
            }
        }
    }
}

private struct SubtitleHeroScanBadge: View {
    let symbol: String
    let tint: Color
    var boxSize: CGFloat = 36
    var cornerRadius: CGFloat = 11
    var symbolSize: CGFloat = 18
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scanning = false
    var body: some View {
        let travel = boxSize * 0.60
        ZStack {
            if !reduceMotion {
                Rectangle()
                    .fill(LinearGradient(
                        colors: [.clear, .white.opacity(0.76), tint.opacity(0.26), .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    ))
                    .frame(width: max(10, boxSize * 0.34), height: boxSize * 1.45)
                    .rotationEffect(.degrees(18))
                    .offset(x: scanning ? travel : -travel)
            }
            Image(systemName: symbol)
                .font(.system(size: symbolSize, weight: .semibold))
                .foregroundStyle(tint)
        }
        .frame(width: boxSize, height: boxSize)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            guard !reduceMotion else { return }
            scanning = false
            withAnimation(.easeInOut(duration: 2.6).repeatForever(autoreverses: true)) {
                scanning = true
            }
        }
    }
}

private struct AIGlowBadge: View {
    let text: String
    let tint: Color
    var secondaryTint: Color = Color(red: 0.22, green: 0.36, blue: 0.92)
    var horizontalPadding: CGFloat = 4.5
    var verticalPadding: CGFloat = 1.5
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var flowing = false

    var body: some View {
        Text(text)
            .font(.system(size: 8.5, weight: .bold))
            .foregroundStyle(.white)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .background {
                Capsule()
                    .fill(tint)
                    .overlay {
                        GeometryReader { proxy in
                            let w = max(proxy.size.width, 20)
                            LinearGradient(
                                colors: [tint, secondaryTint, tint, secondaryTint, tint],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .frame(width: w * 2.4, height: proxy.size.height)
                            .offset(x: reduceMotion ? 0 : (flowing ? -w * 1.2 : 0))
                        }
                        .clipped()
                    }
            }
            .clipShape(Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.32), lineWidth: 0.6))
            .fixedSize()
            .onAppear {
                guard !reduceMotion else { return }
                flowing = false
                withAnimation(.linear(duration: 3.0).repeatForever(autoreverses: false)) {
                    flowing = true
                }
            }
    }
}

private struct B1CardAmbientGlow: View {
    let cornerRadius: CGFloat
    let primaryTint: Color
    let secondaryTint: Color
    var baseOpacity: Double = 0.92
    var borderColor: Color? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var glowing = false

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius)
            .fill(.ultraThinMaterial)
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius)
                    .fill(Color.white.opacity(baseOpacity))
            }
            .overlay {
                GeometryReader { proxy in
                    let w = max(proxy.size.width, 120)
                    let h = max(proxy.size.height, 64)
                    ZStack {
                        Color.clear
                        RadialGradient(
                            colors: [primaryTint.opacity(glowing ? 0.13 : 0.06), .clear],
                            center: .center,
                            startRadius: 4,
                            endRadius: w * 0.55
                        )
                        .frame(width: w * 1.1, height: h * 1.2)
                        .position(x: w * 0.14, y: h * 0.12)

                        RadialGradient(
                            colors: [secondaryTint.opacity(glowing ? 0.11 : 0.05), .clear],
                            center: .center,
                            startRadius: 4,
                            endRadius: w * 0.55
                        )
                        .frame(width: w * 1.1, height: h * 1.2)
                        .position(x: w * 0.88, y: h * 0.88)
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .clipped()
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .overlay {
            RoundedRectangle(cornerRadius: cornerRadius)
                .stroke(
                    LinearGradient(
                        colors: [.white.opacity(glowing ? 0.95 : 0.72), borderColor ?? primaryTint.opacity(0.18)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 1
                )
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            guard !reduceMotion else { return }
            glowing = false
            withAnimation(.easeInOut(duration: 3.4).repeatForever(autoreverses: true)) {
                glowing = true
            }
        }
    }
}

private struct B1IconPulseBackdrop: View {
    let primaryTint: Color
    let secondaryTint: Color
    var size: CGFloat = 36
    var cornerRadius: CGFloat = 11
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius)
                .fill(LinearGradient(
                    colors: [primaryTint.opacity(pulsing ? 0.25 : 0.17), secondaryTint.opacity(pulsing ? 0.20 : 0.12)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ))
            RadialGradient(
                colors: [.white.opacity(pulsing ? 0.55 : 0.28), .clear],
                center: .topLeading,
                startRadius: 2,
                endRadius: size * 0.9
            )
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            guard !reduceMotion else { return }
            pulsing = false
            withAnimation(.easeInOut(duration: 2.8).repeatForever(autoreverses: true)) {
                pulsing = true
            }
        }
    }
}

private struct BackupDestinationModifier<Destination: View>: ViewModifier {
    let enabled: Bool
    @Binding var isPresented: Bool
    let destination: () -> Destination

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.navigationDestination(isPresented: $isPresented, destination: destination)
        } else {
            content
        }
    }
}

private struct SavedMediaView: View {
    let url: URL
    let title: String
    let isBusy: Bool
    let transcribe: (() -> Bool)?
    @State private var player: AVPlayer?
    @State private var startingTranscribe = false
    @State private var notice = ""
    var body: some View {
        VStack(spacing: 18) {
            if UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) == true {
                AudioPreviewControls(url: url, title: "回听")
            } else if let player {
                VideoPlayer(player: player).frame(minHeight: 170, maxHeight: 310)
            }
            ShareLink(item: url) { Label("导出文件", systemImage: "square.and.arrow.up") }
                .frame(minHeight: 44)
            if let transcribe {
                Button("用原录音重新转写") {
                    guard !startingTranscribe, !isBusy else { return }
                    startingTranscribe = true
                    notice = ""
                    if !transcribe() {
                        startingTranscribe = false
                        notice = "当前正在接收或处理其他内容，请稍候再试。"
                    }
                }
                .frame(minHeight: 44)
                .disabled(startingTranscribe || isBusy)
            }
            if !notice.isEmpty {
                Text(notice).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }.padding().navigationTitle(title)
            .onAppear {
                startingTranscribe = false
                notice = ""
                if UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) != true { player = AVPlayer(url: url) }
            }
            .onDisappear { player?.pause(); player = nil }
    }
}

private struct SavedImageView: View {
    let url: URL
    let title: String
    @Environment(\.openURL) private var openURL
    @State private var previewImage: UIImage?
    @State private var loadFailed = false
    @State private var saving = false
    @State private var saveNotice: String?
    @State private var permissionDenied = false

    var body: some View {
        VStack(spacing: 16) {
            if let image = previewImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 360)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.black.opacity(0.08), lineWidth: 1))
            } else if loadFailed {
                Text("图片文件无法预览。")
                    .foregroundStyle(.secondary)
            } else {
                ProgressView("正在加载图片…")
                    .frame(maxHeight: 200)
            }
            HStack(spacing: 12) {
                Button {
                    guard !saving else { return }
                    saving = true
                    saveNotice = nil
                    Task {
                        defer { saving = false }
                        do {
                            let data = try await Task.detached(priority: .userInitiated) {
                                try Data(contentsOf: url)
                            }.value
                            try await PhotoLibraryImageSaver.savePNG(data)
                            saveNotice = "已保存原图（支持透明 PNG）到手机相册。"
                            permissionDenied = false
                        } catch {
                            saveNotice = error.localizedDescription
                            permissionDenied = PhotoLibraryImageSaver.isPermissionDenied(error)
                        }
                    }
                } label: {
                    Label(saving ? "保存中…" : "存入相册", systemImage: "square.and.arrow.down")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(UpgradeActionStyle(primary: true))
                .disabled(saving || previewImage == nil)

                ShareLink(item: url) {
                    Label("导出文件", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(UpgradeActionStyle(primary: false))
                .disabled(previewImage == nil && loadFailed)
            }
            if let saveNotice {
                Text(saveNotice)
                    .font(.caption)
                    .foregroundStyle(permissionDenied ? .red : .secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if permissionDenied, let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                    Button("打开系统设置") { openURL(settingsURL) }
                        .font(.caption.weight(.semibold))
                }
            }
            Spacer()
        }
        .padding()
        .navigationTitle(title)
        .task(id: url) {
            previewImage = nil
            loadFailed = false
            let loaded = await Task.detached(priority: .userInitiated) {
                UIImage(contentsOfFile: url.path)
            }.value
            guard !Task.isCancelled else { return }
            previewImage = loaded
            loadFailed = loaded == nil
        }
    }
}

private struct VideoToolPageShell: View {
    let title: String
    let showsBackToTools: Bool
    let backupDestination: Bool
    @Binding var tab: Int
    @Binding var isBackupOpen: Bool
    let onBackupRestored: () -> Void
    let content: AnyView

    var body: some View {
        NavigationStack {
            ScrollView { content.padding().padding(.bottom, 12) }
                .scrollDismissesKeyboard(.interactively)
                .mask {
                    VStack(spacing: 0) {
                        Color.black
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: 18)
                    }
                }
                .background(AppBackground().ignoresSafeArea(edges: .top))
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar(title == "自媒体助手" ? .hidden : .visible, for: .navigationBar)
                .toolbar {
                    if showsBackToTools {
                        ToolbarItem(placement: .topBarLeading) {
                            Button { tab = 0 } label: {
                                Label("工具", systemImage: "chevron.backward")
                            }.accessibilityIdentifier("settingsBackToTools")
                        }
                    }
                    ToolbarItemGroup(placement: .keyboard) {
                        Spacer()
                        Button("完成") {
                            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                        }
                    }
                }
                .modifier(BackupDestinationModifier(enabled: backupDestination, isPresented: $isBackupOpen) {
                    BackupRecoveryView { onBackupRestored() }
                })
        }
    }
}

private struct B1HomeTopBar: View {
    let appVersionLabel: String
    let usesCustomPhoto: Bool
    let isOnline: Bool
    let engineSummary: String
    let onTapStatus: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("自媒体助手").font(.title2.bold()).foregroundStyle(Color(red: 0.06, green: 0.09, blue: 0.16))
                    Text(appVersionLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("appVersion")
                }
                Text("自媒体助手").font(.title2.bold()).foregroundStyle(Color(red: 0.06, green: 0.09, blue: 0.16))
            }
            Spacer(minLength: 4)
            HStack(spacing: 8) {
                AIEngineStatusPill(isOnline: isOnline, engineSummary: engineSummary, onTap: onTapStatus)
                Button(action: onOpenSettings) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color(red: 0.20, green: 0.25, blue: 0.33))
                        .frame(width: 40, height: 40)
                        .background(.white.opacity(0.92), in: Circle())
                        .overlay(Circle().stroke(Color.black.opacity(0.06), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityLabel("快捷设置")
                .accessibilityIdentifier("topSettings")
            }
        }
        .padding(.horizontal, usesCustomPhoto ? 12 : 4)
        .padding(.vertical, usesCustomPhoto ? 6 : 2)
        .background(usesCustomPhoto ? Color.white.opacity(0.90) : Color.clear, in: RoundedRectangle(cornerRadius: 16))
    }
}

private struct B1PasteControlView: View {
    let clipboardHasContent: Bool
    let isInteractionLocked: Bool
    let hasLink: Bool
    let accent: Color
    @FocusState.Binding var shareInputFocused: Bool
    @Binding var pasteEmptyHint: Bool
    let onPasteAccepted: (String) -> Void

    var body: some View {
        if !clipboardHasContent && !isInteractionLocked {
            Button {
                shareInputFocused = true
                pasteEmptyHint = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "clipboard")
                        .font(.caption.weight(.semibold))
                    Text("剪贴板为空")
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(Color(red: 0.28, green: 0.34, blue: 0.43))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(minHeight: 36)
                .background(Color(red: 0.945, green: 0.961, blue: 0.984), in: Capsule())
                .overlay(Capsule().stroke(Color(red: 0.79, green: 0.84, blue: 0.90), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .accessibilityLabel("粘贴")
            .accessibilityValue("剪贴板为空")
            .accessibilityIdentifier("pasteShare")
        } else {
            PasteButton(payloadType: String.self) { strings in
                if let first = strings.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                    onPasteAccepted(first)
                }
            }
            .buttonBorderShape(.capsule)
            .tint(isInteractionLocked
                  ? Color(red: 0.72, green: 0.76, blue: 0.82)
                  : (hasLink ? Color(red: 0.36, green: 0.50, blue: 0.72) : accent))
            .fixedSize()
            .frame(minHeight: 44)
            .disabled(isInteractionLocked)
            .accessibilityIdentifier("pasteShare")
        }
    }
}

private struct B1HomeHeroLinkCard: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @ObservedObject var model: VideoToolModel
    let clipboardHasContent: Bool
    let isInteractionLocked: Bool
    let pendingAction: Bool
    let importingPhoto: Bool
    let receivingShare: Bool
    @FocusState.Binding var shareInputFocused: Bool
    @Binding var pasteEmptyHint: Bool
    let accent: Color
    let glassBorder: Color
    let shareQueueView: AnyView
    let onPasteAccepted: (String) -> Void
    let onStartDownload: () -> Void
    let onStartTranscribe: () -> Void
    let onClearLink: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            let shareHeaderLayout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(alignment: .center, spacing: 8))
            shareHeaderLayout {
                HStack(spacing: 6) {
                    Image(systemName: "link")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(accent)
                    Text("粘贴视频链接")
                        .font(.headline)
                        .foregroundStyle(Color(red: 0.06, green: 0.09, blue: 0.16))
                }
                if !typeSize.isAccessibilitySize { Spacer() }
                B1PasteControlView(
                    clipboardHasContent: clipboardHasContent,
                    isInteractionLocked: isInteractionLocked,
                    hasLink: model.hasLink,
                    accent: accent,
                    shareInputFocused: $shareInputFocused,
                    pasteEmptyHint: $pasteEmptyHint,
                    onPasteAccepted: onPasteAccepted
                )
            }

            shareQueueView

            TextField("粘贴分享内容", text: $model.shareText,
                      prompt: Text("粘贴抖音、小红书或快手分享链接").foregroundColor(Color(red: 0.45, green: 0.50, blue: 0.58)),
                      axis: .vertical)
                .focused($shareInputFocused)
                .accessibilityIdentifier("shareInput")
                .lineLimit(2...5)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(12)
                .background(Color(red: 0.96, green: 0.97, blue: 0.99), in: RoundedRectangle(cornerRadius: 13))
                .overlay(RoundedRectangle(cornerRadius: 13).stroke(shareInputFocused ? accent.opacity(0.45) : Color.black.opacity(0.07), lineWidth: 1))
                .disabled(isInteractionLocked)

            if pasteEmptyHint {
                Text("剪贴板暂无内容，请先去抖音、小红书或快手复制链接，或直接在上方粘贴框输入。")
                    .font(.caption)
                    .foregroundStyle(Color(red: 0.35, green: 0.41, blue: 0.50))
            }

            let linkActionLayout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: 10))
                : AnyLayout(HStackLayout(spacing: 10))
            linkActionLayout {
                Button(action: onStartDownload) {
                    Label("下载视频", systemImage: "arrow.down.to.line")
                        .frame(maxWidth: .infinity)
                        .font(.subheadline.bold())
                }
                .buttonStyle(B1HeroActionStyle(primary: true))
                .disabled(!model.canDownload || pendingAction || importingPhoto || receivingShare)

                Button(action: onStartTranscribe) {
                    Label("提取文案", systemImage: "doc.text")
                        .frame(maxWidth: .infinity)
                        .font(.subheadline.bold())
                }
                .buttonStyle(B1HeroActionStyle(primary: false))
                .disabled(!model.canTranscribe || pendingAction || importingPhoto || receivingShare)
            }

            if model.hasLink {
                Button(action: onClearLink) {
                    Label("清除链接", systemImage: "xmark.circle")
                        .font(.footnote.weight(.semibold))
                }
                .buttonStyle(LinkSecondaryActionStyle())
                .disabled(isInteractionLocked)
                .accessibilityIdentifier("clearLinkButton")
                .padding(.top, 4)
            }
        }
        .padding(16)
        .background {
            B1CardAmbientGlow(
                cornerRadius: 22,
                primaryTint: accent,
                secondaryTint: Color(red: 0.22, green: 0.65, blue: 0.98),
                baseOpacity: 0.90,
                borderColor: glassBorder
            )
        }
        .shadow(color: accent.opacity(0.10), radius: 18, y: 6)
    }
}

private struct B1GridTileContent: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let symbol: String
    let title: String
    let tint: Color
    let badge: String?
    let isHero: Bool

    var body: some View {
        VStack(spacing: 6) {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 16)
                    .fill(isHero
                        ? LinearGradient(colors: [tint.opacity(0.18), Color(red: 0.22, green: 0.65, blue: 0.98).opacity(0.12)], startPoint: .topLeading, endPoint: .bottomTrailing)
                        : LinearGradient(colors: [tint.opacity(0.11), tint.opacity(0.06)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 50, height: 50)
                    .overlay {
                        RoundedRectangle(cornerRadius: 16).stroke(tint.opacity(isHero ? 0.30 : 0.14), lineWidth: 1)
                    }
                    .overlay {
                        if isHero {
                            SubtitleHeroScanBadge(symbol: symbol, tint: tint, boxSize: 50, cornerRadius: 16, symbolSize: 21)
                        } else {
                            Image(systemName: symbol)
                                .font(.system(size: 21, weight: .semibold))
                                .foregroundStyle(tint)
                        }
                    }
                if let badge {
                    if badge == "AI" || badge == "新" {
                        AIGlowBadge(
                            text: badge == "AI" ? "✦ AI" : badge,
                            tint: tint,
                            secondaryTint: Color(red: 0.22, green: 0.36, blue: 0.92),
                            horizontalPadding: 5,
                            verticalPadding: 2
                        )
                        .offset(x: 6, y: -5)
                    } else {
                        Text(badge)
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(tint, in: Capsule())
                            .offset(x: 6, y: -5)
                    }
                }
            }
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color(red: 0.12, green: 0.16, blue: 0.23))
                .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                .minimumScaleFactor(0.82)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
}

private struct B1HomeBentoRow: View {
    let isInteractionLocked: Bool
    let accent: Color
    let onOpenSubtitles: () -> Void
    let onOpenTeleprompter: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onOpenSubtitles) {
                HStack(spacing: 8) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 11)
                            .fill(LinearGradient(colors: [accent.opacity(0.22), Color(red: 0.22, green: 0.65, blue: 0.98).opacity(0.16)], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 36, height: 36)
                        SubtitleHeroScanBadge(symbol: "captions.bubble.fill", tint: accent, boxSize: 36, cornerRadius: 11, symbolSize: 18)
                    }
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 11))
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text("视频去字幕")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(Color(red: 0.06, green: 0.09, blue: 0.16))
                                .lineLimit(1)
                                .minimumScaleFactor(0.84)
                            AIGlowBadge(text: "AI", tint: accent)
                        }
                        Text("均衡 · 无痕双档")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 64)
                .background {
                    B1CardAmbientGlow(
                        cornerRadius: 16,
                        primaryTint: accent,
                        secondaryTint: Color(red: 0.22, green: 0.65, blue: 0.98),
                        baseOpacity: 0.92,
                        borderColor: accent.opacity(0.20)
                    )
                }
                .shadow(color: accent.opacity(0.06), radius: 10, y: 3)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("tool-subtitles")

            Button(action: onOpenTeleprompter) {
                HStack(spacing: 8) {
                    ZStack {
                        B1IconPulseBackdrop(
                            primaryTint: Color(red: 0.35, green: 0.34, blue: 0.84),
                            secondaryTint: Color(red: 0.08, green: 0.56, blue: 0.88),
                            size: 36,
                            cornerRadius: 11
                        )
                        Image(systemName: "play.rectangle.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(Color(red: 0.35, green: 0.34, blue: 0.84))
                    }
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 11))
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text("AI 提词器")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(Color(red: 0.06, green: 0.09, blue: 0.16))
                                .lineLimit(1)
                                .minimumScaleFactor(0.84)
                            AIGlowBadge(
                                text: "新",
                                tint: Color(red: 0.35, green: 0.34, blue: 0.84),
                                secondaryTint: Color(red: 0.54, green: 0.32, blue: 0.90)
                            )
                        }
                        Text("同屏录制 · 镜像")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 64)
                .background {
                    B1CardAmbientGlow(
                        cornerRadius: 16,
                        primaryTint: Color(red: 0.35, green: 0.34, blue: 0.84),
                        secondaryTint: Color(red: 0.08, green: 0.56, blue: 0.88),
                        baseOpacity: 0.92,
                        borderColor: Color(red: 0.35, green: 0.34, blue: 0.84).opacity(0.20)
                    )
                }
                .shadow(color: Color(red: 0.35, green: 0.34, blue: 0.84).opacity(0.06), radius: 10, y: 3)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("tool-teleprompter")
        }
        .disabled(isInteractionLocked)
        .opacity(isInteractionLocked ? 0.52 : 1)
    }
}

private struct B1HomeToolGridCard: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @ObservedObject var model: VideoToolModel
    let isInteractionLocked: Bool
    @Binding var photo: PhotosPickerItem?
    let accent: Color
    let onOpenPhotoErase: () -> Void
    let onOpenPhotoCutout: () -> Void
    let onOpenRewrite: () -> Void
    let onOpenOCR: () -> Void
    let onOpenRecord: () -> Void
    let onOpenAudio: () -> Void
    let onOpenFiles: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("常用创作工具")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(Color(red: 0.09, green: 0.13, blue: 0.21))
                Spacer()
                Text("本机零流量处理")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            let gridColumns = Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .top), count: typeSize.isAccessibilitySize ? 2 : 4)
            LazyVGrid(columns: gridColumns, spacing: 10) {
                Button(action: onOpenPhotoErase) {
                    B1GridTileContent(symbol: "eraser.fill", title: "图片擦除", tint: Color(red: 0.88, green: 0.42, blue: 0.14), badge: "本地", isHero: false)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("tool-photo-erase")

                Button(action: onOpenPhotoCutout) {
                    B1GridTileContent(symbol: "scissors", title: "一键抠图", tint: Color(red: 0.48, green: 0.28, blue: 0.88), badge: "透明", isHero: false)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("tool-photo-cutout")

                Button(action: onOpenRewrite) {
                    B1GridTileContent(symbol: "doc.text.magnifyingglass", title: "AI 改写", tint: Color(red: 0.10, green: 0.56, blue: 0.44), badge: "违禁", isHero: false)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("tool-rewrite")

                Button(action: onOpenOCR) {
                    B1GridTileContent(symbol: "text.viewfinder", title: "图片提文案", tint: Color(red: 0.16, green: 0.45, blue: 0.88), badge: nil, isHero: false)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("tool-ocr")

                Button(action: onOpenRecord) {
                    B1GridTileContent(symbol: "mic.fill", title: "现场录音", tint: Color(red: 0.90, green: 0.34, blue: 0.36), badge: nil, isHero: false)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("tool-record")

                Button(action: onOpenAudio) {
                    B1GridTileContent(symbol: "waveform", title: "提取音频", tint: Color(red: 0.06, green: 0.62, blue: 0.68), badge: nil, isHero: false)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("tool-audio")

                PhotosPicker(selection: $photo, matching: .videos, preferredItemEncoding: .current) {
                    B1GridTileContent(symbol: "photo.on.rectangle.angled", title: "从相册选择", tint: Color(red: 0.20, green: 0.49, blue: 0.96), badge: nil, isHero: false)
                }
                .buttonStyle(.plain)

                Button(action: onOpenFiles) {
                    B1GridTileContent(symbol: "folder.fill", title: "从文件选择", tint: Color(red: 0.92, green: 0.52, blue: 0.14), badge: nil, isHero: false)
                }
                .buttonStyle(.plain)
            }
            .disabled(isInteractionLocked)
            .opacity(isInteractionLocked ? 0.52 : 1)
        }
        .padding(14)
        .background(.ultraThinMaterial)
        .background(Color.white.opacity(0.90))
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.black.opacity(0.06), lineWidth: 1))
        .shadow(color: Color.black.opacity(0.04), radius: 10, y: 3)
    }
}

private struct B1ContinueCard: View {
    let hasResult: Bool
    let isInteractionLocked: Bool
    let firstRecord: SavedTranscript?
    let accent: Color
    let onOpenReview: () -> Void
    let onSelectRecord: (SavedTranscript) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("继续处理")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(Color(red: 0.09, green: 0.13, blue: 0.21))
                Spacer()
            }

            if hasResult {
                Button(action: onOpenReview) {
                    HStack(spacing: 8) {
                        Image(systemName: "text.badge.checkmark")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(accent)
                        Text("打开全文校对")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Color(red: 0.12, green: 0.16, blue: 0.23))
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isInteractionLocked)
            } else if firstRecord == nil {
                Text("提取文案后可在此继续逐段校对")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if let item = firstRecord {
                Button {
                    onSelectRecord(item)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.title)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Color(red: 0.12, green: 0.16, blue: 0.23))
                            .lineLimit(2)
                        Text(item.date.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color.white.opacity(0.75), in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                .disabled(isInteractionLocked)
                .accessibilityIdentifier("historyRecord-" + item.id.uuidString)
            }
        }
        .padding(14)
        .background(.ultraThinMaterial)
        .background(Color.white.opacity(0.90))
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).stroke(Color.black.opacity(0.06), lineWidth: 1))
        .shadow(color: Color.black.opacity(0.04), radius: 10, y: 3)
    }
}

private struct B1HomeFailureCard: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let error: String
    let retryAction: VideoToolView.RetryAction?
    let isMediaArchiveError: Bool
    let result: TranscriptResult?
    let pendingAction: Bool
    let isModelBusy: Bool
    let importingPhoto: Bool
    let photoPermissionDeniedFailure: Bool
    let accent: Color
    let accentDeep: Color
    let onRetry: (VideoToolView.RetryAction) -> Void
    let onSaveTextOnly: (TranscriptResult) -> Void
    let onOpenSystemSettings: () -> Void

    var body: some View {
        let errorLayout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
        errorLayout {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.circle.fill")
                Text(error).font(.footnote)
            }
            if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
            VStack(alignment: .trailing, spacing: 6) {
                if let retryAction {
                    Button(retryAction == .archive ? "重试保存文稿" : "重试") {
                        onRetry(retryAction)
                    }
                    .frame(minHeight: 44)
                    .disabled(isModelBusy || pendingAction || importingPhoto)
                }
                if retryAction == .archive, isMediaArchiveError, let result {
                    Button("仅保存文字（不保留原视频）") {
                        onSaveTextOnly(result)
                    }
                    .frame(minHeight: 44)
                    .disabled(isModelBusy || pendingAction)
                }
                if photoPermissionDeniedFailure {
                    Button("打开系统设置") { onOpenSystemSettings() }
                        .frame(minHeight: 44)
                }
            }
        }
        .foregroundStyle(accentDeep)
        .padding(12)
        .background(.white.opacity(0.95), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(accent.opacity(0.24), lineWidth: 1))
    }
}

private struct B1CurrentVideoCard: View {
    @ObservedObject var model: VideoToolModel
    let isInteractionLocked: Bool
    let pendingAction: Bool
    let onSaveCurrent: () -> Void
    let onOpenOCR: (URL) -> Void
    let onOpenSubtitles: (URL?) -> Void
    let onOpenAudio: (URL?) -> Void
    let onShare: (URL) -> Void
    let onClearVideo: () -> Void

    var body: some View {
        GroupBox(model.videoSourceLabel) {
            VStack(alignment: .leading, spacing: 4) {
                if let media = model.videoURL, UTType(filenameExtension: media.pathExtension)?.conforms(to: .movie) == true {
                    Button("保存当前视频到相册") { onSaveCurrent() }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                        .disabled(!model.canSaveVideo || pendingAction)
                    Button("识别视频画面文字") { onOpenOCR(media) }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    Button("去除视频字幕") { onOpenSubtitles(model.videoURL) }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    Button("导出视频音频") { onOpenAudio(model.videoURL) }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                Button("分享原文件") {
                    if let url = model.videoURL { onShare(url) }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
                Button("清除当前素材和文案") { onClearVideo() }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }.frame(maxWidth: .infinity, alignment: .leading).disabled(isInteractionLocked)
        }
    }
}

private struct VideoToolStateObserversModifier: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var model: VideoToolModel
    @Binding var photo: PhotosPickerItem?
    let importingPhoto: Bool
    let isBackupOpen: Bool
    let reminderRequestID: String
    let onPhotoChange: (PhotosPickerItem?) -> Void
    let onClearFailureState: () -> Void
    let onClearLastFailure: () -> Void
    let onSetLastFailure: (String) -> Void
    let onResetPhotoPermissionFailure: () -> Void
    let onResetPasteHint: () -> Void
    let onApplyDeferredAndReceive: () -> Void
    let onReceiveShared: () -> Void
    let onRefreshReminder: () async -> Void
    let onRefreshClipboard: () -> Void
    let onFinishReminder: () -> Void
    let onStartupTask: () async -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: photo) { item in onPhotoChange(item) }
            .onChange(of: model.result) { result in
                if result == nil && model.errorMessage == nil {
                    onClearFailureState()
                } else if model.errorMessage == nil {
                    onClearLastFailure()
                }
            }
            .onChange(of: model.errorMessage) { error in
                if let error { onSetLastFailure(error) }
            }
            .onChange(of: model.shareText) { _ in
                onResetPasteHint()
                onClearFailureState()
            }
            .onChange(of: model.isBusy) { busy in
                if busy {
                    onClearLastFailure()
                    onResetPhotoPermissionFailure()
                } else {
                    onApplyDeferredAndReceive()
                }
            }
            .onChange(of: importingPhoto) { busy in
                if !busy { onApplyDeferredAndReceive() }
            }
            .onChange(of: isBackupOpen) { open in
                if !open {
                    Task { await onRefreshReminder() }
                    onReceiveShared()
                }
            }
            .task { await onStartupTask() }
            .onChange(of: scenePhase) { phase in
                if phase == .active {
                    onRefreshClipboard()
                    onReceiveShared()
                    Task { await onRefreshReminder() }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in
                onRefreshClipboard()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.removedNotification)) { _ in
                onRefreshClipboard()
            }
            .onReceive(NotificationCenter.default.publisher(for: .renewalReminderPresented)) { notification in
                guard notification.object as? String == reminderRequestID else { return }
                onFinishReminder()
            }
    }
}

private struct VideoToolShareRefreshModifier: ViewModifier {
    let archivedOCRDraftWriteFailed: Bool
    let activeToolID: UUID?
    let showReview: Bool
    let sharedBriefID: BriefEntry.ID?
    let showRenewalSteps: Bool
    let shareSheetItemID: UUID?
    let showFiles: Bool
    let confirmsHistoryDeletion: Bool
    let loadingBackground: Bool
    let toolBusy: Bool
    let showBYOKSettings: Bool
    let showTeleprompterRunner: Bool
    let draftErrorIsNil: Bool
    let errorMessageIsNil: Bool
    let onToolClosed: () -> Void
    let onReceiveShared: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: archivedOCRDraftWriteFailed) { failed in if !failed { onReceiveShared() } }
            .onChange(of: activeToolID) { id in if id == nil { onToolClosed() } }
            .onChange(of: showReview) { showing in if !showing { onReceiveShared() } }
            .onChange(of: sharedBriefID) { id in if id == nil { onReceiveShared() } }
            .onChange(of: showRenewalSteps) { showing in if !showing { onReceiveShared() } }
            .onChange(of: shareSheetItemID) { id in if id == nil { onReceiveShared() } }
            .onChange(of: showFiles) { showing in if !showing { onReceiveShared() } }
            .onChange(of: confirmsHistoryDeletion) { confirming in if !confirming { onReceiveShared() } }
            .onChange(of: loadingBackground) { busy in if !busy { onReceiveShared() } }
            .onChange(of: toolBusy) { busy in if !busy { onReceiveShared() } }
            .onChange(of: showBYOKSettings) { showing in if !showing { onReceiveShared() } }
            .onChange(of: showTeleprompterRunner) { showing in if !showing { onReceiveShared() } }
            .onChange(of: draftErrorIsNil) { cleared in if cleared { onReceiveShared() } }
            .onChange(of: errorMessageIsNil) { cleared in if cleared { onReceiveShared() } }
    }
}

private struct VideoToolPresentationsModifier: ViewModifier {
    @ObservedObject var model: VideoToolModel
    @ObservedObject var appearance: BackgroundPreferences
    @Binding var showFiles: Bool
    @Binding var activeTool: VideoToolView.ToolRoute?
    let ocrDraftWriteFailed: Bool
    let recordingActive: Bool
    let toolBusy: Bool
    @Binding var confirmsClosingOCR: Bool
    @Binding var sharedBrief: BriefEntry?
    @Binding var showRenewalSteps: Bool
    @Binding var shareSheetItem: VideoToolView.ShareSheetItem?
    let retryAction: VideoToolView.RetryAction?
    let archiveFailure: String?
    let photoPermissionDeniedFailure: Bool
    let onFileImporterResult: (Result<URL, Error>) -> Void
    let toolContent: (VideoToolView.ToolRoute) -> AnyView
    let onArchiveFull: (TranscriptResult) -> Void
    let onArchiveTextOnly: (TranscriptResult) -> Void
    let onOpenSystemSettings: () -> Void

    func body(content: Content) -> some View {
        content
            .fileImporter(isPresented: $showFiles, allowedContentTypes: [.movie, .audio], onCompletion: onFileImporterResult)
            .sheet(item: $activeTool) { route in
                NavigationStack {
                    toolContent(route)
                        .scrollContentBackground(.hidden)
                        .background(AppBackground().ignoresSafeArea())
                        .navigationTitle(route.tool == .ocr && route.source != nil ? "识别当前帧" : route.tool.rawValue)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("关闭") {
                                    if route.tool == .ocr && ocrDraftWriteFailed { confirmsClosingOCR = true }
                                    else { activeTool = nil }
                                }
                                .disabled((route.tool == .record && recordingActive) || (toolBusy && (route.tool == .subtitles || route.tool == .audio || route.tool == .photoErase || route.tool == .photoCutout)))
                                .accessibilityIdentifier("关闭工具")
                            }
                        }
                }
                .environmentObject(appearance)
                .interactiveDismissDisabled((route.tool == .ocr && ocrDraftWriteFailed) || (route.tool == .record && recordingActive) || (toolBusy && (route.tool == .subtitles || route.tool == .audio || route.tool == .photoErase || route.tool == .photoCutout)))
                .alert("校对尚未写入", isPresented: $confirmsClosingOCR) {
                    Button("保留校对", role: .cancel) {}
                    Button("放弃并关闭", role: .destructive) { activeTool = nil }
                } message: {
                    Text("请先复制文字，或重试保存。关闭后会保留上次成功写入的内容。")
                }
            }
            .sheet(item: $sharedBrief) { BriefDocument(entry: $0) }
            .sheet(isPresented: $showRenewalSteps) { RenewalStepsView() }
            .sheet(item: $shareSheetItem) { item in VideoShareSheet(fileURL: item.url) }
            .alert("提示", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
                if retryAction == .archive, let result = model.result, model.errorMessage == archiveFailure {
                    Button("重试保存文稿") { onArchiveFull(result) }
                    if model.isMediaArchiveError {
                        Button("仅保存文字（不保留原视频）") { onArchiveTextOnly(result) }
                    }
                }
                if photoPermissionDeniedFailure {
                    Button("打开系统设置") { onOpenSystemSettings() }
                }
                Button("知道了", role: .cancel) { model.errorMessage = nil }
            } message: { Text(model.errorMessage ?? "") }
    }
}



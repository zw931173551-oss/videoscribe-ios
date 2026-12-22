import Foundation
import SwiftUI
import AVFoundation
#if os(iOS)
import UIKit
#endif

@MainActor
final class VideoToolModel: ObservableObject {
    @Published var shareText = "" {
        didSet {
            guard shareText != oldValue else { return }
            revision += 1
            stageToken += 1
            restoredSource = ""
            videoURL = nil
            downloadedShareText = nil
            detachedMediaForArchiving = false
            progress = nil
            resetTranscript()
            errorMessage = nil
            status = shareText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "请选择手机中的视频，或粘贴视频分享链接。"
                : "已输入新链接，可保存视频到相册，或单独提取文案。"
        }
    }
    @Published private(set) var videoURL: URL?
    @Published private(set) var result: TranscriptResult?
    @Published private(set) var transcriptID: UUID?
    @Published private(set) var draftError: String?
    @Published private(set) var isMediaArchiveError = false
    @Published private(set) var retryCandidate: SegmentRetryCandidate?
    @Published private(set) var isBusy = false
    @Published private(set) var status = "请选择手机中的视频，或粘贴视频分享链接。"
    @Published var errorMessage: String?
    @Published private(set) var progress: Double?

    private let transcriber: (any OnDeviceTranscribing)?
    private let downloader: (any PlatformVideoDownloading)?
    private let videoSaver: (any VideoSaving)?
    private var downloadedShareText: String?
    private var revision = 0
    private var stageToken = 0
    private var retryRevision = 0
    private var isRetryingSegment = false
    private var activeJobTask: Task<Void, Never>?
    private var activeJobGeneration: UInt64 = 0
    private var detachedMediaForArchiving = false
    private var restoredSource = ""
    var sourceForArchiving: String { normalizedShareText.isEmpty ? restoredSource : normalizedShareText }

    var shortSourceTitle: String {
        let source = sourceForArchiving.trimmingCharacters(in: .whitespacesAndNewlines)
        if source.isEmpty { return "本地素材" }
        if source.hasPrefix("http"), let host = URL(string: source)?.host { return host }
        return String(source.prefix(45))
    }

    init(transcriber: (any OnDeviceTranscribing)? = nil,
         downloader: (any PlatformVideoDownloading)? = nil,
         videoSaver: (any VideoSaving)? = nil) {
        self.transcriber = transcriber
        self.downloader = downloader
        self.videoSaver = videoSaver
    }

    private var normalizedShareText: String { shareText.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canTranscribe: Bool {
        guard transcriber != nil && !isBusy else { return false }
        return normalizedShareText.isEmpty ? videoURL != nil : downloader != nil
    }
    var canDownload: Bool {
        downloader != nil && videoSaver != nil && !normalizedShareText.isEmpty && !isBusy
    }
    var canSaveVideo: Bool { videoSaver != nil && videoURL != nil && !isBusy }
    var hasTranscriber: Bool { transcriber != nil }
    var hasDownloader: Bool { downloader != nil }
    var hasLink: Bool { !shareText.isEmpty }
    var videoSourceLabel: String { downloadedShareText == nil ? "本地素材已就绪" : "链接视频已就绪" }

    /// Copy the security-scoped file into app-owned storage before releasing it.
    func importFile(_ source: URL) {
        guard !isBusy else { return }
        prepareForNewLocalSelection()
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        do {
            let copy = try Self.copyToPrivateTemporaryFile(source)
            selectVideo(copy, sourceName: source.lastPathComponent)
        } catch {
            status = "没有取得可用视频。"
            errorMessage = "无法读取所选视频：\(error.localizedDescription)"
        }
    }

    /// A completed picker selection starts a new task even if copying fails.
    func prepareForNewLocalSelection() {
        guard !isBusy else { return }
        shareText = ""
        revision += 1
        stageToken += 1
        restoredSource = ""
        videoURL = nil
        downloadedShareText = nil
        detachedMediaForArchiving = false
        progress = nil
        resetTranscript()
        errorMessage = nil
        status = "正在读取所选视频。"
    }

    func failLocalSelection(_ message: String) {
        guard !isBusy else { return }
        progress = nil
        status = "没有取得可用视频。"
        errorMessage = message
    }

    func selectVideo(_ fileURL: URL, sourceName: String = "") {
        guard !isBusy else { return }
        guard fileURL.isFileURL, FileManager.default.isReadableFile(atPath: fileURL.path) else {
            prepareForNewLocalSelection()
            status = "没有取得可用视频。"
            errorMessage = "没有取得可读取的视频文件，请重新选择。"
            return
        }
        // An explicit local selection takes precedence over any old link.
        shareText = ""
        revision += 1
        stageToken += 1
        downloadedShareText = nil
        detachedMediaForArchiving = false
        progress = nil
        restoredSource = sourceName
        videoURL = fileURL
        resetTranscript()
        errorMessage = nil
        status = "视频已就绪，可提取文案或保存到相册。"
    }

    func setActiveJobTask(_ task: Task<Void, Never>?) {
        activeJobTask = task
    }

    func cancelActiveJob() {
        activeJobGeneration &+= 1
        activeJobTask?.cancel()
        activeJobTask = nil
        revision += 1
        stageToken += 1
        progress = nil
        isBusy = false
        setIdleTimerDisabled(false)
        errorMessage = nil
        status = "已取消当前操作。"
    }

    /// These controls clear only what is displayed, not the source files.
    func clearLink() {
        guard !isBusy else { return }
        shareText = ""
    }

    func clearVideo(keeping extraTemporaryURLs: Set<URL> = []) {
        guard !isBusy else { return }
        revision += 1
        stageToken += 1
        restoredSource = ""
        videoURL = nil
        downloadedShareText = nil
        detachedMediaForArchiving = false
        progress = nil
        resetTranscript()
        errorMessage = nil
        status = normalizedShareText.isEmpty ? "已清除当前视频和文案。" : "已清除当前视频；链接仍在，可重新下载。"
        Self.cleanupTemporaryFiles(keeping: extraTemporaryURLs, includeAllTemp: true)
    }

    func associateCopiedMedia(_ copy: URL) -> Bool {
        guard !isBusy, result != nil else { return false }
        videoURL = copy
        revision += 1
        stageToken += 1
        detachedMediaForArchiving = false
        progress = nil
        retryCandidate = nil
        errorMessage = nil
        status = "原素材已关联。"
        return true
    }

    func associateMedia(_ source: URL) -> Bool {
        guard !isBusy, result != nil else { return false }
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        do {
            return associateCopiedMedia(try Self.copyToPrivateTemporaryFile(source))
        } catch {
            errorMessage = "关联视频失败，文案已保留：" + error.localizedDescription
            return false
        }
    }

    func restoreTranscript(_ record: SavedTranscript, in library: TranscriptLibrary) {
        guard !isBusy else { return }
        let entry = library.drafts[record.id] ?? record
        shareText = ""
        revision += 1
        stageToken += 1
        restoredSource = entry.source
        downloadedShareText = nil
        detachedMediaForArchiving = false
        progress = nil
        let mediaURL = library.mediaURL(for: entry)
        videoURL = mediaURL
        transcriptID = entry.id
        result = entry.result
        retryCandidate = nil
        draftError = library.draftWriteErrors[entry.id]
        isMediaArchiveError = library.draftMediaErrors[entry.id] != nil
        errorMessage = nil
        if library.drafts[entry.id] != nil { status = "本机草稿已恢复。" }
        else { status = mediaURL == nil ? "历史文案已恢复，请关联原视频以使用时间定位。" : "历史视频和文案已恢复。" }
    }

    func archiveTranscript(in library: TranscriptLibrary, includeMedia: Bool = true) -> String? {
        guard !isBusy, let result, let transcriptID else { return "没有可保存的文稿。" }
        let mediaURL = (includeMedia && !detachedMediaForArchiving) ? videoURL : nil
        let stagedError = library.stage(result, id: transcriptID, source: sourceForArchiving, mediaURL: mediaURL)
        draftError = stagedError
        isMediaArchiveError = library.draftMediaErrors[transcriptID] != nil
        if let stagedError { return stagedError }
        if !includeMedia { detachedMediaForArchiving = true }
        let archiveError = library.archiveDraft(transcriptID)
        if archiveError == nil { isMediaArchiveError = false }
        return archiveError
    }

    func discardFailedDraftChanges(in library: TranscriptLibrary) {
        guard !isBusy else { return }
        guard let id = transcriptID else {
            draftError = nil
            isMediaArchiveError = false
            return
        }
        if let durable = library.discardFailedDraft(id) {
            result = durable.result
            restoredSource = durable.source
            videoURL = library.mediaURL(for: durable)
        } else {
            resetTranscript()
        }
        draftError = nil
        isMediaArchiveError = false
        errorMessage = nil
    }

    func editSegment(_ id: UUID, text: String, in library: TranscriptLibrary, keyPoints: (String) -> [String]) {
        guard !isBusy, let result, let original = result.segments.first(where: { $0.id == id }),
              original.text != text, let updated = result.replacingSegment(id, text: text, keyPoints: keyPoints) else { return }
        stageResult(updated, in: library)
    }

    private func stageResult(_ updated: TranscriptResult, in library: TranscriptLibrary) {
        guard let transcriptID else { return }
        result = updated
        retryCandidate = nil
        let media = detachedMediaForArchiving ? nil : videoURL
        draftError = library.stage(updated, id: transcriptID, source: sourceForArchiving, mediaURL: media)
        isMediaArchiveError = library.draftMediaErrors[transcriptID] != nil
    }

    private func resetTranscript() {
        transcriptID = nil
        result = nil
        draftError = nil
        isMediaArchiveError = false
        retryCandidate = nil
    }

    func clearResult() {
        guard !isBusy else { return }
        revision += 1
        stageToken += 1
        progress = nil
        resetTranscript()
        errorMessage = nil
        status = "已清除当前文案和重点。"
    }

    func downloadVideoToPhotos() async {
        guard !isBusy else { return }
        guard let downloader else { errorMessage = "链接下载功能尚未接入。"; return }
        guard videoSaver != nil else { errorMessage = "保存到相册功能尚未接入。"; return }
        let text = normalizedShareText
        guard !text.isEmpty else { errorMessage = "请先粘贴视频分享内容。"; return }
        activeJobGeneration &+= 1
        let gen = activeJobGeneration
        isBusy = true
        setIdleTimerDisabled(true)
        progress = nil
        defer {
            if activeJobGeneration == gen {
                isBusy = false
                progress = nil
                setIdleTimerDisabled(false)
            }
        }
        let jobRevision = revision
        errorMessage = nil
        let file: URL
        do {
            if downloadedShareText == text, let existing = videoURL,
               existing.isFileURL, FileManager.default.isReadableFile(atPath: existing.path) {
                file = existing
            } else {
                resetTranscript()
                videoURL = nil
                downloadedShareText = nil
                status = "正在下载视频，请保持 App 打开。"
                let downloaded = try await download(downloader, text: text, jobRevision: jobRevision)
                guard revision == jobRevision, !Task.isCancelled else { throw CancellationError() }
                guard downloaded.isFileURL, FileManager.default.isReadableFile(atPath: downloaded.path) else {
                    throw VideoToolError.noReadableVideo
                }
                videoURL = downloaded
                downloadedShareText = text
                file = downloaded
            }
        } catch {
            guard revision == jobRevision else { return }
            if error is CancellationError || Task.isCancelled {
                status = "已取消当前操作。"
                errorMessage = nil
                return
            }
            status = "视频下载失败，未保存到相册。"
            errorMessage = error.localizedDescription
            return
        }
        await saveVideoToPhotos(file, jobRevision: jobRevision)
    }

    func saveCurrentVideoToPhotos() async {
        guard !isBusy else { return }
        guard let file = videoURL, file.isFileURL,
              FileManager.default.isReadableFile(atPath: file.path) else {
            errorMessage = "当前没有可保存的视频，请先下载或选择视频。"
            return
        }
        guard videoSaver != nil else { errorMessage = "保存到相册功能尚未接入。"; return }
        activeJobGeneration &+= 1
        let gen = activeJobGeneration
        isBusy = true
        setIdleTimerDisabled(true)
        progress = nil
        defer {
            if activeJobGeneration == gen {
                isBusy = false
                progress = nil
                setIdleTimerDisabled(false)
            }
        }
        errorMessage = nil
        await saveVideoToPhotos(file, jobRevision: revision)
    }

    private func saveVideoToPhotos(_ file: URL, jobRevision: Int) async {
        guard revision == jobRevision, !Task.isCancelled, let videoSaver else { return }
        progress = nil
        status = "正在保存视频到相册。"
        do {
            try await videoSaver.saveVideo(fileURL: file)
            guard revision == jobRevision, !Task.isCancelled else {
                if Task.isCancelled {
                    status = "已取消当前操作。"
                    errorMessage = nil
                }
                return
            }
            status = "视频已保存到相册。"
        } catch {
            guard revision == jobRevision else { return }
            if error is CancellationError || Task.isCancelled {
                status = "已取消当前操作。"
                errorMessage = nil
                return
            }
            status = "视频尚未保存到相册，可重试保存。"
            errorMessage = "视频未保存到相册：\(error.localizedDescription)"
        }
    }

    func transcribeVideo() async {
        guard !isBusy else { return }
        guard let transcriber else { errorMessage = "手机本地识别功能尚未接入。"; return }
        let text = normalizedShareText
        guard !text.isEmpty || videoURL != nil else { errorMessage = "请先选择视频或粘贴链接。"; return }
        activeJobGeneration &+= 1
        let gen = activeJobGeneration
        isBusy = true
        setIdleTimerDisabled(true)
        progress = nil
        defer {
            if activeJobGeneration == gen {
                isBusy = false
                progress = nil
                setIdleTimerDisabled(false)
            }
        }
        let jobRevision = revision
        detachedMediaForArchiving = false
        resetTranscript()
        errorMessage = nil
        do {
            let file: URL
            if !text.isEmpty {
                if downloadedShareText == text, let existing = videoURL,
                   existing.isFileURL, FileManager.default.isReadableFile(atPath: existing.path) {
                    file = existing
                } else {
                    // Clear stale input first. A failed link must never fall back
                    // to the previously selected local file.
                    videoURL = nil
                    downloadedShareText = nil
                    guard let downloader else { throw VideoToolError.noDownloader }
                    status = "正在下载链接对应的视频，请保持 App 打开。"
                    let downloaded = try await download(downloader, text: text, jobRevision: jobRevision)
                    guard revision == jobRevision else { return }
                    guard downloaded.isFileURL, FileManager.default.isReadableFile(atPath: downloaded.path) else {
                        throw VideoToolError.noReadableVideo
                    }
                    videoURL = downloaded
                    downloadedShareText = text
                    file = downloaded
                }
            } else {
                guard let selected = videoURL else { throw VideoToolError.noReadableVideo }
                file = selected
            }
            stageToken += 1
            let transcribeToken = stageToken
            defer { if stageToken == transcribeToken { stageToken += 1 } }
            progress = nil
            status = "正在手机上识别，请保持 App 打开。"
            let received: TranscriptResult
            if let reporting = transcriber as? any ProgressTranscribing {
                received = try await reporting.transcribe(fileURL: file) { [weak self] fraction, message in
                    Task { @MainActor in
                        guard let self, self.revision == jobRevision, self.stageToken == transcribeToken, self.isBusy else { return }
                        self.progress = fraction; self.status = message
                    }
                }
            } else { received = try await transcriber.transcribe(fileURL: file) }
            guard revision == jobRevision else { return }
            guard !received.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw VideoToolError.emptyTranscript
            }
            transcriptID = UUID()
            result = received
            status = received.warnings.isEmpty
                ? "识别完成，请核对人名、数字及专业词汇。"
                : "识别完成，请查看识别提示并核对文案。"
        } catch {
            guard revision == jobRevision else { return }
            if error is CancellationError || Task.isCancelled {
                status = "已取消当前操作。"
                errorMessage = nil
                return
            }
            status = "未生成文案。"
            errorMessage = error.localizedDescription
        }
    }

    private func download(_ downloader: any PlatformVideoDownloading, text: String, jobRevision: Int) async throws -> URL {
        stageToken += 1
        let downloadToken = stageToken
        defer { if stageToken == downloadToken { stageToken += 1 } }
        progress = nil
        if let reporting = downloader as? any ProgressDownloading {
            return try await reporting.download(shareText: text) { [weak self] fraction, message in
                Task { @MainActor in
                    guard let self, self.revision == jobRevision, self.stageToken == downloadToken, self.isBusy else { return }
                    self.progress = fraction; self.status = message
                }
            }
        }
        return try await downloader.download(shareText: text)
    }

    #if os(iOS)
    private static var activeIdleTimerCount = 0

    private final class KeepAliveBox: @unchecked Sendable {
        let lock = NSLock()
        var holdsIdleTimer = false
        var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
        var expired = false

        func takeTaskID(markingExpired: Bool = false) -> UIBackgroundTaskIdentifier {
            lock.withLock {
                if markingExpired { expired = true }
                let id = backgroundTaskID
                backgroundTaskID = .invalid
                return id
            }
        }

        func storeTaskID(_ id: UIBackgroundTaskIdentifier) -> UIBackgroundTaskIdentifier {
            lock.withLock {
                if expired { return id }
                backgroundTaskID = id
                return .invalid
            }
        }
    }

    private let keepAliveBox = KeepAliveBox()

    deinit {
        let leftoverTask = keepAliveBox.takeTaskID(markingExpired: true)
        if leftoverTask != .invalid {
            if Thread.isMainThread {
                MainActor.assumeIsolated { UIApplication.shared.endBackgroundTask(leftoverTask) }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { UIApplication.shared.endBackgroundTask(leftoverTask) }
                }
            }
        }
        let needsIdleRelease = keepAliveBox.lock.withLock {
            let held = keepAliveBox.holdsIdleTimer
            keepAliveBox.holdsIdleTimer = false
            return held
        }
        if needsIdleRelease {
            Task { @MainActor in
                VideoToolModel.releaseIdleTimerSharedAware()
            }
        }
    }

    private static func acquireIdleTimerSharedAware() {
        let payload: NSMutableDictionary = ["delta": 1, "handled": false]
        NotificationCenter.default.post(name: Notification.Name("com.videoscribe.sharedIdleTimerDelta"), object: payload)
        if (payload["handled"] as? Bool) != true {
            activeIdleTimerCount += 1
            if activeIdleTimerCount == 1 {
                UIApplication.shared.isIdleTimerDisabled = true
            }
        }
    }

    private static func releaseIdleTimerSharedAware() {
        let payload: NSMutableDictionary = ["delta": -1, "handled": false]
        NotificationCenter.default.post(name: Notification.Name("com.videoscribe.sharedIdleTimerDelta"), object: payload)
        if (payload["handled"] as? Bool) != true {
            if activeIdleTimerCount > 0 {
                activeIdleTimerCount -= 1
                if activeIdleTimerCount == 0 {
                    UIApplication.shared.isIdleTimerDisabled = false
                }
            }
        }
    }

    private func setIdleTimerDisabled(_ disabled: Bool) {
        if disabled {
            let acquired = keepAliveBox.lock.withLock {
                guard !keepAliveBox.holdsIdleTimer else { return false }
                keepAliveBox.holdsIdleTimer = true
                return true
            }
            if acquired {
                Self.acquireIdleTimerSharedAware()
            }
            let shouldStartBG = keepAliveBox.lock.withLock {
                keepAliveBox.backgroundTaskID == .invalid
            }
            if shouldStartBG {
                keepAliveBox.lock.withLock { keepAliveBox.expired = false }
                let box = keepAliveBox
                let bgID = UIApplication.shared.beginBackgroundTask(withName: "VideoScribeMediaJob") {
                    let expiredID = box.takeTaskID(markingExpired: true)
                    if expiredID != .invalid {
                        if Thread.isMainThread {
                            MainActor.assumeIsolated { UIApplication.shared.endBackgroundTask(expiredID) }
                        } else {
                            DispatchQueue.main.sync {
                                MainActor.assumeIsolated { UIApplication.shared.endBackgroundTask(expiredID) }
                            }
                        }
                    }
                }
                let obsolete = keepAliveBox.storeTaskID(bgID)
                if obsolete != .invalid {
                    UIApplication.shared.endBackgroundTask(obsolete)
                }
            }
        } else {
            let released = keepAliveBox.lock.withLock {
                guard keepAliveBox.holdsIdleTimer else { return false }
                keepAliveBox.holdsIdleTimer = false
                return true
            }
            if released {
                Self.releaseIdleTimerSharedAware()
            }
            endMediaBackgroundTask()
        }
    }

    private func endMediaBackgroundTask() {
        let id = keepAliveBox.takeTaskID()
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
    }
    #else
    private func setIdleTimerDisabled(_ disabled: Bool) {}
    #endif

    private final class ExportSessionBox: @unchecked Sendable {
        let session: AVAssetExportSession
        init(_ session: AVAssetExportSession) { self.session = session }
    }

    func retrySegment(_ segment: TranscriptSegment) async {
        guard !Task.isCancelled, !isBusy, !isRetryingSegment,
              let file = videoURL, let transcriber, result?.segments.contains(segment) == true else { return }
        isBusy = true
        isRetryingSegment = true
        progress = nil
        let jobRevision = revision
        let jobRetryRevision = retryRevision
        defer { isBusy = false; isRetryingSegment = false; progress = nil }
        retryCandidate = nil
        errorMessage = nil
        status = "正在重试所选片段。"
        let clip = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: clip) }
        do {
            guard segment.start.isFinite, segment.end.isFinite, segment.end > segment.start else {
                throw VideoToolError.noReadableVideo
            }
            guard let exporter = AVAssetExportSession(asset: AVURLAsset(url: file), presetName: AVAssetExportPresetAppleM4A) else { throw VideoToolError.noReadableVideo }
            exporter.outputURL = clip
            exporter.outputFileType = .m4a
            exporter.timeRange = CMTimeRange(start: CMTime(seconds: max(0, segment.start), preferredTimescale: 600),
                                             end: CMTime(seconds: segment.end, preferredTimescale: 600))
            let box = ExportSessionBox(exporter)
            await withTaskCancellationHandler {
                await box.session.export()
            } onCancel: {
                box.session.cancelExport()
            }
            guard revision == jobRevision, retryRevision == jobRetryRevision, !Task.isCancelled else { return }
            guard exporter.status == .completed else { throw exporter.error ?? VideoToolError.noReadableVideo }
            let replacement = try await transcriber.transcribe(fileURL: clip)
            guard revision == jobRevision, retryRevision == jobRetryRevision, !Task.isCancelled else { return }
            let text = replacement.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw VideoToolError.emptyTranscript }
            retryCandidate = SegmentRetryCandidate(original: segment, text: text, keyPoints: replacement.keyPoints,
                                                   warnings: replacement.warnings)
            status = "片段已重新识别，请比较文案并选择是否采用。"
        } catch is CancellationError {
            guard revision == jobRevision, retryRevision == jobRetryRevision else { return }
            if result != nil { status = "已保留当前文案。" }
        } catch {
            guard revision == jobRevision, retryRevision == jobRetryRevision, !Task.isCancelled else { return }
            errorMessage = "片段重试失败：\(error.localizedDescription)"
            status = "重试失败，原文保留。"
        }
    }

    func discardSegmentRetry() {
        guard isRetryingSegment || retryCandidate != nil else { return }
        retryRevision += 1
        retryCandidate = nil
        if result != nil { status = "已保留当前文案。" }
    }

    func adoptSegmentRetry(in library: TranscriptLibrary) -> Bool {
        guard !isBusy, let candidate = retryCandidate, let result,
              result.segments.contains(candidate.original),
              let changed = result.replacingSegment(candidate.original.id, text: candidate.text, keyPoints: { text in
                  let points = Set((result.keyPoints + candidate.keyPoints).filter { !$0.isEmpty && text.contains($0) })
                  return points.sorted { (text.range(of: $0)?.lowerBound ?? text.endIndex) < (text.range(of: $1)?.lowerBound ?? text.endIndex) }
              }) else { return false }
        var updated = TranscriptResult(transcript: changed.transcript, keyPoints: changed.keyPoints,
                                       warnings: changed.warnings + candidate.warnings.filter { !changed.warnings.contains($0) })
        updated.segments = changed.segments
        stageResult(updated, in: library)
        status = "已采用重新识别的片段。"
        return true
    }

    nonisolated static func copyToPrivateTemporaryFile(_ source: URL) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("video-scribe-imports", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let safeExtension = source.pathExtension.isEmpty ? "mov" : source.pathExtension
        let destination = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(safeExtension)
        try FileManager.default.copyItem(at: source, to: destination)
        return destination
    }

    nonisolated static func cleanupTemporaryFiles(keeping extraURLs: Set<URL> = [], includeAllTemp: Bool = false) {
        let fm = FileManager.default
        let keptPaths = Set(extraURLs.map { $0.standardizedFileURL.resolvingSymlinksInPath().path })

        let importsDir = fm.temporaryDirectory.appendingPathComponent("video-scribe-imports", isDirectory: true)
        if let importItems = try? fm.contentsOfDirectory(
            at: importsDir,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) {
            for item in importItems {
                let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values?.isSymbolicLink != true, values?.isRegularFile == true else { continue }
                let path = item.standardizedFileURL.resolvingSymlinksInPath().path
                if !keptPaths.contains(path) {
                    try? fm.removeItem(at: item)
                }
            }
        }

        let cutoff = Date().addingTimeInterval(-900)
        if let tmpItems = try? fm.contentsOfDirectory(
            at: fm.temporaryDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for item in tmpItems {
                let name = item.lastPathComponent
                let isTextExport = name.hasPrefix("视频文案-") && (name.hasSuffix(".txt") || name.hasSuffix(".srt"))
                let isManagedScratch =
                    name.hasPrefix("v9-rgb-") || name.hasPrefix("v9-m-") || name.hasPrefix("v9-carry-") || name.hasPrefix("v9-bank-")
                    || name.hasPrefix("subtitle-auto-") || name.hasPrefix("subtitle-picture-")
                    || name.hasPrefix("subtitle-source-") || name.hasPrefix("subtitle-reference-")
                    || name.hasPrefix("去字幕-") || name.hasPrefix("字幕预览-")
                    || (name.hasPrefix("vs-dl-") && name.hasSuffix(".tmp"))
                    || (name.hasPrefix("mix-") && name.hasSuffix(".caf"))
                    || ((name.hasPrefix("视频原声-") || name.hasPrefix("背景音乐-") || name.hasPrefix("人声-")) && (name.hasSuffix(".m4a") || name.hasSuffix(".wav")))
                    || ((name.hasPrefix("图片擦除-") || name.hasPrefix("一键抠图-")) && name.hasSuffix(".png"))
                    || (name.hasPrefix("提词录制-") && name.hasSuffix(".mov"))
                    || (item.pathExtension == "vocr" && UUID(uuidString: item.deletingPathExtension().lastPathComponent) != nil)
                guard isTextExport || isManagedScratch else { continue }
                let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey])
                guard values?.isSymbolicLink != true, values?.isRegularFile == true else { continue }
                if !isTextExport && !includeAllTemp,
                   let mtime = values?.contentModificationDate, mtime >= cutoff {
                    continue
                }
                let path = item.standardizedFileURL.resolvingSymlinksInPath().path
                if !keptPaths.contains(path) {
                    try? fm.removeItem(at: item)
                }
            }
        }
    }
}

private enum VideoToolError: LocalizedError {
    case noReadableVideo, noDownloader
    case emptyTranscript
    var errorDescription: String? {
        switch self {
        case .noReadableVideo: return "没有取得可读取的视频文件。"
        case .noDownloader: return "链接下载功能尚未接入。"
        case .emptyTranscript: return "没有识别出清晰的语音，无法生成文案。"
        }
    }
}

import Foundation

private enum CheckFailure: Error { case downloadFailed, saveFailed }

private final class Downloader: PlatformVideoDownloading {
    var requests: [String] = []
    var shouldFail = false
    let file: URL
    init(file: URL) { self.file = file }
    func download(shareText: String) async throws -> URL {
        requests.append(shareText)
        if shouldFail { throw CheckFailure.downloadFailed }
        return file
    }
}

private final class Transcriber: OnDeviceTranscribing {
    var files: [URL] = []
    var response: TranscriptResult?
    func transcribe(fileURL: URL) async throws -> TranscriptResult {
        files.append(fileURL)
        return response ?? TranscriptResult(transcript: fileURL.lastPathComponent, keyPoints: ["重点"])
    }
}

private final class VideoSaver: VideoSaving {
    var files: [URL] = []
    var shouldFail = false

    func saveVideo(fileURL: URL) async throws {
        files.append(fileURL)
        if shouldFail { throw CheckFailure.saveFailed }
    }
}

private final class DelayedDownloader: PlatformVideoDownloading {
    var continuation: CheckedContinuation<URL, Error>?
    func download(shareText: String) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation = $0 }
    }
}

private final class DelayedTranscriber: OnDeviceTranscribing {
    var continuation: CheckedContinuation<TranscriptResult, Error>?
    func transcribe(fileURL: URL) async throws -> TranscriptResult {
        try await withCheckedThrowingContinuation { continuation = $0 }
    }
}

private final class PhasedDownloader: ProgressDownloading, @unchecked Sendable {
    let file: URL
    var capturedProgress: (@Sendable (Double?, String) -> Void)?
    init(file: URL) { self.file = file }
    func download(shareText: String) async throws -> URL { file }
    func download(shareText: String, progress: @escaping @Sendable (Double?, String) -> Void) async throws -> URL {
        capturedProgress = progress
        progress(0.25, "下载进度")
        await Task.yield()
        return file
    }
}

private final class PhasedTranscriber: ProgressTranscribing, @unchecked Sendable {
    var downloader: PhasedDownloader?
    var checkProgress: (@MainActor () -> Void)?
    func transcribe(fileURL: URL) async throws -> TranscriptResult {
        TranscriptResult(transcript: "ok", keyPoints: [])
    }
    func transcribe(fileURL: URL, progress: @escaping @Sendable (Double, String) -> Void) async throws -> TranscriptResult {
        progress(0.8, "转写进度")
        try? await Task.sleep(nanoseconds: 25_000_000)
        // Fire stale download callback during transcribe stage: stageToken must drop it.
        downloader?.capturedProgress?(0.1, "过时下载回调")
        try? await Task.sleep(nanoseconds: 25_000_000)
        await MainActor.run {
            checkProgress?()
        }
        return TranscriptResult(transcript: "阶段隔离通过", keyPoints: [])
    }
}

@main
struct VideoToolModelChecks {
    @MainActor static func main() async throws {
        let arguments = CommandLine.arguments
        if arguments.count == 5 && arguments[1] == "--verify-draft-after-restart" {
            let folder = URL(fileURLWithPath: arguments[2], isDirectory: true)
            let library = TranscriptLibrary(directory: folder)
            let record = library.reviewRecords.first { $0.source == "测试来源" }
            precondition(record?.result.transcript == arguments[3])
            precondition(library.drafts.count == Int(arguments[4]))
            precondition(record.flatMap { library.mediaURL(for: $0) }?.lastPathComponent == "local.mp4")
            return
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("video-scribe-model-check-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("local.mp4")
        let linked = root.appendingPathComponent("linked.mp4")
        try Data("local".utf8).write(to: original)
        try Data("linked".utf8).write(to: linked)
        let download = Downloader(file: linked)
        let transcriber = Transcriber()
        let model = VideoToolModel(transcriber: transcriber, downloader: download)
        model.selectVideo(original)
        await model.transcribeVideo()
        precondition(model.result?.transcript == "local.mp4")
        model.shareText = "https://v.douyin.com/example/"
        precondition(model.result == nil && model.videoURL == nil && model.canTranscribe)
        await model.transcribeVideo()
        precondition(download.requests.count == 1)
        precondition(transcriber.files.last == linked && model.result?.transcript == "linked.mp4")
        await model.transcribeVideo()
        precondition(download.requests.count == 1, "a completed link download should be reused")
        model.clearResult()
        precondition(model.result == nil && model.videoURL == linked)
        model.clearVideo()
        precondition(model.result == nil && model.videoURL == nil && model.canTranscribe)
        precondition(FileManager.default.fileExists(atPath: linked.path), "clear must not delete a source file")
        download.shouldFail = true
        await model.transcribeVideo()
        precondition(model.result == nil && model.videoURL == nil && transcriber.files.count == 3)
        precondition(model.errorMessage != nil)
        model.selectVideo(original)
        precondition(model.shareText.isEmpty && model.videoURL == original && model.result == nil)
        await model.transcribeVideo()
        precondition(model.result?.transcript == "local.mp4")
        model.importFile(root.appendingPathComponent("missing.mp4"))
        precondition(model.videoURL == nil && model.result == nil && model.errorMessage != nil,
                     "failed local selection must not retain old results")
        model.selectVideo(original)
        await model.transcribeVideo()
        model.selectVideo(root.appendingPathComponent("missing.mp4"))
        precondition(model.videoURL == nil && model.result == nil && model.errorMessage != nil,
                     "unreadable selected file must not retain old results")
        model.selectVideo(original)
        await model.transcribeVideo()
        model.shareText = "https://v.douyin.com/new/"
        model.clearLink()
        precondition(model.shareText.isEmpty && model.videoURL == nil && model.result == nil)
        precondition(FileManager.default.fileExists(atPath: original.path))
        // If a source changes while an async download is suspended, the old
        // completion must never install its video or transcribe it.
        let slow = DelayedDownloader()
        let otherTranscriber = Transcriber()
        let racing = VideoToolModel(transcriber: otherTranscriber, downloader: slow)
        racing.shareText = "https://v.douyin.com/old/"
        let pending = Task { await racing.transcribeVideo() }
        for _ in 0..<100 where slow.continuation == nil { await Task.yield() }
        guard let continuation = slow.continuation else { fatalError("download did not start") }
        racing.shareText = "https://v.douyin.com/new/"
        continuation.resume(returning: linked)
        await pending.value
        precondition(racing.videoURL == nil && racing.result == nil && otherTranscriber.files.isEmpty)
        precondition(racing.shareText.hasSuffix("/new/") && !racing.isBusy)
        // An old local transcription completing after a new link is pasted must
        // also be discarded rather than shown as the link's result.
        let slowSpeech = DelayedTranscriber()
        let changing = VideoToolModel(transcriber: slowSpeech, downloader: download)
        changing.selectVideo(original)
        let pendingSpeech = Task { await changing.transcribeVideo() }
        for _ in 0..<100 where slowSpeech.continuation == nil { await Task.yield() }
        guard let speechContinuation = slowSpeech.continuation else { fatalError("speech did not start") }
        changing.shareText = "https://v.douyin.com/new/"
        speechContinuation.resume(returning: TranscriptResult(transcript: "previous video", keyPoints: []))
        await pendingSpeech.value
        precondition(changing.videoURL == nil && changing.result == nil && !changing.isBusy)
        // Full text and the shorter extract must remain separate even when the
        // input is long and contains newlines and punctuation.
        let longText = String(repeating: "第一段完整内容，包含文字。\n", count: 3000) + "全文末尾标识。"
        let longTranscript = Transcriber()
        longTranscript.response = TranscriptResult(transcript: longText, keyPoints: ["一个独立重点"],
                                                    warnings: ["第 2 段没有识别到语音，可能是静音或漏识。"])
        let textModel = VideoToolModel(transcriber: longTranscript, downloader: download)
        textModel.selectVideo(original)
        await textModel.transcribeVideo()
        precondition(textModel.result?.transcript == longText, "full transcript must not be truncated or replaced by summary")
        precondition(textModel.result?.keyPoints == ["一个独立重点"])
        precondition(textModel.result?.warnings == ["第 2 段没有识别到语音，可能是静音或漏识。"])
        precondition(textModel.status.contains("查看识别提示"), "warnings must be visible in the completion status")
        precondition(!longText.contains("第 2 段没有识别到语音"), "warning must remain separate from transcript")

        // Saving a link is independent of transcription and succeeds only when
        // the saver confirms that Photos accepted the file.
        let saveDownload = Downloader(file: linked)
        let saver = VideoSaver()
        let saveModel = VideoToolModel(downloader: saveDownload, videoSaver: saver)
        saveModel.shareText = "https://v.douyin.com/save/"
        precondition(saveModel.hasLink && saveModel.canDownload && !saveModel.canTranscribe)
        await saveModel.downloadVideoToPhotos()
        precondition(saveDownload.requests.count == 1 && saver.files == [linked])
        precondition(saveModel.videoURL == linked && saveModel.result == nil)
        precondition(saveModel.status == "视频已保存到相册。")
        precondition(saveModel.hasLink, "clear-link control must stay visible after download completes")
        saveModel.clearLink()
        precondition(saveModel.shareText.isEmpty && !saveModel.hasLink)
        precondition(saveModel.videoURL == nil && !saveModel.canDownload && !saveModel.canTranscribe)
        precondition(saveModel.status == "请选择手机中的视频，或粘贴视频分享链接。")

        // Extracting text never saves to Photos. Saving afterward reuses that
        // same link's video and does not erase the transcript or transcribe it again.
        let separateDownload = Downloader(file: linked)
        let separateTranscriber = Transcriber()
        let separateSaver = VideoSaver()
        let separate = VideoToolModel(transcriber: separateTranscriber, downloader: separateDownload,
                                      videoSaver: separateSaver)
        separate.shareText = "https://www.xiaohongshu.com/example"
        await separate.transcribeVideo()
        precondition(separateSaver.files.isEmpty && separateDownload.requests.count == 1)
        let transcript = separate.result
        await separate.downloadVideoToPhotos()
        precondition(separateDownload.requests.count == 1 && separateSaver.files == [linked])
        precondition(separateTranscriber.files == [linked] && separate.result == transcript)

        // A denied or failed Photos save leaves the downloaded file available
        // for a retry and never presents the operation as a successful save.
        let failingDownload = Downloader(file: linked)
        let failingSaver = VideoSaver()
        failingSaver.shouldFail = true
        let retry = VideoToolModel(downloader: failingDownload, videoSaver: failingSaver)
        retry.shareText = "https://v.douyin.com/retry/"
        await retry.downloadVideoToPhotos()
        precondition(retry.videoURL == linked && retry.errorMessage != nil && retry.canSaveVideo)
        precondition(retry.status.contains("尚未保存"))
        failingSaver.shouldFail = false
        await retry.saveCurrentVideoToPhotos()
        precondition(failingDownload.requests.count == 1 && failingSaver.files == [linked, linked])
        precondition(retry.errorMessage == nil && retry.status == "视频已保存到相册。")

        let failedDownload = Downloader(file: linked)
        failedDownload.shouldFail = true
        let untouchedSaver = VideoSaver()
        let failed = VideoToolModel(downloader: failedDownload, videoSaver: untouchedSaver)
        failed.shareText = "https://v.douyin.com/failed/"
        await failed.downloadVideoToPhotos()
        precondition(failed.videoURL == nil && failed.errorMessage != nil && untouchedSaver.files.isEmpty)
        precondition(failed.status.contains("未保存到相册"))

        let slowSaveDownload = DelayedDownloader()
        let raceSaver = VideoSaver()
        let saveRace = VideoToolModel(downloader: slowSaveDownload, videoSaver: raceSaver)
        saveRace.shareText = "https://v.douyin.com/old/"
        let pendingDownload = Task { await saveRace.downloadVideoToPhotos() }
        for _ in 0..<100 where slowSaveDownload.continuation == nil { await Task.yield() }
        guard let saveContinuation = slowSaveDownload.continuation else { fatalError("download did not start") }
        saveRace.shareText = "https://v.douyin.com/new/"
        saveContinuation.resume(returning: linked)
        await pendingDownload.value
        precondition(saveRace.videoURL == nil && raceSaver.files.isEmpty && !saveRace.isBusy)

        let library = TranscriptLibrary(directory: root)
        var old = TranscriptResult(transcript: "旧文稿", keyPoints: [])
        let editable = TranscriptSegment(start: 0, end: 1, text: "旧文稿")
        old.segments = [editable]
        library.save(old, source: "测试来源", mediaURL: original)
        library.save(TranscriptResult(transcript: "另一个来源", keyPoints: []), source: "另一个来源", mediaURL: linked)
        let unrelated = library.records[0]
        let saved = library.records[1]
        model.restoreTranscript(saved, in: library)
        model.editSegment(editable.id, text: "尚在输入的草稿", in: library, keyPoints: { _ in [] })
        try checkDraftInNewProcess(root, "尚在输入的草稿", 1)
        model.restoreTranscript(unrelated, in: library)
        precondition(model.result?.transcript == "另一个来源")
        model.restoreTranscript(saved, in: library)
        precondition(model.result?.transcript == "尚在输入的草稿")
        model.editSegment(editable.id, text: "已手工校对的文稿", in: library, keyPoints: { _ in ["手工校对"] })
        let corrected = model.result
        let index = root.appendingPathComponent("transcript-library-v1.json")
        let originalBytes = try Data(contentsOf: index)
        let backup = root.appendingPathComponent("original-index.json")
        try FileManager.default.moveItem(at: index, to: backup)
        try FileManager.default.createDirectory(at: index, withIntermediateDirectories: false)
        precondition(model.archiveTranscript(in: library) != nil)
        precondition(model.result == corrected && library.records.first { $0.id == saved.id }?.result == old)
        try checkDraftInNewProcess(root, "已手工校对的文稿", 1)
        let backedUpBytes = try Data(contentsOf: backup)
        precondition(backedUpBytes == originalBytes, "a blocked history write must preserve the previous archive")
        try FileManager.default.removeItem(at: index)
        try FileManager.default.moveItem(at: backup, to: index)
        let restarted = TranscriptLibrary(directory: root)
        precondition(restarted.records.first { $0.id == saved.id }?.result == old)
        let reopened = VideoToolModel()
        reopened.restoreTranscript(saved, in: restarted)
        precondition(reopened.result == corrected && reopened.transcriptID == saved.id)
        precondition(reopened.archiveTranscript(in: restarted) == nil)
        precondition(restarted.records.count == 2 && restarted.records.first { $0.id == saved.id }?.result == corrected)
        precondition(restarted.records.first { $0.id == unrelated.id }?.result == unrelated.result)
        try checkDraftInNewProcess(root, "已手工校对的文稿", 0)
        print("PASS: keystroke autosave survives a new process; blocked archive preserves the current draft and original index; retry updates the same record and keeps unrelated sources untouched")

        // Verify progress resets to nil and stale download callbacks do not overwrite transcribe progress.
        let phasedDownloader = PhasedDownloader(file: linked)
        let phasedTranscriber = PhasedTranscriber()
        phasedTranscriber.downloader = phasedDownloader
        let phasedModel = VideoToolModel(transcriber: phasedTranscriber, downloader: phasedDownloader)
        var verifiedDuringTranscribe = false
        phasedTranscriber.checkProgress = {
            precondition(phasedModel.progress == 0.8, "stale download progress must not overwrite transcribe progress")
            precondition(phasedModel.status == "转写进度")
            verifiedDuringTranscribe = true
        }
        phasedModel.shareText = "https://v.douyin.com/phase-test/"
        await phasedModel.transcribeVideo()
        precondition(verifiedDuringTranscribe && phasedModel.progress == nil && phasedModel.status.contains("识别完成"))

        // Verify restoreTranscript -> clearVideo/selectVideo clears restoredSource.
        reopened.restoreTranscript(saved, in: restarted)
        precondition(reopened.sourceForArchiving == "测试来源")
        reopened.clearVideo()
        precondition(reopened.sourceForArchiving.isEmpty && reopened.progress == nil)
        reopened.restoreTranscript(saved, in: restarted)
        reopened.selectVideo(original)
        precondition(reopened.sourceForArchiving.isEmpty && reopened.progress == nil)

        // Verify missing-media retain failure sets isMediaArchiveError and can be saved text-only.
        let missingMediaFile = root.appendingPathComponent("vanished.mov")
        let vanishedDir = root.appendingPathComponent("vanished-lib", isDirectory: true)
        try FileManager.default.createDirectory(at: vanishedDir, withIntermediateDirectories: true)
        let vanishedLib = TranscriptLibrary(directory: vanishedDir)
        let vanishedRec = TranscriptResult(transcript: "初始文字", keyPoints: [])
        vanishedLib.save(vanishedRec, source: "来源A")
        let savedTextOnlyID = vanishedLib.records[0].id
        let editedTextOnly = TranscriptResult(transcript: "仅文字归档测试", keyPoints: [])
        precondition(vanishedLib.stage(editedTextOnly, id: savedTextOnlyID, source: "来源A", mediaURL: missingMediaFile) != nil)
        precondition(vanishedLib.draftMediaErrors[savedTextOnlyID] != nil)
        let deadlockModel = VideoToolModel()
        deadlockModel.restoreTranscript(vanishedLib.records[0], in: vanishedLib)
        precondition(deadlockModel.draftError != nil && deadlockModel.isMediaArchiveError)
        precondition(deadlockModel.archiveTranscript(in: vanishedLib, includeMedia: false) == nil)
        precondition(deadlockModel.draftError == nil && !deadlockModel.isMediaArchiveError)
        precondition(vanishedLib.records[0].result.transcript == "仅文字归档测试")

        // Verify temporary file cleanup sweeps unreferenced imports/exports while preserving kept files.
        let importDir = FileManager.default.temporaryDirectory.appendingPathComponent("video-scribe-imports", isDirectory: true)
        try FileManager.default.createDirectory(at: importDir, withIntermediateDirectories: true)
        let staleImport = importDir.appendingPathComponent("stale-\(UUID().uuidString).mov")
        let keptImport = importDir.appendingPathComponent("kept-\(UUID().uuidString).mov")
        let staleTxt = FileManager.default.temporaryDirectory.appendingPathComponent("视频文案-\(UUID().uuidString).txt")
        let staleSRT = FileManager.default.temporaryDirectory.appendingPathComponent("视频文案-\(UUID().uuidString).srt")
        try Data("a".utf8).write(to: staleImport)
        try Data("b".utf8).write(to: keptImport)
        try Data("c".utf8).write(to: staleTxt)
        try Data("d".utf8).write(to: staleSRT)
        defer { try? FileManager.default.removeItem(at: keptImport) }
        VideoToolModel.cleanupTemporaryFiles(keeping: [keptImport])
        precondition(!FileManager.default.fileExists(atPath: staleImport.path))
        precondition(!FileManager.default.fileExists(atPath: staleTxt.path))
        precondition(!FileManager.default.fileExists(atPath: staleSRT.path))
        precondition(FileManager.default.fileExists(atPath: keptImport.path))

        print("PASS: phase isolation, restoredSource cleanup, text-only deadlock recovery, temp file cleanup")
        print("PASS: independent save and transcription, failures, source changes and clear controls")
    }

    private static func checkDraftInNewProcess(_ root: URL, _ text: String, _ count: Int) throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        child.arguments = ["--verify-draft-after-restart", root.path, text, String(count)]
        try child.run()
        child.waitUntilExit()
        precondition(child.terminationStatus == 0, "draft state must survive a separate process")
    }
}

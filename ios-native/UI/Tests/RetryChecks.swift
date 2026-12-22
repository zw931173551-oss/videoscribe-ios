import Foundation
import AVFoundation

private actor RetryRecognizer: OnDeviceTranscribing {
    private(set) var files: [URL] = []
    private(set) var continuation: CheckedContinuation<TranscriptResult, Error>?
    private var nextText: String?
    private var shouldSuspend = false

    func configure(text: String? = nil, suspend: Bool = false) {
        nextText = text
        shouldSuspend = suspend
    }

    func transcribe(fileURL: URL) async throws -> TranscriptResult {
        files.append(fileURL)
        if files.count > 1 {
            let duration = try await AVURLAsset(url: fileURL).load(.duration).seconds
            precondition(abs(duration - 2) < 0.2, "retry must export the selected two-second range")
        }
        if shouldSuspend {
            return try await withCheckedThrowingContinuation { continuation = $0 }
        }
        let text = nextText ?? (files.count == 1 ? "旧文案" : "新文案")
        let warnings = files.count == 1 ? ["原来文稿的识别提示"] : ["新片段的识别提示"]
        var result = TranscriptResult(transcript: text, keyPoints: [text], warnings: warnings)
        result.segments = [TranscriptSegment(start: 0, end: 2, text: result.transcript)]
        return result
    }
}

@main struct RetryChecks {
    @MainActor static func main() async throws {
        let source = URL(fileURLWithPath: CommandLine.arguments[1])
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = TranscriptLibrary(directory: root)
        let recognizer = RetryRecognizer()
        let model = VideoToolModel(transcriber: recognizer)
        model.selectVideo(source)
        await model.transcribeVideo()
        precondition(model.archiveTranscript(in: library) == nil)
        let old = library.records[0]
        let segment = old.result.segments[0]
        await model.retrySegment(segment)
        precondition(model.result == old.result && library.drafts.isEmpty && library.records[0].result == old.result)
        precondition(model.retryCandidate?.original.text == "旧文案" && model.retryCandidate?.text == "新文案")
        let files = await recognizer.files
        precondition(files.count == 2 && files[1] != source)
        precondition(!FileManager.default.fileExists(atPath: files[1].path))

        model.discardSegmentRetry()
        precondition(model.retryCandidate == nil && model.result == old.result && library.drafts.isEmpty)
        await recognizer.configure(text: " \n")
        await model.retrySegment(segment)
        precondition(model.retryCandidate == nil && model.errorMessage != nil && model.result == old.result)

        await recognizer.configure()
        await model.retrySegment(segment)
        precondition(model.adoptSegmentRetry(in: library))
        precondition(model.result?.transcript == "新文案" && model.result?.keyPoints == ["新文案"])
        precondition(model.result?.warnings == ["原来文稿的识别提示", "新片段的识别提示"])
        precondition(model.result?.segments.first?.id == segment.id)
        precondition(model.result?.segments.first?.start == segment.start && model.result?.segments.first?.end == segment.end)
        precondition(library.records[0].result == old.result && library.drafts[old.id]?.result == model.result)
        let rebooted = TranscriptLibrary(directory: root)
        precondition(rebooted.reviewRecords.first?.result.transcript == "新文案")
        precondition(model.archiveTranscript(in: library) == nil)
        precondition(library.records.count == 1 && library.records[0].id == old.id && library.records[0].result.transcript == "新文案")

        await recognizer.configure(suspend: true)
        let pending = Task { await model.retrySegment(model.result!.segments[0]) }
        var continuation: CheckedContinuation<TranscriptResult, Error>?
        for _ in 0..<200 {
            continuation = await recognizer.continuation
            if continuation != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        guard let continuation else { fatalError("segment recognition did not start") }
        model.shareText = "https://v.douyin.com/new-source/"
        continuation.resume(throwing: CocoaError(.fileReadUnknown))
        await pending.value
        precondition(model.retryCandidate == nil && model.result == nil && model.errorMessage == nil && !model.isBusy && model.progress == nil)
        precondition(library.records.first?.result.transcript == "新文案" && library.drafts.isEmpty)

        // Cancelled segment retry must clean up busy/retrying flags and leave existing result untouched.
        let cancelRecognizer = RetryRecognizer()
        let cancelModel = VideoToolModel(transcriber: cancelRecognizer)
        await cancelRecognizer.configure(text: "初始片段", suspend: false)
        cancelModel.selectVideo(source)
        await cancelModel.transcribeVideo()
        let segToCancel = cancelModel.result!.segments[0]
        await cancelRecognizer.configure(suspend: true)
        let cancelPending = Task { await cancelModel.retrySegment(segToCancel) }
        var cancelCont: CheckedContinuation<TranscriptResult, Error>?
        for _ in 0..<200 {
            cancelCont = await cancelRecognizer.continuation
            if cancelCont != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        cancelPending.cancel()
        cancelCont?.resume(throwing: CancellationError())
        await cancelPending.value
        precondition(!cancelModel.isBusy && cancelModel.progress == nil)
        precondition(cancelModel.retryCandidate == nil && cancelModel.errorMessage == nil && cancelModel.result?.transcript == "初始片段")
        await cancelRecognizer.configure(text: "取消后重识别", suspend: false)
        await cancelModel.retrySegment(segToCancel)
        precondition(cancelModel.retryCandidate?.text == "取消后重识别", "isRetryingSegment guard must reset after cancellation")

        print("PASS: real two-second retry clip, candidate comparison, cancel, empty recognition, explicit adoption with stable record and timestamps, and discarded stale failure after source change")
    }
}

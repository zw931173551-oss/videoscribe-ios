import Foundation
import AVFoundation
import CoreMedia
import CryptoKit
import OSLog
import SherpaOnnxC
#if canImport(UIKit)
import UIKit
#endif

private let sherpaLog = Logger(subsystem: "com.videoscribe.private.local", category: "sherpa-speech")

private final class SenseVoiceCache: @unchecked Sendable {
    static let shared = SenseVoiceCache()

    private struct FileStamp: Equatable {
        let size: Int64
        let modified: Date?
        let inode: UInt64?

        static func read(at url: URL) -> FileStamp? {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let size = (attrs[.size] as? NSNumber)?.int64Value else { return nil }
            let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value
            return FileStamp(size: size, modified: attrs[.modificationDate] as? Date, inode: inode)
        }
    }

    private struct VerifiedRecord {
        let model: URL
        let tokens: URL
        let modelStamp: FileStamp
        let tokensStamp: FileStamp
        let expectedModelSHA256: String
        let expectedTokensSHA256: String
    }

    private let lock = NSLock()
    private var verifiedModels: [String: VerifiedRecord] = [:]
    private var cachedRecognizer: (key: String, generation: UInt64, recognizer: SafeSenseVoiceRecognizer)?
    private var generation: UInt64 = 0

    private init() {
        #if canImport(UIKit)
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.releaseRecognizer()
        }
        #endif
    }

    func releaseRecognizer() {
        lock.lock()
        generation &+= 1
        cachedRecognizer = nil
        lock.unlock()
    }

    func verifiedModel(
        model: URL,
        tokens: URL,
        expectedModelSHA256: String,
        expectedTokensSHA256: String,
        verify: (URL, URL) throws -> Void
    ) throws -> (model: URL, tokens: URL) {
        let resolvedModel = model.standardizedFileURL.resolvingSymlinksInPath()
        let resolvedTokens = tokens.standardizedFileURL.resolvingSymlinksInPath()
        let modelPath = resolvedModel.path
        let tokensPath = resolvedTokens.path
        let key = modelPath + "|" + tokensPath + "|" + expectedModelSHA256 + "|" + expectedTokensSHA256
        let mainBundlePath = Bundle.main.bundleURL.standardizedFileURL.resolvingSymlinksInPath().path
        let isBundledInMain = modelPath.hasPrefix(mainBundlePath + "/") && tokensPath.hasPrefix(mainBundlePath + "/")
        let bundleVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "0"
        let shortVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0"

        let preModelStamp = FileStamp.read(at: resolvedModel)
        let preTokensStamp = FileStamp.read(at: resolvedTokens)
        if let currentModelStamp = preModelStamp,
           let currentTokensStamp = preTokensStamp {
            lock.lock()
            let hit = verifiedModels[key]
            lock.unlock()
            if let hit,
               hit.modelStamp == currentModelStamp,
               hit.tokensStamp == currentTokensStamp,
               hit.expectedModelSHA256 == expectedModelSHA256,
               hit.expectedTokensSHA256 == expectedTokensSHA256 {
                return (hit.model, hit.tokens)
            }
            if isBundledInMain,
               Self.matchesPersistedStamp(
                   modelPath: modelPath,
                   tokensPath: tokensPath,
                   modelStamp: currentModelStamp,
                   tokensStamp: currentTokensStamp,
                   bundleVersion: bundleVersion,
                   shortVersion: shortVersion,
                   expectedModelSHA256: expectedModelSHA256,
                   expectedTokensSHA256: expectedTokensSHA256
               ) {
                lock.lock()
                verifiedModels[key] = VerifiedRecord(
                    model: model,
                    tokens: tokens,
                    modelStamp: currentModelStamp,
                    tokensStamp: currentTokensStamp,
                    expectedModelSHA256: expectedModelSHA256,
                    expectedTokensSHA256: expectedTokensSHA256
                )
                lock.unlock()
                return (model, tokens)
            }
        }
        try verify(model, tokens)
        if let preM = preModelStamp,
           let preT = preTokensStamp,
           let postM = FileStamp.read(at: resolvedModel),
           let postT = FileStamp.read(at: resolvedTokens) {
            guard preM == postM, preT == postT else {
                throw SherpaSpeechError.invalidModel
            }
            lock.lock()
            verifiedModels[key] = VerifiedRecord(
                model: model,
                tokens: tokens,
                modelStamp: postM,
                tokensStamp: postT,
                expectedModelSHA256: expectedModelSHA256,
                expectedTokensSHA256: expectedTokensSHA256
            )
            lock.unlock()
            if isBundledInMain {
                Self.persistStamp(
                    modelPath: modelPath,
                    tokensPath: tokensPath,
                    modelStamp: postM,
                    tokensStamp: postT,
                    bundleVersion: bundleVersion,
                    shortVersion: shortVersion,
                    expectedModelSHA256: expectedModelSHA256,
                    expectedTokensSHA256: expectedTokensSHA256
                )
            }
        }
        return (model, tokens)
    }

    private static let persistedStampKey = "v10.sensevoice.verifiedModelStamp"

    private static func matchesPersistedStamp(
        modelPath: String,
        tokensPath: String,
        modelStamp: FileStamp,
        tokensStamp: FileStamp,
        bundleVersion: String,
        shortVersion: String,
        expectedModelSHA256: String,
        expectedTokensSHA256: String
    ) -> Bool {
        guard let dict = UserDefaults.standard.dictionary(forKey: persistedStampKey),
              (dict["bundleVersion"] as? String) == bundleVersion,
              (dict["shortVersion"] as? String) == shortVersion,
              (dict["modelSHA256"] as? String) == expectedModelSHA256,
              (dict["tokensSHA256"] as? String) == expectedTokensSHA256,
              (dict["modelPath"] as? String) == modelPath,
              (dict["tokensPath"] as? String) == tokensPath,
              (dict["modelSize"] as? NSNumber)?.int64Value == modelStamp.size,
              (dict["tokensSize"] as? NSNumber)?.int64Value == tokensStamp.size,
              let storedModelInode = (dict["modelInode"] as? NSNumber)?.uint64Value,
              let storedTokensInode = (dict["tokensInode"] as? NSNumber)?.uint64Value,
              let actualModelInode = modelStamp.inode,
              let actualTokensInode = tokensStamp.inode,
              storedModelInode == actualModelInode,
              storedTokensInode == actualTokensInode,
              let mTime = dict["modelTime"] as? Double,
              let tTime = dict["tokensTime"] as? Double,
              let cmTime = modelStamp.modified?.timeIntervalSinceReferenceDate,
              let ctTime = tokensStamp.modified?.timeIntervalSinceReferenceDate else {
            return false
        }
        return abs(mTime - cmTime) < 0.001 && abs(tTime - ctTime) < 0.001
    }

    private static func persistStamp(
        modelPath: String,
        tokensPath: String,
        modelStamp: FileStamp,
        tokensStamp: FileStamp,
        bundleVersion: String,
        shortVersion: String,
        expectedModelSHA256: String,
        expectedTokensSHA256: String
    ) {
        guard let mTime = modelStamp.modified?.timeIntervalSinceReferenceDate,
              let tTime = tokensStamp.modified?.timeIntervalSinceReferenceDate,
              let mInode = modelStamp.inode,
              let tInode = tokensStamp.inode else { return }
        UserDefaults.standard.set([
            "bundleVersion": bundleVersion,
            "shortVersion": shortVersion,
            "modelSHA256": expectedModelSHA256,
            "tokensSHA256": expectedTokensSHA256,
            "modelPath": modelPath,
            "tokensPath": tokensPath,
            "modelSize": NSNumber(value: modelStamp.size),
            "tokensSize": NSNumber(value: tokensStamp.size),
            "modelInode": NSNumber(value: mInode),
            "tokensInode": NSNumber(value: tInode),
            "modelTime": mTime,
            "tokensTime": tTime
        ] as [String: Any], forKey: persistedStampKey)
    }

    func checkoutRecognizer(modelPath: String, tokensPath: String) throws -> (recognizer: SafeSenseVoiceRecognizer, generation: UInt64) {
        let key = modelPath + "|" + tokensPath
        lock.lock()
        let currentGen = generation
        if let cached = cachedRecognizer, cached.key == key, cached.generation == currentGen {
            cachedRecognizer = nil
            lock.unlock()
            return (cached.recognizer, currentGen)
        }
        lock.unlock()

        let created = try SafeSenseVoiceRecognizer(modelPath: modelPath, tokensPath: tokensPath)
        lock.lock()
        let genAfterCreate = generation
        lock.unlock()
        return (created, genAfterCreate)
    }

    func checkinRecognizer(_ recognizer: SafeSenseVoiceRecognizer, modelPath: String, tokensPath: String, generation checkoutGen: UInt64) {
        let key = modelPath + "|" + tokensPath
        lock.lock()
        if generation == checkoutGen && cachedRecognizer == nil {
            cachedRecognizer = (key, checkoutGen, recognizer)
        }
        lock.unlock()
    }
}

/// SenseVoice using sherpa-onnx, locally on CPU. No audio leaves the device.
/// The bundled model and runtime must be included in the application target.
struct SherpaSenseVoiceTranscriber: ProgressTranscribing {
    private let modelDirectory: URL?
    init(modelDirectory: URL? = nil) { self.modelDirectory = modelDirectory }

    func transcribe(fileURL: URL) async throws -> TranscriptResult {
        try await transcribe(fileURL: fileURL, progress: { _, _ in })
    }

    func transcribe(fileURL: URL, progress: @escaping @Sendable (Double, String) -> Void) async throws -> TranscriptResult {
        let modelDirectory = self.modelDirectory
        let work = Task.detached(priority: .userInitiated) {
            try await Self.recognize(fileURL: fileURL, modelDirectory: modelDirectory, progress: progress)
        }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    private static func recognize(fileURL: URL, modelDirectory: URL?, progress: @escaping @Sendable (Double, String) -> Void) async throws -> TranscriptResult {
        guard fileURL.isFileURL, FileManager.default.isReadableFile(atPath: fileURL.path) else {
            throw SherpaSpeechError.unreadable
        }
        let model = try verifiedModel(in: modelDirectory)
        try Task.checkCancellation()

        let asset = AVURLAsset(url: fileURL)
        let duration = CMTimeGetSeconds(try await asset.load(.duration))
        guard duration.isFinite, duration > 0 else { throw SherpaSpeechError.invalidDuration }
        guard duration <= 3600 else { throw SherpaSpeechError.tooLong }
        let allAudioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard !allAudioTracks.isEmpty else {
            throw SherpaSpeechError.noAudio
        }
        var enabledAudioTracks: [AVAssetTrack] = []
        for track in allAudioTracks {
            let isEn = (try? await track.load(.isEnabled)) ?? true
            let isPl = (try? await track.load(.isPlayable)) ?? true
            if isEn && isPl { enabledAudioTracks.append(track) }
        }
        let activeAudioTracks = enabledAudioTracks.isEmpty ? [allAudioTracks[0]] : enabledAudioTracks

        let checkout = try SenseVoiceCache.shared.checkoutRecognizer(modelPath: model.model.path, tokensPath: model.tokens.path)
        let recognizer = checkout.recognizer
        defer {
            SenseVoiceCache.shared.checkinRecognizer(recognizer, modelPath: model.model.path, tokensPath: model.tokens.path, generation: checkout.generation)
        }
        let reader = try AVAssetReader(asset: asset)
        let pcmSettings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let output: AVAssetReaderOutput
        if activeAudioTracks.count > 1 {
            let mixOutput = AVAssetReaderAudioMixOutput(audioTracks: activeAudioTracks, audioSettings: pcmSettings)
            mixOutput.alwaysCopiesSampleData = false
            output = mixOutput
        } else {
            let trackOutput = AVAssetReaderTrackOutput(track: activeAudioTracks[0], outputSettings: pcmSettings)
            trackOutput.alwaysCopiesSampleData = false
            output = trackOutput
        }
        guard reader.canAdd(output) else { throw reader.error ?? SherpaSpeechError.audioRead }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? SherpaSpeechError.audioRead }
        defer { if reader.status == .reading { reader.cancelReading() } }

        let sampleRate = 16_000
        // Give short dictation more context to keep phrases and amounts together.
        // Longer content retains the window verified against repeated speech and long media.
        let maxChunk = sampleRate * (duration <= 45 ? 15 : 10)
        // MOV edit lists may place audio after a silent introduction. AVAssetReader
        // can deliver that edit as zero PCM or start at the first media timestamp.
        var mediaStart = Double.infinity
        for track in activeAudioTracks {
            let tStart = try await track.load(.segments).first(where: { !$0.isEmpty })?.timeMapping.target.start.seconds ?? 0
            if tStart.isFinite {
                mediaStart = min(mediaStart, max(0, tStart))
            }
        }
        if !mediaStart.isFinite { mediaStart = 0 }
        let firstMediaFrame = Int((min(duration, max(0, mediaStart)) * Double(sampleRate)).rounded())
        var pending: [Float] = []
        pending.reserveCapacity(maxChunk + sampleRate)
        var pieces: [String] = []
        var segments: [TranscriptSegment] = []
        var chunkStart = 0
        var warnings: [String] = []
        var chunkCount = 0
        var samplesRead = 0
        var overlappedBoundaryCount = 0
        var carriedOverlap = 0
        var pendingOverlapBoundary = false
        var lastSegmentEnd = 0.0
        var firstEngineError: Error?

        @discardableResult
        func decode(_ samples: [Float], skipLeadingOverlap: Int = 0) throws -> Bool {
            try Task.checkCancellation()
            guard !samples.isEmpty else { return false }
            let rawStart = Double(chunkStart) / Double(sampleRate)
            let rawEnd = Double(chunkStart + samples.count) / Double(sampleRate)
            let baseStart = max(0, min(rawStart, duration))
            let end = min(duration, rawEnd)
            let start = min(end, max(baseStart, lastSegmentEnd))
            guard end > start else { return false }
            // Do not drop quiet but non-zero speech based on an arbitrary RMS
            // threshold. All-zero PCM needs no recognition.
            guard containsNonzeroAudio(samples) else { return false }
            if skipLeadingOverlap > 0, skipLeadingOverlap < samples.count,
               !containsNonzeroAudio(samples, from: skipLeadingOverlap) {
                return false
            }

            chunkCount += 1
            progress(min(0.99, end / duration), "正在识别第 \(chunkCount) 段")
            let started = ProcessInfo.processInfo.systemUptime
            let raw: String
            do { raw = try recognizer.decode(samples: samples, sampleRate: sampleRate) }
            catch is CancellationError { throw CancellationError() }
            catch {
                if firstEngineError == nil { firstEngineError = error }
                warnings.append("第 \(chunkCount) 段识别失败，可在全文页面单独重试。")
                lastSegmentEnd = max(lastSegmentEnd, end)
                segments.append(TranscriptSegment(start: start, end: end, text: ""))
                return true
            }
            let text = normalizeDecodedText(raw)
            sherpaLog.notice("Local segment complete; segment=\(chunkCount, privacy: .public), samples=\(samples.count, privacy: .public), characters=\(text.count, privacy: .public), elapsedSeconds=\(ProcessInfo.processInfo.systemUptime - started, privacy: .public)")
            if text.isEmpty {
                warnings.append("第 \(chunkCount) 段有声音但未识别出文字，可能是音乐或漏识，请对照原素材。")
                lastSegmentEnd = max(lastSegmentEnd, end)
                segments.append(TranscriptSegment(start: start, end: end, text: ""))
                return true
            } else {
                if pendingOverlapBoundary {
                    overlappedBoundaryCount += 1
                }
                pieces.append(text)
                lastSegmentEnd = max(lastSegmentEnd, end)
                segments.append(TranscriptSegment(start: start, end: end, text: text))
                return true
            }
        }

        while let sampleBuffer = output.copyNextSampleBuffer() {
            try autoreleasepool {
                try Task.checkCancellation()
                if CMSampleBufferGetNumSamples(sampleBuffer) == 0 { return }
                guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else {
                    throw reader.error ?? SherpaSpeechError.audioRead
                }
                let byteCount = CMBlockBufferGetDataLength(block)
                guard byteCount % MemoryLayout<Float>.size == 0 else { throw SherpaSpeechError.audioRead }
                let count = byteCount / MemoryLayout<Float>.size
                if count == 0 { return }
                guard count <= sampleRate * 60 else { throw SherpaSpeechError.audioRead }
                var frames = [Float](repeating: 0, count: count)
                let status = frames.withUnsafeMutableBytes { bytes in
                    CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: byteCount,
                                               destination: bytes.baseAddress!)
                }
                guard status == noErr else { throw SherpaSpeechError.audioRead }
                guard frames.allSatisfy(\.isFinite) else { throw SherpaSpeechError.audioRead }
                let timestamp = sampleBuffer.presentationTimeStamp.seconds
                let contiguousFrame = chunkStart + pending.count
                let frame = timestamp.isFinite && abs(timestamp) <= duration + 60
                    ? Int((timestamp * Double(sampleRate)).rounded()) : contiguousFrame
                let trimmed = max(0, min(count, firstMediaFrame - frame))
                guard trimmed < count else { return }
                let start = frame + trimmed
                if samplesRead == 0 {
                    chunkStart = max(0, start)
                } else if start - contiguousFrame > sampleRate / 50 {
                    // A discontinuity jumps forward on the movie timeline. Finish the
                    // old block so one editable segment cannot bridge that time gap.
                    if pending.count > carriedOverlap {
                        _ = try decode(pending, skipLeadingOverlap: pendingOverlapBoundary ? carriedOverlap : 0)
                    }
                    pending.removeAll(keepingCapacity: true)
                    carriedOverlap = 0
                    pendingOverlapBoundary = false
                    chunkStart = start
                }
                pending.append(contentsOf: frames.dropFirst(trimmed))
                samplesRead += count - trimmed
                while pending.count >= maxChunk {
                    let boundary = quietBoundary(in: pending, sampleRate: sampleRate, maxChunk: maxChunk)
                    let produced = try decode(Array(pending.prefix(boundary.samples)),
                                              skipLeadingOverlap: pendingOverlapBoundary ? carriedOverlap : 0)
                    // Repeat 0.5 seconds even at an apparently quiet boundary:
                    // very low-volume speech can otherwise resemble silence.
                    let overlap = min(sampleRate / 2, boundary.samples)
                    pending.removeFirst(boundary.samples - overlap)
                    chunkStart += boundary.samples - overlap
                    carriedOverlap = overlap
                    pendingOverlapBoundary = produced
                }
            }
        }
        if reader.status == .cancelled { throw CancellationError() }
        guard reader.status == .completed else { throw reader.error ?? SherpaSpeechError.audioRead }
        if pending.count > carriedOverlap {
            _ = try decode(pending, skipLeadingOverlap: pendingOverlapBoundary ? carriedOverlap : 0)
        }
        try Task.checkCancellation()
        guard samplesRead > 0 else { throw SherpaSpeechError.noAudio }
        let transcript = pieces.joined(separator: "\n")
        if transcript.isEmpty {
            if let firstEngineError { throw firstEngineError }
            throw SherpaSpeechError.noSpeech
        }
        if overlappedBoundaryCount > 0 {
            warnings.append("为减少分段处漏字，交界处可能有少量重复，请对照原素材。")
        }
        sherpaLog.notice("Local recognition complete; segments=\(chunkCount, privacy: .public), durationSeconds=\(duration, privacy: .public), characters=\(transcript.count, privacy: .public)")
        var result = TranscriptResult(transcript: transcript,
                                keyPoints: SystemSpeechTranscriber.extractSentences(transcript),
                                warnings: warnings)
        result.segments = segments
        progress(1, "识别完成")
        return result
    }

    fileprivate static func normalizeDecodedText(_ raw: String) -> String {
        raw.replacingOccurrences(of: #"<\|[^|]*\|>"#, with: "", options: .regularExpression)
            // Remove a redundant fraction unit only after a full decimal yuan expression.
            // Integer yuan-jiao amounts and words beginning with 角 remain intact.
            .replacingOccurrences(
                of: #"(?<![0-9.])([0-9]+\.[0-9]+\s*元)角(?=[，。！？；、,.!?;：:]|$)"#,
                with: "$1", options: .regularExpression
            )
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Prefer a quiet 100 ms window in the last two seconds. No audio is
    /// skipped; samples after the boundary begin the next segment.
    private static func quietBoundary(in samples: [Float], sampleRate: Int, maxChunk: Int) -> (samples: Int, isQuiet: Bool) {
        let window = sampleRate / 10
        let start = maxChunk - sampleRate * 2
        var bestStart = maxChunk
        var bestEnergy = Double.infinity
        for offset in stride(from: start, to: maxChunk - window + 1, by: window) {
            var energy = 0.0
            for value in samples[offset..<(offset + window)] { energy += Double(value) * Double(value) }
            energy /= Double(window)
            if energy < bestEnergy { bestEnergy = energy; bestStart = offset + window }
        }
        return bestEnergy < 0.0001 ? (bestStart, true) : (maxChunk, false)
    }

    private static func containsNonzeroAudio(_ samples: [Float], from startIndex: Int = 0) -> Bool {
        guard startIndex < samples.count else { return false }
        return samples[startIndex...].contains(where: { $0 != 0 })
    }

    static func releaseCachedRecognizer() {
        SenseVoiceCache.shared.releaseRecognizer()
    }

    private static func verifiedModel(in directory: URL?) throws -> (model: URL, tokens: URL) {
        let model = directory?.appendingPathComponent("model.int8.onnx") ?? Bundle.main.url(forResource: "model.int8", withExtension: "onnx", subdirectory: "Models")
        let tokens = directory?.appendingPathComponent("tokens.txt") ?? Bundle.main.url(forResource: "tokens", withExtension: "txt", subdirectory: "Models")
        let license = directory?.appendingPathComponent("MODEL_LICENSE") ?? Bundle.main.url(forResource: "MODEL_LICENSE", withExtension: nil, subdirectory: "Models")
        guard let model, let tokens, let license, FileManager.default.isReadableFile(atPath: license.path) else {
            throw SherpaSpeechError.missingModel
        }
        let expectedModelSHA256 = "c71f0ce00bec95b07744e116345e33d8cbbe08cef896382cf907bf4b51a2cd51"
        let expectedTokensSHA256 = "f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc"
        return try SenseVoiceCache.shared.verifiedModel(
            model: model,
            tokens: tokens,
            expectedModelSHA256: expectedModelSHA256,
            expectedTokensSHA256: expectedTokensSHA256
        ) { modelURL, tokensURL in
            try verify(modelURL, size: 239_233_841, sha256: expectedModelSHA256)
            try verify(tokensURL, size: 315_894, sha256: expectedTokensSHA256)
        }
    }

    private static func verify(_ url: URL, size: Int64, sha256: String) throws {
        guard let actualSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value,
              actualSize == size else { throw SherpaSpeechError.invalidModel }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hasher = SHA256()
        while let block = try file.read(upToCount: 1024 * 1024), !block.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: block)
        }
        let actual = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard actual == sha256 else { throw SherpaSpeechError.invalidModel }
    }
}

/// Own C strings for the entire recognizer lifetime. The upstream Swift helper
/// returns a pointer into a temporary NSString, which is not safe to store in a
/// C configuration struct across statements.
private final class StableCStrings {
    private var pointers: [UnsafeMutablePointer<CChar>] = []

    func copy(_ value: String) throws -> UnsafePointer<CChar> {
        guard let pointer = value.withCString({ strdup($0) }) else { throw SherpaSpeechError.memoryUnavailable }
        pointers.append(pointer)
        return UnsafePointer(pointer)
    }

    deinit { pointers.forEach { free($0) } }
}

/// Narrow API seam allows nil-return paths to be tested without intentionally
/// crashing the actual native runtime or processing a user's audio.
private struct NativeSpeechAPI {
    var createRecognizer: (UnsafePointer<SherpaOnnxOfflineRecognizerConfig>) -> OpaquePointer?
    var destroyRecognizer: (OpaquePointer) -> Void
    var createStream: (OpaquePointer) -> OpaquePointer?
    var destroyStream: (OpaquePointer) -> Void
    var accept: (OpaquePointer, Int32, UnsafePointer<Float>, Int32) -> Void
    var decode: (OpaquePointer, OpaquePointer) -> Void
    var result: (OpaquePointer) -> UnsafePointer<SherpaOnnxOfflineRecognizerResult>?
    var destroyResult: (UnsafePointer<SherpaOnnxOfflineRecognizerResult>) -> Void

    static let live = NativeSpeechAPI(
        createRecognizer: { SherpaOnnxCreateOfflineRecognizer($0) },
        destroyRecognizer: { SherpaOnnxDestroyOfflineRecognizer($0) },
        createStream: { SherpaOnnxCreateOfflineStream($0) },
        destroyStream: { SherpaOnnxDestroyOfflineStream($0) },
        accept: { SherpaOnnxAcceptWaveformOffline($0, $1, $2, $3) },
        decode: { SherpaOnnxDecodeOfflineStream($0, $1) },
        result: { SherpaOnnxGetOfflineStreamResult($0) },
        destroyResult: { SherpaOnnxDestroyOfflineRecognizerResult($0) }
    )
}

/// Uses the documented sherpa C API directly and converts nil handles/results
/// into errors instead of invoking the upstream Swift wrapper's fatalError.
private final class SafeSenseVoiceRecognizer {
    private let handle: OpaquePointer
    private let strings: StableCStrings
    private let api: NativeSpeechAPI

    init(modelPath: String, tokensPath: String, api: NativeSpeechAPI = .live) throws {
        let owned = StableCStrings()
        var config = SherpaOnnxOfflineRecognizerConfig()
        config.feat_config.sample_rate = 16_000
        config.feat_config.feature_dim = 80
        config.model_config.sense_voice.model = try owned.copy(modelPath)
        config.model_config.sense_voice.language = try owned.copy("zh")
        config.model_config.sense_voice.use_itn = 1
        config.model_config.tokens = try owned.copy(tokensPath)
        config.model_config.provider = try owned.copy("cpu")
        config.model_config.modeling_unit = try owned.copy("cjkchar")
        config.model_config.num_threads = Int32(max(1, min(4, ProcessInfo.processInfo.activeProcessorCount)))
        config.model_config.debug = 0
        config.decoding_method = try owned.copy("greedy_search")
        config.max_active_paths = 4
        guard let recognizer = withUnsafePointer(to: &config, { api.createRecognizer($0) }) else {
            throw SherpaSpeechError.initializationFailed
        }
        self.handle = recognizer
        self.strings = owned
        self.api = api
    }

    deinit { api.destroyRecognizer(handle) }

    func decode(samples: [Float], sampleRate: Int) throws -> String {
        guard sampleRate > 0, sampleRate <= Int(Int32.max), !samples.isEmpty,
              samples.count <= Int(Int32.max), let stream = api.createStream(handle) else {
            throw SherpaSpeechError.streamFailed
        }
        defer { api.destroyStream(stream) }
        samples.withUnsafeBufferPointer { buffer in
            if let base = buffer.baseAddress { api.accept(stream, Int32(sampleRate), base, Int32(buffer.count)) }
        }
        api.decode(handle, stream)
        guard let result = api.result(stream) else { throw SherpaSpeechError.resultFailed }
        defer { api.destroyResult(result) }
        guard let text = result.pointee.text, let value = String(validatingUTF8: text) else {
            throw SherpaSpeechError.resultFailed
        }
        return value
    }
}

private enum SherpaSpeechError: LocalizedError {
    case unreadable, missingModel, invalidModel, invalidDuration, tooLong, noAudio, audioRead, noSpeech
    case initializationFailed, streamFailed, resultFailed, memoryUnavailable
    var errorDescription: String? {
        switch self {
        case .unreadable: return "无法读取视频，请重新选择。"
        case .missingModel: return "本机语音模型未安装完整，请重新安装该应用。"
        case .invalidModel: return "本机语音模型校验失败，请重新安装该应用。"
        case .invalidDuration: return "无法读取视频时长，请换一个视频。"
        case .tooLong: return "视频超过 60 分钟，请先拆分后处理。"
        case .noAudio: return "视频没有可读取的音轨。"
        case .audioRead: return "音频读取或转换失败，没有生成完整文案。"
        case .noSpeech: return "未识别到清晰的口播语音，请检查视频音轨。"
        case .initializationFailed: return "本机语音引擎初始化失败，请重启应用后重试。"
        case .streamFailed, .resultFailed: return "本机语音识别未能完成，请重试或将视频分段。"
        case .memoryUnavailable: return "手机内存不足，无法启动语音识别。"
        }
    }
}

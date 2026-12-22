import Foundation
import AVFoundation
import Speech
import OSLog

private let speechLog = Logger(subsystem: "com.videoscribe.private.local", category: "on-device-speech")

/// Extracts audio and recognizes it on this device only. The application must
/// supply NSSpeechRecognitionUsageDescription in its Info.plist.
final class SystemSpeechTranscriber: OnDeviceTranscribing {
    private let locale = Locale(identifier: "zh-CN")
    private let segmentSeconds: Double = 50
    private let maxDurationSeconds: Double = 60 * 60

    func transcribe(fileURL: URL) async throws -> TranscriptResult {
        guard fileURL.isFileURL, FileManager.default.isReadableFile(atPath: fileURL.path) else {
            throw LocalSpeechError.unreadableFile
        }
        guard await Self.requestSpeechAuthorization() == .authorized else {
            throw LocalSpeechError.permissionDenied
        }
        guard let recognizer = SFSpeechRecognizer(locale: locale),
              recognizer.supportsOnDeviceRecognition else {
            throw LocalSpeechError.onDeviceUnavailable
        }
        guard recognizer.isAvailable else { throw LocalSpeechError.recognizerUnavailable }

        let asset = AVURLAsset(url: fileURL)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw LocalSpeechError.noAudio }
        let duration = try await asset.load(.duration)
        let seconds = CMTimeGetSeconds(duration)
        guard seconds.isFinite, seconds > 0 else { throw LocalSpeechError.invalidDuration }
        guard seconds <= maxDurationSeconds else { throw LocalSpeechError.tooLong }
        let plannedSegments = Int(ceil(seconds / segmentSeconds))
        speechLog.notice("Recognition started; durationSeconds=\(seconds, privacy: .public), segments=\(plannedSegments, privacy: .public)")

        // These are unique app-private scratch files; the original is never
        // modified. We do not delete input media or existing user tasks.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("video-scribe-speech-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // This directory is created solely for this invocation; it never
        // contains the input video or another task's data.
        defer { try? FileManager.default.removeItem(at: directory) }
        var audioStart = Double.infinity
        var audioEnd: Double = 0
        for track in tracks {
            let isEn = (try? await track.load(.isEnabled)) ?? true
            let isPl = (try? await track.load(.isPlayable)) ?? true
            guard isEn && isPl else { continue }
            let tr = try await track.load(.timeRange)
            let s = CMTimeGetSeconds(tr.start)
            let e = CMTimeGetSeconds(tr.end)
            if s.isFinite && e.isFinite && e > s {
                audioStart = min(audioStart, max(0, s))
                audioEnd = max(audioEnd, min(seconds, e))
            }
        }
        let clippedStart = audioStart.isFinite ? max(0, min(seconds, audioStart)) : 0
        let clippedEnd = audioEnd > 0 ? min(seconds, audioEnd) : seconds
        guard clippedEnd - clippedStart >= 0.05 else { throw LocalSpeechError.noAudio }

        var collected = TranscriptAccumulator()
        var position: Double = clippedStart
        var index = 0
        while position < clippedEnd {
            try Task.checkCancellation()
            let remaining = clippedEnd - position
            if remaining < 0.05 {
                if index == 0 { throw LocalSpeechError.invalidDuration }
                break
            }
            let length = remaining <= segmentSeconds + 0.5 ? remaining : segmentSeconds
            let audioURL = directory.appendingPathComponent("audio-\(index).m4a")
            let recognized: RecognizedChunk = try await {
                defer { try? FileManager.default.removeItem(at: audioURL) }
                try await Self.exportAudio(asset: asset, start: position, duration: length, to: audioURL)
                try Task.checkCancellation()
                if Self.isSilentAudio(audioURL) {
                    return RecognizedChunk(text: "", lastRecognizedEnd: nil)
                }
                do {
                    return try await Self.recognize(audioURL, with: recognizer,
                                                    segmentNumber: index + 1, segmentDuration: length)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if !Task.isCancelled && Self.isNoSpeechError(error) {
                        return RecognizedChunk(text: "", lastRecognizedEnd: nil)
                    }
                    throw error
                }
            }()
            try Task.checkCancellation()
            collected.append(recognized, segmentStart: position, segmentDuration: length, segmentNumber: index + 1)
            position += length
            index += 1
        }
        try Task.checkCancellation()
        let transcript = collected.transcript
        guard !transcript.isEmpty else { throw LocalSpeechError.noSpeech }
        var result = TranscriptResult(transcript: transcript,
                                      keyPoints: Self.extractSentences(transcript),
                                      warnings: collected.warnings)
        result.segments = collected.segments
        return result
    }

    private static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        let status = SFSpeechRecognizer.authorizationStatus()
        guard status == .notDetermined else { return status }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
    }

    private final class ExportSessionBox: @unchecked Sendable {
        let session: AVAssetExportSession
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?
        private var done = false

        init(_ session: AVAssetExportSession) { self.session = session }

        func start(_ cont: CheckedContinuation<Void, Error>) {
            lock.lock()
            if done {
                lock.unlock()
                cont.resume(throwing: CancellationError())
                return
            }
            continuation = cont
            lock.unlock()
            session.exportAsynchronously { [weak self] in
                guard let self else { return }
                let outcome: Result<Void, Error>
                switch self.session.status {
                case .completed:
                    outcome = .success(())
                case .cancelled:
                    outcome = .failure(CancellationError())
                default:
                    outcome = .failure(self.session.error ?? LocalSpeechError.exportFailed)
                }
                self.complete(outcome)
            }
        }

        func cancel() {
            lock.lock()
            let wasDone = done
            done = true
            let saved = continuation
            continuation = nil
            lock.unlock()
            if !wasDone {
                session.cancelExport()
                saved?.resume(throwing: CancellationError())
            }
        }

        private func complete(_ result: Result<Void, Error>) {
            lock.lock()
            guard !done else { lock.unlock(); return }
            done = true
            let saved = continuation
            continuation = nil
            lock.unlock()
            saved?.resume(with: result)
        }
    }

    private static func exportAudio(asset: AVAsset, start: Double, duration: Double, to output: URL) async throws {
        let cmStart = CMTime(seconds: max(0, start), preferredTimescale: 600)
        let cmDuration = CMTime(seconds: duration, preferredTimescale: 600)
        guard cmDuration.value > 0, cmDuration.isValid else { throw LocalSpeechError.invalidDuration }
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw LocalSpeechError.exportFailed
        }
        exporter.outputURL = output
        exporter.outputFileType = .m4a
        exporter.timeRange = CMTimeRange(start: cmStart, duration: cmDuration)
        let box = ExportSessionBox(exporter)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    box.cancel()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                box.start(continuation)
            }
        } onCancel: {
            box.cancel()
        }
    }

    private static func isSilentAudio(_ url: URL) -> Bool {
        guard let audio = try? AVAudioFile(forReading: url) else { return false }
        let frameCount = audio.length
        guard frameCount > 0 else { return true }
        let chunkFrames: AVAudioFrameCount = 8192
        guard let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: chunkFrames) else {
            return false
        }
        let channels = Int(audio.processingFormat.channelCount)
        do {
            while audio.framePosition < frameCount {
                buffer.frameLength = 0
                try audio.read(into: buffer)
                guard buffer.frameLength > 0, let ptr = buffer.floatChannelData else { break }
                let n = Int(buffer.frameLength)
                for ch in 0..<channels {
                    let samples = ptr[ch]
                    for i in 0..<n where abs(samples[i]) > 1e-5 {
                        return false
                    }
                }
            }
            return true
        } catch {
            return false
        }
    }

    private static func isNoSpeechError(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == "kAFAssistantErrorDomain" && [1110, 203].contains(ns.code) {
            return true
        }
        let desc = ns.localizedDescription.lowercased()
        return desc.contains("no speech") || desc.contains("未检测到语音") || desc.contains("未识别到")
    }

    private static func recognize(_ audioURL: URL, with recognizer: SFSpeechRecognizer,
                                  segmentNumber: Int, segmentDuration: Double) async throws -> RecognizedChunk {
        guard recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else {
            throw LocalSpeechError.onDeviceUnavailable
        }
        let request = SFSpeechURLRecognitionRequest(url: audioURL)
        // Apple honors this flag only if supportsOnDeviceRecognition is true.
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        let gate = RecognitionGate()
        let startedAt = ProcessInfo.processInfo.systemUptime
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RecognizedChunk, Error>) in
                gate.install(continuation)
                if Task.isCancelled { gate.cancel(); return }
                let timeout = Task.detached {
                    do { try await Task.sleep(nanoseconds: 180_000_000_000) }
                    catch { return }
                    gate.timeout()
                }
                gate.attachTimeout(timeout)
                let task = recognizer.recognitionTask(with: request) { result, error in
                    if let error {
                        gate.finish(.failure(error))
                    } else if let result, result.isFinal {
                        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
                        let last = result.bestTranscription.segments.last
                        let lastRecognizedEnd = last.map { $0.timestamp + $0.duration }
                        let characterCount = result.bestTranscription.formattedString.count
                        speechLog.notice("Recognition segment complete; segment=\(segmentNumber, privacy: .public), durationSeconds=\(segmentDuration, privacy: .public), characters=\(characterCount, privacy: .public), lastRecognizedEndSeconds=\(lastRecognizedEnd ?? -1, privacy: .public), elapsedSeconds=\(elapsed, privacy: .public)")
                        gate.finish(.success(RecognizedChunk(text: result.bestTranscription.formattedString,
                                                             lastRecognizedEnd: lastRecognizedEnd)))
                    }
                }
                gate.attach(task)
            }
        } onCancel: {
            gate.cancel()
        }
    }

    /// Extract representative original sentences; this is not AI rewriting.
    static func extractSentences(_ text: String) -> [String] {
        ExtractiveHighlights.select(from: text)
    }
}

/// Deterministic extractive scoring of original sentences. It does not rewrite
/// or claim to understand the source, and never changes the full transcript.
private enum ExtractiveHighlights {
    private struct Sentence {
        let text: String
        let index: Int
        let normalized: String
        let terms: Set<String>
        let digits: String
        let negations: [Int]
    }

    private static let stopTerms: Set<String> = [
        "这个", "那个", "一个", "一种", "我们", "你们", "他们", "这些", "那些", "就是", "然后",
        "所以", "因为", "这样", "其实", "现在", "什么", "可以", "没有", "的话", "一定",
        "大家", "今天", "这里", "那里", "以及", "而且", "进行", "时候", "对于", "自己", "如果"
    ]
    private static let importanceCues = ["重点", "关键", "核心", "方法", "步骤", "注意", "必须", "需要", "原因", "结果", "建议", "总结", "成本", "风险", "首先", "其次", "最后"]
    private static let fillerCues = ["点赞关注", "关注我这个账号", "下期再见", "感谢观看", "今天的分享就到这里"]
    private static let negationCues = ["不", "没", "无", "禁", "勿", "别", "非"]

    static func select(from text: String, limit: Int = 5) -> [String] {
        guard limit > 0 else { return [] }
        let candidates = sentences(from: text)
        guard !candidates.isEmpty else { return [] }
        var frequency: [String: Int] = [:]
        for sentence in candidates {
            for term in sentence.terms { frequency[term, default: 0] += 1 }
        }
        func relevance(_ sentence: Sentence) -> Double {
            let weight = sentence.terms.sorted().reduce(0.0) { $0 + log1p(Double(frequency[$1] ?? 0)) }
            let length = max(sentence.terms.count, 1)
            let sizeBonus = min(1.0, Double(sentence.normalized.count) / 12.0)
            var score = max(weight, 0.2) / sqrt(Double(length)) * sizeBonus
            if importanceCues.contains(where: sentence.text.contains) { score *= 1.35 }
            if sentence.text.contains(where: { $0.isNumber }) { score *= 1.12 }
            if fillerCues.contains(where: sentence.text.contains) || sentence.normalized == "大家好" || sentence.normalized == "记得关注" { score *= 0.4 }
            return score
        }
        var remaining = candidates
        var picked: [Sentence] = []
        while picked.count < limit && !remaining.isEmpty {
            var bestIndex: Int?
            var bestScore = -Double.infinity
            for (index, candidate) in remaining.enumerated() {
                if picked.contains(where: { nearDuplicate($0, candidate) }) { continue }
                let redundancy = picked.map { similarity($0, candidate) }.max() ?? 0
                let adjusted = relevance(candidate) * (1 - 0.55 * redundancy)
                if adjusted > bestScore { bestScore = adjusted; bestIndex = index }
            }
            guard let index = bestIndex else { break }
            picked.append(remaining.remove(at: index))
        }
        return picked.sorted { $0.index < $1.index }.map(\.text)
    }

    private static func sentences(from text: String) -> [Sentence] {
        var originals: [String] = []
        var current = ""
        for character in text {
            current.append(character)
            if "。！？!?；;\n".contains(character) {
                let value = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { originals.append(value) }
                current = ""
            }
        }
        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { originals.append(tail) }
        var seen = Set<String>()
        var result: [Sentence] = []
        for (index, original) in originals.enumerated() {
            let normalized = String(original.lowercased().filter { $0.isLetter || $0.isNumber })
            guard !normalized.isEmpty, seen.insert(normalized).inserted else { continue }
            let chars = Array(normalized)
            var terms = Set<String>()
            if chars.count == 1 { terms.insert(String(chars[0])) }
            if chars.count >= 2 {
                for index in 0..<(chars.count - 1) {
                    let term = String(chars[index...index + 1])
                    if !stopTerms.contains(term) { terms.insert(term) }
                }
            }
            let digits = String(normalized.filter(\.isNumber))
            let negations = negationCues.map { cue in normalized.components(separatedBy: cue).count - 1 }
            result.append(Sentence(text: original, index: index, normalized: normalized, terms: terms,
                                   digits: digits, negations: negations))
        }
        return result
    }

    private static func similarity(_ left: Sentence, _ right: Sentence) -> Double {
        guard !left.terms.isEmpty, !right.terms.isEmpty else { return 0 }
        return 2 * Double(left.terms.intersection(right.terms).count) / Double(left.terms.count + right.terms.count)
    }

    private static func nearDuplicate(_ left: Sentence, _ right: Sentence) -> Bool {
        // Only suppress an exact fragment plus short filler. Small changes in
        // conditions, numbers or negation may reverse the meaning.
        guard left.digits == right.digits, left.negations == right.negations else { return false }
        let shorter = left.normalized.count <= right.normalized.count ? left.normalized : right.normalized
        let longer = left.normalized.count <= right.normalized.count ? right.normalized : left.normalized
        guard shorter.count >= 8, longer.count - shorter.count <= 3 else { return false }
        let fillers: Set<String> = ["啊", "呢", "吧", "呀", "所以", "然后", "这个", "那个", "就是"]
        if longer.hasPrefix(shorter) { return fillers.contains(String(longer.dropFirst(shorter.count))) }
        if longer.hasSuffix(shorter) { return fillers.contains(String(longer.dropLast(shorter.count))) }
        return false
    }
}

/// Speech callbacks may fire more than once and cancellation may race them.
private struct RecognizedChunk {
    let text: String
    let lastRecognizedEnd: Double?
}

/// Aggregate text without hiding segments the engine could not identify.
private struct TranscriptAccumulator {
    private var pieces: [String] = []
    private(set) var segments: [TranscriptSegment] = []
    private(set) var warnings: [String] = []
    var transcript: String { pieces.joined(separator: "\n") }

    mutating func append(_ chunk: RecognizedChunk, segmentStart: Double, segmentDuration: Double, segmentNumber: Int) {
        let end = max(segmentStart, segmentStart + segmentDuration)
        let cleaned = chunk.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty {
            warnings.append("第 \(segmentNumber) 段没有识别到语音，可能是静音或漏识，请对照原视频。")
            segments.append(TranscriptSegment(start: segmentStart, end: end, text: ""))
            return
        }
        pieces.append(cleaned)
        segments.append(TranscriptSegment(start: segmentStart, end: end, text: cleaned))
        if let recognizedEnd = chunk.lastRecognizedEnd, recognizedEnd.isFinite, recognizedEnd >= 0 {
            if segmentDuration - recognizedEnd > 8 {
                warnings.append("第 \(segmentNumber) 段末尾一部分未识别到语音，可能是静音或漏识，请对照原视频。")
            }
        } else {
            warnings.append("第 \(segmentNumber) 段的语音时间信息不完整，请对照原视频。")
        }
    }
}

private final class RecognitionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<RecognizedChunk, Error>?
    private var task: SFSpeechRecognitionTask?
    private var timeoutTask: Task<Void, Never>?
    private var done = false

    func install(_ value: CheckedContinuation<RecognizedChunk, Error>) {
        lock.lock()
        if done {
            lock.unlock()
            value.resume(throwing: CancellationError())
        } else {
            continuation = value
            lock.unlock()
        }
    }

    func attach(_ value: SFSpeechRecognitionTask) {
        lock.lock()
        if done {
            lock.unlock()
            value.cancel()
        } else {
            task = value
            lock.unlock()
        }
    }

    func attachTimeout(_ value: Task<Void, Never>) {
        lock.lock()
        if done {
            lock.unlock()
            value.cancel()
        } else {
            timeoutTask = value
            lock.unlock()
        }
    }

    func finish(_ result: Result<RecognizedChunk, Error>) {
        complete(result, cancelRecognition: false)
    }

    func timeout() {
        complete(.failure(LocalSpeechError.recognitionTimedOut), cancelRecognition: true)
    }

    func cancel() {
        complete(.failure(CancellationError()), cancelRecognition: true)
    }

    private func complete(_ result: Result<RecognizedChunk, Error>, cancelRecognition: Bool) {
        lock.lock()
        guard !done else { lock.unlock(); return }
        done = true
        let saved = continuation
        let running = task
        let timer = timeoutTask
        continuation = nil
        task = nil
        timeoutTask = nil
        lock.unlock()
        timer?.cancel()
        if cancelRecognition { running?.cancel() }
        saved?.resume(with: result)
    }
}

enum LocalSpeechError: LocalizedError {
    case unreadableFile, permissionDenied, onDeviceUnavailable, recognizerUnavailable
    case noAudio, invalidDuration, tooLong, exportFailed, noSpeech, recognitionTimedOut

    var errorDescription: String? {
        switch self {
        case .unreadableFile: return "无法读取视频，请重新选择。"
        case .permissionDenied: return "请在 iPhone 设置中允许此 App 使用语音识别。"
        case .onDeviceUnavailable: return "这台手机当前无法使用中文本机语音识别，本次不会上传音频。"
        case .recognizerUnavailable: return "手机上的语音识别暂时不可用，请稍后再试。"
        case .noAudio: return "视频没有可用音轨，暂时无法识别口播。"
        case .invalidDuration: return "无法读取视频时长，请换一个文件重试。"
        case .tooLong: return "视频超过 60 分钟，请先拆分后再提取。"
        case .exportFailed: return "无法从视频提取音频，请检查文件格式或剩余空间。"
        case .noSpeech: return "未识别到清晰语音，请检查音轨。"
        case .recognitionTimedOut: return "手机本地语音识别等待过久，已停止；请重试或将视频分短后处理。"
        }
    }
}

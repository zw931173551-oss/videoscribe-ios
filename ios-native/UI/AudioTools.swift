import AVFoundation
import CryptoKit
import Foundation
import SherpaOnnxC
#if os(iOS)
import UIKit
#endif

private enum AudioToolFailure: LocalizedError {
    case missingAudio, unreadable, invalidOutput, missingModel, corruptModel, separation, protectedOutput, space
    var errorDescription: String? {
        switch self {
        case .missingAudio: return "素材没有音轨。请选择带声音的视频或音频。"
        case .unreadable: return "无法读取这份素材，请先将文件下载到本机。"
        case .invalidOutput: return "音频导出不完整，请检查可用空间后重试。"
        case .missingModel: return "音轨分离模型缺失，请重新安装完整应用。"
        case .corruptModel: return "音轨分离模型损坏，请重新安装完整应用。"
        case .separation: return "当前音频未能完成分离，请换一段素材重试。"
        case .protectedOutput: return "目标位置已有文件，请另存为新文件。"
        case .space: return "可用空间不足，请清理空间后重试。"
        }
    }
}

private actor SeparationGate {
    static let shared = SeparationGate()
    private var locked = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    private var cancelledIDs: Set<UUID> = []

    func acquire() async throws {
        try Task.checkCancellation()
        if !locked {
            locked = true
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled || cancelledIDs.remove(id) != nil {
                    continuation.resume(throwing: CancellationError())
                } else if !locked {
                    locked = true
                    continuation.resume()
                } else {
                    waiters.append((id, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            let entry = waiters.remove(at: index)
            entry.continuation.resume(throwing: CancellationError())
        } else {
            cancelledIDs.insert(id)
        }
    }

    func release() {
        if let next = waiters.first {
            waiters.removeFirst()
            next.continuation.resume()
        } else {
            locked = false
        }
    }
}

#if os(iOS)
@MainActor
private final class AudioKeepAlive {
    private static var activeCount = 0
    private var taskID: UIBackgroundTaskIdentifier = .invalid
    private var ended = false

    static func begin(name: String) -> AudioKeepAlive {
        AudioKeepAlive(name: name)
    }

    private init(name: String) {
        Self.activeCount += 1
        UIApplication.shared.isIdleTimerDisabled = true
        taskID = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            Task { @MainActor in self?.end() }
        }
    }

    func end() {
        guard !ended else { return }
        ended = true
        if Self.activeCount > 0 {
            Self.activeCount -= 1
            if Self.activeCount == 0 {
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
        if taskID != .invalid {
            UIApplication.shared.endBackgroundTask(taskID)
            taskID = .invalid
        }
    }
}
#endif

private final class ModelHashCache: @unchecked Sendable {
    static let shared = ModelHashCache()
    private struct Key: Hashable {
        let path: String
        let sha256: String
    }
    struct Stamp: Equatable {
        let size: UInt64
        let modified: Date?
        let inode: UInt64
    }
    private let lock = NSLock()
    private var verified: [Key: Stamp] = [:]

    func currentStamp(for file: URL) -> Stamp? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.standardizedFileURL.path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value,
              let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value else {
            return nil
        }
        return Stamp(size: size, modified: attrs[.modificationDate] as? Date, inode: inode)
    }

    func isVerified(_ file: URL, sha256: String, stamp: Stamp) -> Bool {
        let key = Key(path: file.standardizedFileURL.path, sha256: sha256)
        lock.lock()
        defer { lock.unlock() }
        return verified[key] == stamp
    }

    func record(_ file: URL, sha256: String, stamp: Stamp) {
        let key = Key(path: file.standardizedFileURL.path, sha256: sha256)
        lock.lock()
        verified[key] = stamp
        lock.unlock()
    }
}

enum AudioExportFormat: String, CaseIterable, Identifiable {
    case m4a = "M4A（小体积）"
    case wav = "WAV（无损）"

    var id: String { rawValue }
    var fileExtension: String {
        switch self {
        case .m4a: return "m4a"
        case .wav: return "wav"
        }
    }
}

enum VideoAudioProcessor {
    private static let apacFormatID: FourCharCode = 0x61706163

    static func original(
        _ source: URL,
        to target: URL,
        format: AudioExportFormat = .m4a,
        progress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws {
        _ = try await prepareMix(source, to: target, pcm: false, outputFormat: format, progress: progress)
    }

    @discardableResult
    private static func prepareMix(
        _ source: URL,
        to target: URL,
        pcm: Bool,
        outputFormat: AudioExportFormat = .m4a,
        reserveBytes: UInt64 = 0,
        progress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> Double {
        guard !FileManager.default.fileExists(atPath: target.path) else { throw AudioToolFailure.protectedOutput }
        try Task.checkCancellation()
        guard source.isFileURL, FileManager.default.isReadableFile(atPath: source.path) else { throw AudioToolFailure.unreadable }
        let asset = AVURLAsset(url: source)
        let tracks = try await selectAudioTracks(from: asset)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw AudioToolFailure.unreadable }
        // AVAssetExportPresetAppleM4A can truncate the end of a movie when its sound
        // stops early. Keep the movie timeline, including any gap before or after audio.
        let descriptions = try await tracks[0].load(.formatDescriptions)
        let format = descriptions.first.flatMap(CMAudioFormatDescriptionGetStreamBasicDescription)
        let channels = tracks.count == 1 && format?.pointee.mChannelsPerFrame == 1 ? 1 : 2
        let rate = format?.pointee.mSampleRate ?? 44_100
        let outputRate = [44_100.0, 48_000.0].contains(rate) ? rate : 44_100

        let mixBytes: UInt64
        if pcm {
            mixBytes = UInt64(ceil(duration * outputRate * Double(channels) * 4))
        } else if outputFormat == .wav {
            mixBytes = UInt64(ceil(duration * outputRate * Double(channels) * 2))
        } else {
            mixBytes = UInt64(ceil(duration * 24_000))
        }
        let bufferBytes: UInt64 = (pcm || outputFormat == .wav) ? 20 * 1024 * 1024 : 8 * 1024 * 1024
        try requireFreeSpace(at: target.deletingLastPathComponent(), needed: mixBytes + reserveBytes + bufferBytes)

        do {
            try renderMix(
                asset: asset,
                tracks: tracks,
                target: target,
                channels: channels,
                rate: outputRate,
                duration: duration,
                pcm: pcm,
                outputFormat: outputFormat,
                progress: progress
            )
            try Task.checkCancellation()
            try validate(target)
            return duration
        } catch {
            try? FileManager.default.removeItem(at: target)
            throw error
        }
    }

    private static func selectAudioTracks(from asset: AVAsset) async throws -> [AVAssetTrack] {
        let allTracks = try await asset.loadTracks(withMediaType: .audio)
        guard !allTracks.isEmpty else { throw AudioToolFailure.missingAudio }

        struct TrackCandidate {
            let track: AVAssetTrack
            let index: Int
            let language: String?
            let subTypes: Set<FourCharCode>
            let maxChannels: Int
            let isAPAC: Bool
        }

        var enabled: [TrackCandidate] = []
        var hasUnplayableEnabled = false
        for (index, track) in allTracks.enumerated() {
            guard try await track.load(.isEnabled) else { continue }
            guard try await track.load(.isPlayable) else {
                hasUnplayableEnabled = true
                continue
            }
            let descriptions = (try? await track.load(.formatDescriptions)) ?? []
            var subTypes = Set<FourCharCode>()
            var maxChannels = 0
            var isAPAC = false
            for desc in descriptions {
                let subType = CMFormatDescriptionGetMediaSubType(desc)
                subTypes.insert(subType)
                if subType == apacFormatID { isAPAC = true }
                if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc) {
                    maxChannels = max(maxChannels, Int(asbd.pointee.mChannelsPerFrame))
                    if asbd.pointee.mFormatID == apacFormatID { isAPAC = true }
                }
            }
            let extLang = try? await track.load(.extendedLanguageTag)
            let shortLang = try? await track.load(.languageCode)
            let lang = extLang ?? shortLang
            enabled.append(TrackCandidate(
                track: track,
                index: index,
                language: lang?.lowercased(),
                subTypes: subTypes,
                maxChannels: maxChannels,
                isAPAC: isAPAC
            ))
        }

        guard !enabled.isEmpty else {
            throw hasUnplayableEnabled ? AudioToolFailure.unreadable : AudioToolFailure.missingAudio
        }
        if enabled.count == 1 { return [enabled[0].track] }

        let audibleGroup = try? await asset.loadMediaSelectionGroup(for: .audible)
        let preferredSelection = try? await asset.load(.preferredMediaSelection)
        let preferredOption = audibleGroup.flatMap { preferredSelection?.selectedMediaOption(in: $0) }
        let preferredLanguage = (preferredOption?.locale as NSLocale?)?.languageCode.lowercased()
        let preferredSubTypes = Set(preferredOption?.mediaSubTypes.map { FourCharCode($0.uint32Value) } ?? [])

        func candidateScore(_ candidate: TrackCandidate) -> Int {
            var score = 0
            if let preferredLanguage, let candidateLanguage = candidate.language,
               candidateLanguage == preferredLanguage || candidateLanguage.hasPrefix(preferredLanguage + "-") {
                score += 4
            }
            if !preferredSubTypes.isEmpty && !candidate.subTypes.isDisjoint(with: preferredSubTypes) {
                score += 2
            }
            if !candidate.isAPAC && candidate.maxChannels <= 2 {
                score += 2
            }
            return score
        }

        var selected = enabled
        let trackGroups = (try? await asset.load(.trackGroups)) ?? []
        for group in trackGroups {
            let groupIDs = Set(group.trackIDs.map(\.int32Value))
            let members = selected.filter { groupIDs.contains(Int32($0.track.trackID)) }
            guard members.count > 1 else { continue }
            let winner = members.max { lhs, rhs in
                let leftScore = candidateScore(lhs)
                let rightScore = candidateScore(rhs)
                if leftScore != rightScore { return leftScore < rightScore }
                return lhs.index > rhs.index
            }
            if let winner {
                selected.removeAll { groupIDs.contains(Int32($0.track.trackID)) && $0.track.trackID != winner.track.trackID }
            }
        }

        // If both spatial (APAC / >2ch) and standard stereo/mono tracks remain enabled outside trackGroups,
        // drop the spatial track so AVAssetReaderAudioMixOutput won't alias or fail decoding.
        if selected.count > 1 && selected.contains(where: { !$0.isAPAC && $0.maxChannels <= 2 }) {
            selected.removeAll { $0.isAPAC }
        }

        // If multiple distinct languages remain in a multi-option audible group, prefer the default language option.
        if selected.count > 1, let audibleGroup, audibleGroup.options.count > 1, let preferredLanguage {
            let matchingLanguage = selected.filter {
                guard let lang = $0.language else { return false }
                return lang == preferredLanguage || lang.hasPrefix(preferredLanguage + "-")
            }
            if !matchingLanguage.isEmpty && matchingLanguage.count < selected.count {
                selected = matchingLanguage
            }
        }

        return selected.map(\.track)
    }

    private static func requireFreeSpace(at directory: URL, needed: UInt64) throws {
        let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        let available = values?.volumeAvailableCapacityForImportantUsage ?? values?.volumeAvailableCapacity.map(Int64.init)
        if let available, available >= 0, UInt64(available) < needed {
            throw AudioToolFailure.space
        }
    }

    private static func renderMix(asset: AVAsset, tracks: [AVAssetTrack], target: URL,
                                  channels: Int, rate: Double, duration: Double, pcm: Bool,
                                  outputFormat: AudioExportFormat = .m4a,
                                  progress: (@Sendable (Double, String) -> Void)? = nil) throws {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels,
            AVLinearPCMIsFloatKey: true, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsNonInterleaved: false
        ])
        guard reader.canAdd(output) else { throw AudioToolFailure.unreadable }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? AudioToolFailure.unreadable }
        defer { reader.cancelReading() }
        let fileSettings: [String: Any]
        if pcm {
            fileSettings = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: rate,
                AVNumberOfChannelsKey: channels,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
        } else if outputFormat == .wav {
            fileSettings = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: rate,
                AVNumberOfChannelsKey: channels,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
        } else {
            fileSettings = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: rate,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitRateKey: channels == 1 ? 128_000 : 192_000
            ]
        }
        let file = try AVAudioFile(forWriting: target, settings: fileSettings, commonFormat: .pcmFormatFloat32, interleaved: true)
        let end = Int64((duration * rate).rounded())
        var position: Int64 = 0
        guard let silence = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192),
              let zeros = silence.floatChannelData else { throw AudioToolFailure.invalidOutput }
        zeros[0].initialize(repeating: 0, count: Int(silence.frameCapacity) * channels)
        func fillSilence(until limit: Int64) throws {
            let limit = min(end, limit)
            while position < limit {
                try Task.checkCancellation()
                silence.frameLength = AVAudioFrameCount(min(Int64(silence.frameCapacity), limit - position))
                try file.write(from: silence)
                position += Int64(silence.frameLength)
            }
        }

        var decoded = false
        var lastReportedBucket = -1
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            try autoreleasepool {
                let time = sample.presentationTimeStamp.seconds
                guard time.isFinite else { throw AudioToolFailure.unreadable }
                let start = Int64((time * rate).rounded())
                try fillSilence(until: start)
                let skip = max(0, position - start)
                let count = min(Int64(sample.numSamples) - skip, end - position)
                guard count > 0 else { return }
                guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(count)) else {
                    throw AudioToolFailure.invalidOutput
                }
                pcmBuffer.frameLength = AVAudioFrameCount(count)
                let copied = CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: Int32(skip),
                                                                          frameCount: Int32(count), into: pcmBuffer.mutableAudioBufferList)
                guard copied == noErr else { throw AudioToolFailure.unreadable }
                try file.write(from: pcmBuffer)
                decoded = true
                position += count
                if let progress, end > 0 {
                    let frac = min(0.99, Double(position) / Double(end))
                    let bucket = Int(frac * 20)
                    if bucket != lastReportedBucket {
                        lastReportedBucket = bucket
                        let pct = Int((frac * 100).rounded())
                        progress(pcm ? frac * 0.15 : frac, pcm ? "正在读取音频（\(pct)%）" : "正在导出原声（\(pct)%）")
                    }
                }
            }
        }
        guard reader.status == .completed, decoded else { throw reader.error ?? AudioToolFailure.unreadable }
        try fillSilence(until: end)
        progress?(pcm ? 0.15 : 1.0, pcm ? "正在准备分离人声与伴奏…" : "导出原声完成")
    }

    static func separate(
        _ source: URL,
        to target: URL,
        vocals: URL? = nil,
        modelDirectory: URL,
        format: AudioExportFormat = .m4a,
        progress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws {
        let destinations = [target, vocals].compactMap { $0 }
        guard Set(destinations.map(\.standardizedFileURL)).count == destinations.count,
              destinations.allSatisfy({ !FileManager.default.fileExists(atPath: $0.path) }) else {
            throw AudioToolFailure.protectedOutput
        }
        try await SeparationGate.shared.acquire()
        var gateReleased = false
        func releaseGate() async {
            guard !gateReleased else { return }
            gateReleased = true
            await SeparationGate.shared.release()
        }
        #if os(iOS)
        let keepAlive = await MainActor.run { AudioKeepAlive.begin(name: "VideoScribeAudioSeparation") }
        func endKeepAlive() async {
            await MainActor.run { keepAlive.end() }
        }
        #endif

        // Rendering an uncompressed PCM .caf mix eliminates lossy AAC double-compression
        // and avoids ExtAudioFileSeek short-reads on the tail chunk.
        let mix = FileManager.default.temporaryDirectory.appendingPathComponent("mix-\(UUID()).caf")
        defer { try? FileManager.default.removeItem(at: mix) }
        do {
            let reserve = format == .wav ? UInt64(48 * 1024 * 1024) : UInt64(24 * 1024 * 1024)
            let duration = try await prepareMix(source, to: mix, pcm: true, reserveBytes: reserve, progress: progress)
            let perTrackBytes = format == .wav ? UInt64(ceil(duration * 44_100 * 4)) : UInt64(ceil(duration * 24_000))
            let estimatedOutputs = perTrackBytes * UInt64(destinations.count) + 20 * 1024 * 1024
            try requireFreeSpace(at: target.deletingLastPathComponent(), needed: estimatedOutputs)
            let job = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                let engine = try MusicSeparator(directory: modelDirectory)
                try engine.process(mix, accompaniment: target, vocals: vocals, format: format, progress: progress)
                try Task.checkCancellation()
                try destinations.forEach(validate)
            }
            try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
            #if os(iOS)
            await endKeepAlive()
            #endif
            await releaseGate()
        } catch {
            for url in destinations { try? FileManager.default.removeItem(at: url) }
            #if os(iOS)
            await endKeepAlive()
            #endif
            await releaseGate()
            throw error
        }
    }

    private static func validate(_ url: URL) throws {
        let decoded = try AVAudioFile(forReading: url)
        guard decoded.length > 0 else { throw AudioToolFailure.invalidOutput }
    }
}

private final class MusicSeparator {
    private let engine: OpaquePointer
    private let sampleRate = 44_100

    init(directory: URL) throws {
        let vocals = directory.appendingPathComponent("vocals.fp16.onnx")
        let backing = directory.appendingPathComponent("accompaniment.fp16.onnx")
        guard [vocals, backing].allSatisfy({ FileManager.default.isReadableFile(atPath: $0.path) }) else {
            throw AudioToolFailure.missingModel
        }
        try Self.verify(vocals, sha256: "24cef84aedcd1fe87c0b743ef3370ad34dc1fabf6c9014d6128a75a538c7b668")
        try Self.verify(backing, sha256: "d14cea55793cc531a5875f5f4da08207d1c5ab9292e8e0099a104eecb014fcc0")
        let created = vocals.path.withCString { voicePath in
            backing.path.withCString { backingPath in
                "cpu".withCString { provider in
                    var config = SherpaOnnxOfflineSourceSeparationConfig()
                    config.model.num_threads = 2
                    config.model.provider = provider
                    config.model.spleeter.vocals = voicePath
                    config.model.spleeter.accompaniment = backingPath
                    return SherpaOnnxCreateOfflineSourceSeparation(&config)
                }
            }
        }
        guard let created else { throw AudioToolFailure.separation }
        engine = created
    }

    private static func verify(_ file: URL, sha256: String) throws {
        let stamp = ModelHashCache.shared.currentStamp(for: file)
        if let stamp, ModelHashCache.shared.isVerified(file, sha256: sha256, stamp: stamp) {
            return
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var digest = SHA256()
        while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty {
            try Task.checkCancellation()
            digest.update(data: data)
        }
        guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == sha256 else {
            throw AudioToolFailure.corruptModel
        }
        if let stamp {
            ModelHashCache.shared.record(file, sha256: sha256, stamp: stamp)
        }
    }

    deinit { SherpaOnnxDestroyOfflineSourceSeparation(engine) }

    func process(
        _ source: URL,
        accompaniment: URL,
        vocals: URL?,
        format: AudioExportFormat = .m4a,
        progress: (@Sendable (Double, String) -> Void)? = nil
    ) throws {
        let input = try AVAudioFile(forReading: source, commonFormat: .pcmFormatFloat32, interleaved: false)
        let inputRate = input.processingFormat.sampleRate
        let channels = Int(input.processingFormat.channelCount)
        guard inputRate > 0, inputRate <= 192_000, channels > 0, channels <= 2, input.length > 0 else {
            throw AudioToolFailure.separation
        }
        func writer(_ url: URL) throws -> AVAudioFile {
            let settings: [String: Any]
            if format == .wav {
                settings = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: sampleRate,
                    AVNumberOfChannelsKey: 2,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false
                ]
            } else {
                settings = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate,
                    AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000
                ]
            }
            return try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        }
        // Spleeter returns vocals at index 0 and accompaniment at index 1.
        let outputs = [try vocals.map(writer), try writer(accompaniment)]

        // Keep a second of context either side of each segment and crossfade over 80 ms at
        // chunk boundaries so each source sample is emitted smoothly with bounded RAM.
        let hop = Int64(inputRate * 8)
        let context = Int64(inputRate)
        func outputFrame(_ frame: Int64) -> Int {
            Int((Double(frame) * Double(sampleRate) / inputRate).rounded())
        }
        let totalOutput = outputFrame(input.length)
        let fadeLength = Int(Double(sampleRate) * 0.08)
        var pendingTails: [(left: [Float], right: [Float])?] = [nil, nil]
        let readChunkCapacity = AVAudioFrameCount(min(65_536, Int(hop + context * 2)))
        guard let readChunk = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: readChunkCapacity) else {
            throw AudioToolFailure.separation
        }
        var cursor: Int64 = 0
        while cursor < input.length {
            try Task.checkCancellation()
            let end = min(cursor + hop, input.length)
            let first = max(0, cursor - context)
            let last = min(end + context, input.length)
            try autoreleasepool {
                // Extra zero padding protects the short tail from STFT window truncation.
                let needed = Int(last - first)
                let capacity = AVAudioFrameCount(last - first + Int64(inputRate * 0.12))
                guard let block = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: capacity),
                      let buffers = block.floatChannelData else {
                    throw AudioToolFailure.separation
                }
                input.framePosition = first
                var filled = 0
                while filled < needed {
                    try Task.checkCancellation()
                    let toRead = AVAudioFrameCount(min(Int(readChunkCapacity), needed - filled))
                    readChunk.frameLength = 0
                    try input.read(into: readChunk, frameCount: toRead)
                    let got = Int(readChunk.frameLength)
                    guard got > 0, let src = readChunk.floatChannelData else {
                        throw AudioToolFailure.invalidOutput
                    }
                    for ch in 0..<channels {
                        buffers[ch].advanced(by: filled).update(from: src[ch], count: got)
                    }
                    filled += got
                }
                block.frameLength = AVAudioFrameCount(filled)
                let padding = Int(capacity - block.frameLength)
                for channel in 0..<channels {
                    buffers[channel].advanced(by: Int(block.frameLength)).initialize(repeating: 0, count: padding)
                }
                // The Spleeter backend indexes both planes even for a mono recording.
                let planes: [UnsafePointer<Float>?] = [UnsafePointer(buffers[0]), UnsafePointer(buffers[channels - 1])]
                let result = planes.withUnsafeBufferPointer {
                    SherpaOnnxOfflineSourceSeparationProcess(engine, $0.baseAddress, 2, Int32(capacity), Int32(inputRate.rounded()))
                }
                guard let result else { throw AudioToolFailure.separation }
                defer { SherpaOnnxDestroySourceSeparationOutput(result) }
                let value = result.pointee
                let startOut = outputFrame(cursor)
                let endOut = outputFrame(end)
                let skip = startOut - outputFrame(first)
                let length = endOut - startOut
                guard length > 0, value.num_stems == 2, value.sample_rate == sampleRate,
                      let stems = value.stems else { throw AudioToolFailure.separation }
                for (index, file) in outputs.enumerated() {
                    guard let file else { continue }
                    let stem = stems[index]
                    guard stem.num_channels == 2, Int(stem.n) >= skip + length,
                          let data = stem.samples, let left = data[0], let right = data[1],
                          let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(length)),
                          let dest = pcm.floatChannelData else { throw AudioToolFailure.separation }
                    pcm.frameLength = AVAudioFrameCount(length)
                    dest[0].update(from: left + skip, count: length)
                    dest[1].update(from: right + skip, count: length)
                    if let tail = pendingTails[index] {
                        let blendCount = min(tail.left.count, length)
                        if blendCount > 0 {
                            let denom = Float(blendCount)
                            for i in 0..<blendCount {
                                let w = 0.5 * (1.0 - cosf(Float.pi * (Float(i) + 0.5) / denom))
                                let prevW = 1.0 - w
                                dest[0][i] = tail.left[i] * prevW + dest[0][i] * w
                                dest[1][i] = tail.right[i] * prevW + dest[1][i] * w
                            }
                        }
                        pendingTails[index] = nil
                    }
                    try file.write(from: pcm)
                    if end < input.length {
                        let tailCount = max(0, min(fadeLength, min(totalOutput - endOut, Int(stem.n) - (skip + length))))
                        if tailCount > 0 {
                            let lTail = Array(UnsafeBufferPointer(start: left + skip + length, count: tailCount))
                            let rTail = Array(UnsafeBufferPointer(start: right + skip + length, count: tailCount))
                            pendingTails[index] = (lTail, rTail)
                        }
                    }
                }
            }
            cursor = end
            if let progress {
                let rawFrac = Double(cursor) / Double(input.length)
                let overall = min(0.99, 0.15 + 0.85 * rawFrac)
                let pct = Int((overall * 100).rounded())
                progress(overall, "正在分离背景音乐和人声（\(pct)%）")
            }
        }
        progress?(1.0, "分离完成")
    }
}

import Combine

@MainActor final class AudioPreviewSession: ObservableObject {
    @Published private(set) var duration: Double = 0
    @Published private(set) var message: String?
    private var generation = UUID()
    private var seekGeneration = UUID()
    private var pendingSeekTarget: Double?
    private var didPlayToEnd = false
    private var interrupted = false
    private var pendingDeactivationAfterInterruption = false

    private final class SessionResources: @unchecked Sendable {
        var player: AVPlayer?
        var scope: URL?
        var ownsAudioSession = false
        var observers: [NSObjectProtocol] = []
        var statusObserver: AnyCancellable?
        var itemStatusObserver: AnyCancellable?

        func clearObservers() {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers.removeAll()
            statusObserver?.cancel()
            statusObserver = nil
            itemStatusObserver?.cancel()
            itemStatusObserver = nil
        }

        func releaseAudioSession() {
            #if os(iOS)
            if ownsAudioSession {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                ownsAudioSession = false
            }
            #endif
        }

        func teardown() {
            clearObservers()
            player?.pause()
            player = nil
            releaseAudioSession()
            scope?.stopAccessingSecurityScopedResource()
            scope = nil
        }
    }

    private let resources = SessionResources()

    deinit {
        resources.teardown()
    }

    var isPlaying: Bool { resources.player.map { $0.timeControlStatus != .paused } ?? false }
    var position: Double {
        if let pendingSeekTarget { return pendingSeekTarget }
        let time = resources.player?.currentTime().seconds ?? 0
        return time.isFinite ? min(duration, max(0, time)) : 0
    }

    func load(_ url: URL, autoplay: Bool) async {
        stop()
        let id = generation
        let scoped = url.startAccessingSecurityScopedResource()
        var transferredScope = false
        defer {
            if scoped, !transferredScope { url.stopAccessingSecurityScopedResource() }
        }
        do {
            let asset = AVURLAsset(url: url)
            let seconds = try await asset.load(.duration).seconds
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            var hasPlayableAudio = false
            for track in audioTracks {
                if (try? await track.load(.isPlayable)) ?? true {
                    hasPlayableAudio = true
                    break
                }
            }
            guard seconds.isFinite, seconds > 0, hasPlayableAudio else { throw AudioToolFailure.missingAudio }
            guard generation == id, !Task.isCancelled else { return }
            let item = AVPlayerItem(asset: asset)
            let player = AVPlayer(playerItem: item)
            resources.player = player
            if scoped {
                resources.scope = url
                transferredScope = true
            }
            installObservers(player: player, item: item)
            duration = seconds
            didPlayToEnd = false
            if autoplay { toggle() }
        } catch {
            guard generation == id else { return }
            stop()
            message = error.localizedDescription
        }
    }

    private func installObservers(player: AVPlayer, item: AVPlayerItem) {
        resources.clearObservers()
        resources.statusObserver = player.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
        resources.itemStatusObserver = item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] st in
                guard let self, self.resources.player?.currentItem === item, st == .failed else { return }
                let desc = item.error?.localizedDescription ?? AudioToolFailure.missingAudio.localizedDescription
                self.stop()
                self.message = desc
            }
        let endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.resources.player?.currentItem === item else { return }
                self.didPlayToEnd = true
                self.resources.player?.pause()
                self.releaseSession()
                self.objectWillChange.send()
            }
        }
        let failObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] note in
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor [weak self] in
                guard let self, self.resources.player?.currentItem === item else { return }
                let desc = err?.localizedDescription ?? AudioToolFailure.missingAudio.localizedDescription
                self.stop()
                self.message = desc
            }
        }
        resources.observers.append(contentsOf: [endObserver, failObserver])

        #if os(iOS)
        let interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let typeRaw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self, let typeRaw,
                      let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
                switch type {
                case .began:
                    self.interrupted = true
                    if self.resources.ownsAudioSession {
                        self.pendingDeactivationAfterInterruption = true
                    }
                    if self.isPlaying {
                        self.resources.player?.pause()
                        self.objectWillChange.send()
                    }
                case .ended:
                    self.interrupted = false
                    if !self.isPlaying, self.pendingDeactivationAfterInterruption {
                        self.pendingDeactivationAfterInterruption = false
                        self.releaseSession()
                    }
                @unknown default:
                    break
                }
            }
        }
        let routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            let reasonRaw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self, let reasonRaw,
                      AVAudioSession.RouteChangeReason(rawValue: reasonRaw) == .oldDeviceUnavailable else { return }
                if self.isPlaying {
                    self.resources.player?.pause()
                    self.releaseSession()
                    self.objectWillChange.send()
                }
            }
        }
        resources.observers.append(contentsOf: [interruptionObserver, routeObserver])
        #endif
    }

    func toggle() {
        guard let player = resources.player else { return }
        if isPlaying {
            player.pause()
            releaseSession()
        } else {
            do {
                #if os(iOS)
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback)
                try session.setActive(true)
                resources.ownsAudioSession = true
                interrupted = false
                pendingDeactivationAfterInterruption = false
                #endif
                let endMargin = min(0.05, duration * 0.2)
                if didPlayToEnd || (duration > 0.1 && position >= duration - endMargin) {
                    seek(to: 0)
                }
                didPlayToEnd = false
                player.play()
            } catch { message = error.localizedDescription }
        }
        objectWillChange.send()
    }

    func seek(to seconds: Double) {
        seek(to: seconds, completion: nil)
    }

    func seek(to seconds: Double, completion: (@MainActor () -> Void)? = nil) {
        guard seconds.isFinite else {
            completion?()
            return
        }
        didPlayToEnd = false
        let clamped = max(0, min(duration, seconds))
        pendingSeekTarget = clamped
        let id = UUID()
        seekGeneration = id
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        guard let player = resources.player else {
            pendingSeekTarget = nil
            completion?()
            return
        }
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                if self?.seekGeneration == id {
                    self?.pendingSeekTarget = nil
                }
                completion?()
            }
        }
    }

    func stop() {
        generation = UUID()
        seekGeneration = UUID()
        pendingSeekTarget = nil
        didPlayToEnd = false
        if interrupted {
            resources.ownsAudioSession = false
        }
        interrupted = false
        pendingDeactivationAfterInterruption = false
        resources.teardown()
        duration = 0
        message = nil
    }

    private func releaseSession() {
        #if os(iOS)
        guard !interrupted else {
            if resources.ownsAudioSession {
                pendingDeactivationAfterInterruption = true
            }
            return
        }
        resources.releaseAudioSession()
        #endif
    }
}

#if os(iOS)
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers


struct AudioPreviewControls: View {
    let url: URL
    let title: String
    var autoplay: Bool = false
    @StateObject private var playback = AudioPreviewSession()
    @State private var dragging = false
    @State private var dragPosition: Double = 0
    @State private var lastSeekTime: Date = .distantPast

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            if let error = playback.message { Text(error).foregroundStyle(.secondary) }
            else if playback.duration > 0 {
                TimelineView(.animation(minimumInterval: 0.25, paused: !playback.isPlaying)) { _ in
                    let shown = dragging ? dragPosition : playback.position
                    HStack {
                        Button(action: playback.toggle) {
                            Label(playback.isPlaying ? "暂停" : "播放", systemImage: playback.isPlaying ? "pause.fill" : "play.fill")
                        }.buttonStyle(.borderless)
                        Spacer()
                        Text(clock(shown) + " / " + clock(playback.duration))
                            .font(.caption).monospacedDigit()
                    }
                    Slider(
                        value: Binding(
                            get: { min(playback.duration, max(0, dragging ? dragPosition : playback.position)) },
                            set: { value in
                                dragPosition = value
                                let now = Date()
                                if now.timeIntervalSince(lastSeekTime) >= 0.12 {
                                    lastSeekTime = now
                                    playback.seek(to: value)
                                }
                            }
                        ),
                        in: 0...max(playback.duration, 0.001),
                        onEditingChanged: { editing in
                            if editing {
                                dragging = true
                                dragPosition = playback.position
                            } else {
                                lastSeekTime = Date()
                                playback.seek(to: dragPosition) {
                                    dragging = false
                                }
                            }
                        }
                    )
                    .accessibilityLabel("音频播放进度")
                    .accessibilityValue(clock(shown))
                }
            } else { ProgressView("正在读取音频") }
        }
        .task(id: url) {
            dragging = false
            await playback.load(url, autoplay: autoplay)
        }
        .onDisappear { playback.stop() }
    }

    private func clock(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

private enum AudioOutput: String {
    case original = "视频原声"
    case accompaniment = "背景音乐"
    case vocals = "人声"
}

struct AudioTools: View {
    let source: URL?
    var sourceName: String = ""
    var onBusyChange: ((Bool) -> Void)? = nil
    let onSave: (URL, String, String) throws -> Void
    @State private var selected: InputSelection?
    @State private var albumSelection: PhotosPickerItem?
    @State private var importing = false
    @State private var selectionFailed = false
    @State private var outputs: [AudioOutput: URL] = [:]
    @State private var activeOutput: AudioOutput?
    @State private var savedOutputs: Set<AudioOutput> = []
    @State private var exportFormat: AudioExportFormat = .m4a
    @State private var message = ""
    @State private var progressValue: Double?
    @State private var worker: Task<Void, Never>?
    @State private var workerID: UUID?
    @State private var cancelling = false
    @State private var previewURL: URL?
    private enum InputSelection {
        case file(URL)
        case album(ImportedMovie)

        var url: URL {
            switch self {
            case .file(let url): url
            case .album(let movie): movie.url
            }
        }
    }

    private var input: URL? { selectionFailed ? nil : (selected?.url ?? source) }
    private var inputName: String {
        if case .album(let movie) = selected { return movie.originalName }
        if let selected { return selected.url.lastPathComponent }
        let label = sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
        return label.isEmpty ? (source?.lastPathComponent ?? "") : label
    }

    var body: some View {
        Form {
            Section("素材") {
                if input != nil { Text(inputName).lineLimit(2) }
                MovieSourceButtons(albumSelection: $albumSelection) { importing = true }
                    .disabled(worker != nil || albumSelection != nil)
                if albumSelection != nil { ProgressView("正在读取相册视频…") }
            }
            Section("导出格式") {
                Picker("导出格式", selection: $exportFormat) {
                    ForEach(AudioExportFormat.allCases) { fmt in
                        Text(fmt.rawValue).tag(fmt)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(worker != nil)
            }
            Section {
                Button("导出原声") { start(.original) }
                Button("分离背景音乐") { start(.accompaniment) }
                Button("提取人声") { start(.vocals) }
            } header: { Text("处理音频") } footer: {
                Text("原声包含素材中的所有声音。背景音乐和人声在本机分离，支持 M4A 与无损 WAV，可试听、单轨保存或同时保存/导出双轨。")
            }.disabled(input == nil || worker != nil || albumSelection != nil)
            if worker != nil {
                Section {
                    if let progressValue {
                        VStack(alignment: .leading, spacing: 6) {
                            ProgressView(value: progressValue)
                            Text(message).font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        ProgressView(message)
                    }
                    Button("取消处理", role: .cancel) {
                        cancelling = true
                        message = "正在取消…"
                        worker?.cancel()
                    }
                    .disabled(cancelling)
                }
            } else if !message.isEmpty { Section { Text(message) } }
            if let activeOutput, let result = outputs[activeOutput] {
                let resultTitle = activeOutput.rawValue
                let savingComplete = savedOutputs.contains(activeOutput)
                Section(resultTitle) {
                    HStack {
                        Button("试听原素材") { previewURL = input }
                        Spacer()
                        Button("试听输出") { previewURL = result }
                    }.buttonStyle(.borderless)
                    if let previewURL {
                        AudioPreviewControls(url: previewURL, title: previewURL == input ? "原素材" : resultTitle, autoplay: true)
                    }
                    Button(savingComplete ? "已存入记录" : "保存到记录") {
                        do { try onSave(result, resultTitle, inputName); savedOutputs.insert(activeOutput) }
                        catch { message = error.localizedDescription }
                    }.disabled(savingComplete)
                    ShareLink(item: result) { Label("导出当前音轨", systemImage: "square.and.arrow.up") }

                    if let vocalsURL = outputs[.vocals], let musicURL = outputs[.accompaniment] {
                        let bothSaved = savedOutputs.contains(.vocals) && savedOutputs.contains(.accompaniment)
                        Button(bothSaved ? "双轨均已存入记录" : "同时保存两轨（人声 + 伴奏）") {
                            do {
                                if !savedOutputs.contains(.vocals) {
                                    try onSave(vocalsURL, AudioOutput.vocals.rawValue, inputName)
                                    savedOutputs.insert(.vocals)
                                }
                                if !savedOutputs.contains(.accompaniment) {
                                    try onSave(musicURL, AudioOutput.accompaniment.rawValue, inputName)
                                    savedOutputs.insert(.accompaniment)
                                }
                                message = "已同时保存人声与伴奏到记录。"
                            } catch {
                                message = error.localizedDescription
                            }
                        }
                        .disabled(bothSaved)
                        ShareLink(items: [vocalsURL, musicURL]) {
                            Label("同时导出人声与伴奏", systemImage: "square.and.arrow.up.on.square")
                        }
                    }
                }
            }
        }
        .navigationTitle("提取视频音频")
        .interactiveDismissDisabled(worker != nil || albumSelection != nil)
        .onChange(of: exportFormat) { _, _ in
            if worker == nil {
                resetOutput()
                message = ""
            }
        }
        .onChange(of: worker != nil) { _, busy in
            onBusyChange?(busy || albumSelection != nil)
        }
        .onChange(of: albumSelection != nil) { _, picking in
            onBusyChange?(worker != nil || picking)
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.movie, .audio]) { selection in
            switch selection {
            case .success(let url):
                replaceSelection(with: .file(url))
                message = ""
            case .failure(let error):
                guard (error as NSError).code != NSUserCancelledError else { return }
                replaceSelection(with: nil)
                message = error.localizedDescription
            }
        }
        .task(id: albumSelection) {
            guard let item = albumSelection else { return }
            replaceSelection(with: nil)
            message = ""
            defer { if !Task.isCancelled { albumSelection = nil } }
            do {
                let movie = try await ImportedMovie.loadFromAlbum(item)
                selected = .album(movie)
                selectionFailed = false
            } catch {
                if !Task.isCancelled { message = error.localizedDescription }
            }
        }
        .onChange(of: source) { _ in
            if selected == nil { resetOutput(); message = "" }
        }
        .onDisappear {
            albumSelection = nil
            let pending = worker
            resetOutput()
            onBusyChange?(false)
            discardAlbumMovie(after: pending)
        }
    }

    private func replaceSelection(with selection: InputSelection?) {
        resetOutput()
        discardAlbumMovie()
        selected = selection
        selectionFailed = selection == nil
    }

    private func discardAlbumMovie(after pending: Task<Void, Never>? = nil) {
        guard case .album(let movie) = selected else { return }
        selected = nil
        Task {
            await pending?.value
            try? FileManager.default.removeItem(at: movie.url)
        }
    }

    private func resetOutput() {
        workerID = nil
        worker?.cancel()
        worker = nil
        cancelling = false
        progressValue = nil
        previewURL = nil
        for file in outputs.values { try? FileManager.default.removeItem(at: file) }
        outputs.removeAll()
        activeOutput = nil
        savedOutputs.removeAll()
    }

    private func start(_ kind: AudioOutput) {
        guard let input, worker == nil, albumSelection == nil else { return }
        previewURL = nil
        if outputs[kind] != nil {
            activeOutput = kind
            message = "可试听后保存或导出。"
            return
        }
        let previousOutput = activeOutput
        activeOutput = nil
        let requested: [AudioOutput] = kind == .original ? [.original] : [.accompaniment, .vocals]
        let chosenFormat = exportFormat
        let ext = chosenFormat.fileExtension
        var files: [AudioOutput: URL] = [:]
        for track in requested {
            files[track] = FileManager.default.temporaryDirectory.appendingPathComponent("\(track.rawValue)-\(UUID()).\(ext)")
        }
        cancelling = false
        progressValue = 0.02
        message = kind == .original ? "正在导出原声…" : "正在本机分离背景音乐和人声…"
        let id = UUID()
        workerID = id
        worker = Task { @MainActor in
            let scoped = input.startAccessingSecurityScopedResource()
            let keepAlive = AudioKeepAlive.begin(name: "VideoScribeAudioTool")
            defer {
                keepAlive.end()
                if scoped { input.stopAccessingSecurityScopedResource() }
                if workerID == id {
                    workerID = nil
                    worker = nil
                    cancelling = false
                    progressValue = nil
                }
            }
            do {
                let reportProgress: @Sendable (Double, String) -> Void = { frac, msg in
                    Task { @MainActor in
                        guard workerID == id else { return }
                        progressValue = frac
                        message = msg
                    }
                }
                if let original = files[.original] {
                    try await VideoAudioProcessor.original(input, to: original, format: chosenFormat, progress: reportProgress)
                } else {
                    guard let directory = Bundle.main.resourceURL?.appendingPathComponent("Models/sherpa-onnx-spleeter-2stems-fp16"),
                          let music = files[.accompaniment], let vocals = files[.vocals] else {
                        throw AudioToolFailure.missingModel
                    }
                    try await VideoAudioProcessor.separate(
                        input,
                        to: music,
                        vocals: vocals,
                        modelDirectory: directory,
                        format: chosenFormat,
                        progress: reportProgress
                    )
                }
                try Task.checkCancellation()
                guard workerID == id else { throw CancellationError() }
                outputs.merge(files) { _, new in new }
                activeOutput = kind
                message = "可试听后保存或导出。"
            } catch {
                for file in files.values { try? FileManager.default.removeItem(at: file) }
                guard workerID == id else { return }
                activeOutput = previousOutput
                message = (Task.isCancelled || error is CancellationError) ? "已取消处理。" : error.localizedDescription
            }
        }
    }
}
#endif

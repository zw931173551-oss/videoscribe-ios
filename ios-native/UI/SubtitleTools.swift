import Foundation
import AVFoundation
import Accelerate
import CoreImage
import Vision

struct SubtitleInfo {
    let size: CGSize
    let seconds: Double
    let hasSoft: Bool
    let hdr: Bool
}

enum SubtitleMode {
    case soft
    case auto
    /// Coordinates are normalized relative to the upright picture with origin at top left.
    case repair(CGRect, Range<Double>)
    case original(CGRect, Range<Double>, URL, Double)
}

private final class SubtitleCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

private struct SubtitleError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct SubtitleOutput {
    let url: URL
    let warning: String?
}

enum SubtitleEngine {
    static func inspect(_ url: URL) async throws -> SubtitleInfo {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.load(.tracks)
        guard let video = tracks.first(where: { $0.mediaType == .video }),
              tracks.filter({ $0.mediaType == .video }).count == 1 else {
            throw SubtitleError("请选择只含一个画面轨的视频。")
        }
        let transform = try await video.load(.preferredTransform)
        let natural = try await video.load(.naturalSize)
        let size = CGRect(origin: .zero, size: natural).applying(transform).standardized.size
        let seconds = try await asset.load(.duration).seconds
        guard seconds.isFinite, seconds > 0, size.width >= 2, size.height >= 2 else {
            throw SubtitleError("无法读取视频的尺寸或时长。")
        }
        var isHDR = try await video.load(.mediaCharacteristics).contains(.containsHDRVideo)
        if !isHDR {
            let formats = try await video.load(.formatDescriptions)
            for desc in formats {
                if let ext = CMFormatDescriptionGetExtensions(desc) as? [CFString: Any] {
                    let tf = ext[kCVImageBufferTransferFunctionKey] as? String
                    let cp = ext[kCVImageBufferColorPrimariesKey] as? String
                    if tf == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String) ||
                       tf == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) ||
                       tf == (kCVImageBufferTransferFunction_SMPTE_ST_428_1 as String) ||
                       tf == (kCVImageBufferTransferFunction_Linear as String) ||
                       cp == (kCVImageBufferColorPrimaries_ITU_R_2020 as String) {
                        isHDR = true
                        break
                    }
                }
            }
        }
        return SubtitleInfo(size: size, seconds: seconds,
                            hasSoft: tracks.contains { [.subtitle, .text, .closedCaption].contains($0.mediaType) },
                            hdr: isHDR)
    }

    @discardableResult
    static func export(_ input: URL, mode: SubtitleMode, to output: URL,
                       preview: CMTimeRange? = nil,
                       autoOptions: SubtitleAutoV9Engine.AutoOptions = .default,
                       progress: (@Sendable (Double, String) -> Void)? = nil) async throws -> SubtitleOutput {
        let info = try await inspect(input)
        let asset = AVURLAsset(url: input)
        let tracks = try await asset.load(.tracks)
        let duration = try await asset.load(.duration)
        let rawAudioTracks = tracks.filter { $0.mediaType == .audio }
        let audioTracks = await playableExportAudioTracks(rawAudioTracks)
        enum StandardExportMode {
            case soft
            case original(CGRect, Range<Double>, URL, Double)
            case repair(CGRect, Range<Double>)
        }
        let standardMode: StandardExportMode
        switch mode {
        case .auto:
            guard !FileManager.default.fileExists(atPath: output.path) else {
                throw SubtitleError("输出文件已存在。")
            }
            let pre = try await preprocessTo1080pSDRIfNeeded(input: input, info: info, progress: progress)
            let copyAudio = !audioTracks.isEmpty
            let pictureURL = copyAudio
                ? FileManager.default.temporaryDirectory.appendingPathComponent("subtitle-auto-" + UUID().uuidString + ".mov")
                : output
            var finished = false
            defer {
                if pre.isTemporary { try? FileManager.default.removeItem(at: pre.url) }
                if copyAudio { try? FileManager.default.removeItem(at: pictureURL) }
                if !finished { try? FileManager.default.removeItem(at: output) }
            }
            try Task.checkCancellation()
            try await SubtitleAutoV9Engine.exportAuto(input: pre.url, info: pre.info, to: pictureURL,
                                                    preview: preview, options: autoOptions) { frac, msg in
                let mapped = pre.isTemporary ? (0.08 + 0.92 * frac) : frac
                progress?(mapped, msg)
            }
            try Task.checkCancellation()
            if copyAudio {
                if preview == nil {
                    try await SubtitleMovieMux.copy(picture: pictureURL, sound: asset, tracks: audioTracks,
                                                    duration: duration, to: output)
                } else if let preview {
                    try await muxPreviewAudio(picture: pictureURL, sound: asset, audioTracks: audioTracks,
                                              preview: preview, to: output)
                }
            }
            try Task.checkCancellation()
            finished = true
            return SubtitleOutput(url: output, warning: nil)
        case .soft:
            standardMode = .soft
        case let .original(box, interval, donor, donorStart):
            standardMode = .original(box, interval, donor, donorStart)
        case let .repair(box, interval):
            standardMode = .repair(box, interval)
        }
        var preTempURL: URL?
        defer { if let preTempURL { try? FileManager.default.removeItem(at: preTempURL) } }
        var workAsset = asset
        var workTracks = tracks
        var workDuration = duration
        var workInfo = info
        if case .repair = standardMode {
            let pre = try await preprocessTo1080pSDRIfNeeded(input: input, info: info, progress: progress)
            if pre.isTemporary {
                preTempURL = pre.url
                workAsset = AVURLAsset(url: pre.url)
                workTracks = try await workAsset.load(.tracks)
                workDuration = try await workAsset.load(.duration)
                workInfo = pre.info
            }
        }

        let composition = AVMutableComposition()
        let copyOriginalAudio = preview == nil && !audioTracks.isEmpty
        let activeAudioForPreview: Set<CMPersistentTrackID>
        if !copyOriginalAudio && !audioTracks.isEmpty {
            let selected = try await primaryPreviewAudioTracks(audioTracks, in: asset)
            activeAudioForPreview = Set(selected.map(\.trackID))
        } else {
            activeAudioForPreview = []
        }

        for track in workTracks where track.mediaType == .video {
            let rawRange = try await track.load(.timeRange)
            let range = CMTimeRangeGetIntersection(rawRange, otherRange: CMTimeRange(start: .zero, duration: workDuration))
            guard let dest = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw SubtitleError("无法创建视频轨道。")
            }
            if !range.isEmpty { try dest.insertTimeRange(range, of: track, at: range.start) }
            dest.preferredTransform = try await track.load(.preferredTransform)
        }
        if !copyOriginalAudio {
            for track in tracks where track.mediaType == .audio && activeAudioForPreview.contains(track.trackID) {
                let rawRange = try await track.load(.timeRange)
                let range = CMTimeRangeGetIntersection(rawRange, otherRange: CMTimeRange(start: .zero, duration: duration))
                if range.isEmpty { continue }
                guard let dest = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                    throw SubtitleError("无法创建保留原声的视频轨道。")
                }
                try dest.insertTimeRange(range, of: track, at: range.start)
                dest.languageCode = try await track.load(.languageCode)
                dest.extendedLanguageTag = try await track.load(.extendedLanguageTag)
                dest.isEnabled = try await track.load(.isEnabled)
            }
        }
        if CMTimeCompare(composition.duration, workDuration) < 0 {
            composition.insertEmptyTimeRange(CMTimeRange(start: composition.duration, end: workDuration))
        }
        let preset: String
        var filter: AVVideoComposition?
        let cancelFlag = SubtitleCancelFlag()
        switch standardMode {
        case .soft:
            guard info.hasSoft else { throw SubtitleError("视频没有独立字幕轨。若文字印在画面上，请选择画面修补。") }
            preset = AVAssetExportPresetPassthrough
        case let .original(box, interval, donor, donorStart):
            preset = AVAssetExportPresetHighestQuality
            let match = try await SubtitleOriginalMatch.prepare(input: asset, inputInfo: info, donor: donor,
                                                                 box: box, interval: interval, donorStart: donorStart)
            filter = try match.composition(from: composition, duration: duration)
        case let .repair(box, rawInterval):
            guard CGRect(x: 0, y: 0, width: 1, height: 1).contains(box), box.width > 0,
                  box.height > 0, box.width * box.height <= 0.60,
                  rawInterval.lowerBound >= 0, rawInterval.upperBound <= max(info.seconds, workInfo.seconds) + 0.002,
                  rawInterval.lowerBound < rawInterval.upperBound else {
                throw SubtitleError("请框选小于画面六成的字幕区域，并设置有效起止时间。")
            }
            let hiBound = min(rawInterval.upperBound, workInfo.seconds + 0.001)
            let interval = min(rawInterval.lowerBound, max(0, hiBound - 0.001))..<hiBound
            preset = AVAssetExportPresetHighestQuality
            let anchors = await referenceFrames(workAsset, outside: interval, duration: workInfo.seconds)
            let operation = try SubtitleNeuralManualRepair(anchors: anchors, box: box, info: workInfo)
            filter = AVVideoComposition(asset: composition) { request in
                let source = request.sourceImage
                if cancelFlag.isCancelled {
                    request.finish(with: CancellationError())
                    return
                }
                guard interval.contains(request.compositionTime.seconds) else {
                    request.finish(with: source, context: nil)
                    return
                }
                do {
                    if cancelFlag.isCancelled { throw CancellationError() }
                    let repaired = try operation.frame(source, seconds: request.compositionTime.seconds)
                    if cancelFlag.isCancelled { throw CancellationError() }
                    request.finish(with: repaired, context: nil)
                } catch {
                    request.finish(with: error)
                }
            }
        }
        func exportWithPreset(_ activePreset: String, destURL: URL) async throws -> Bool {
            guard let exporter = AVAssetExportSession(asset: composition, presetName: activePreset),
                  exporter.supportedFileTypes.contains(.mov) else { return false }
            exporter.outputURL = destURL
            exporter.outputFileType = .mov
            exporter.videoComposition = filter
            if let preview { exporter.timeRange = preview }
            await withTaskCancellationHandler(operation: { await exporter.export() },
                                              onCancel: { cancelFlag.cancel(); exporter.cancelExport() })
            try Task.checkCancellation()
            return exporter.status == .completed
        }

        let rendered = copyOriginalAudio
            ? FileManager.default.temporaryDirectory.appendingPathComponent("subtitle-picture-" + UUID().uuidString + ".mov")
            : output
        guard !FileManager.default.fileExists(atPath: output.path) else { throw SubtitleError("输出文件已存在。") }
        var finished = false
        defer {
            if copyOriginalAudio { try? FileManager.default.removeItem(at: rendered) }
            if !finished { try? FileManager.default.removeItem(at: output) }
        }
        try Task.checkCancellation()
        if try await !exportWithPreset(preset, destURL: rendered) {
            if case .soft = mode, preset == AVAssetExportPresetPassthrough {
                try? FileManager.default.removeItem(at: rendered)
                guard try await exportWithPreset(AVAssetExportPresetHighestQuality, destURL: rendered) else {
                    throw SubtitleError("视频导出未完成。请检查可用空间。")
                }
            } else {
                throw SubtitleError("视频导出未完成。请检查可用空间。")
            }
        }
        if copyOriginalAudio {
            try await SubtitleMovieMux.copy(picture: rendered, sound: asset, tracks: audioTracks,
                                            duration: duration, to: output)
        }
        try Task.checkCancellation()
        finished = true
        return SubtitleOutput(url: output, warning: nil)
    }

    /// Downscales >1080p or HDR source videos into an upright <=1080p Rec.709 SDR temporary .mov
    /// so on-device neural restoration runs smoothly without modifying the original file or audio.
    private static func preprocessTo1080pSDRIfNeeded(
        input: URL,
        info: SubtitleInfo,
        progress: (@Sendable (Double, String) -> Void)?
    ) async throws -> (url: URL, info: SubtitleInfo, isTemporary: Bool) {
        let needsScale = max(info.size.width, info.size.height) > 1920.01
            || min(info.size.width, info.size.height) > 1080.01
        guard info.hdr || needsScale else {
            return (input, info, false)
        }

        let srcBytes = ((try? input.resourceValues(forKeys: [.fileSizeKey]))?.fileSize).map { UInt64(max(0, $0)) } ?? 0
        try SubtitleAutoV9Engine.requireFreeSpace(
            at: FileManager.default.temporaryDirectory,
            needed: max(128 * 1024 * 1024, srcBytes * 2)
        )

        progress?(0.001, "正在将超清/HDR视频转为 1080p SDR…")
        let srcAsset = AVURLAsset(url: input)
        let srcDur = try await srcAsset.load(.duration)
        guard let srcVideo = try await srcAsset.loadTracks(withMediaType: .video).first else {
            throw SubtitleError("找不到视频画面轨道。")
        }
        let naturalSize = try await srcVideo.load(.naturalSize)
        let prefTransform = try await srcVideo.load(.preferredTransform)
        let trackTimeRange = try await srcVideo.load(.timeRange)
        let nominalRate = try await srcVideo.load(.nominalFrameRate)
        let minFrameDur = try await srcVideo.load(.minFrameDuration)

        let dispW = max(2.0, Double(info.size.width))
        let dispH = max(2.0, Double(info.size.height))
        let scale = min(1.0, min(1920.0 / max(dispW, dispH), 1080.0 / min(dispW, dispH)))
        var targetW = max(2, Int((dispW * scale).rounded()))
        var targetH = max(2, Int((dispH * scale).rounded()))
        targetW -= targetW % 2
        targetH -= targetH % 2
        let renderSize = CGSize(width: targetW, height: targetH)

        let comp = AVMutableComposition()
        guard let dstVideo = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw SubtitleError("无法创建转码预处理轨道。")
        }
        let insertRange = CMTimeRangeGetIntersection(trackTimeRange, otherRange: CMTimeRange(start: .zero, duration: srcDur))
        guard !insertRange.isEmpty else { throw SubtitleError("视频轨道时长无效。") }
        try dstVideo.insertTimeRange(insertRange, of: srcVideo, at: .zero)

        let videoComp = AVMutableVideoComposition()
        videoComp.renderSize = renderSize
        videoComp.frameDuration = (minFrameDur.isValid && !minFrameDur.isIndefinite && minFrameDur.seconds > 0 && minFrameDur.seconds <= 0.1)
            ? minFrameDur
            : CMTime(value: 1, timescale: Int32(max(15, min(120, Int((nominalRate > 1 ? nominalRate : 30.0).rounded())))))
        videoComp.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        videoComp.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        videoComp.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2

        let natRect = CGRect(origin: .zero, size: naturalSize)
        let uprightRect = natRect.applying(prefTransform).standardized
        let uprightTx = prefTransform.concatenating(CGAffineTransform(translationX: -uprightRect.minX, y: -uprightRect.minY))
        let scaleTx = CGAffineTransform(
            scaleX: renderSize.width / max(1.0, uprightRect.width),
            y: renderSize.height / max(1.0, uprightRect.height)
        )
        let layerInst = AVMutableVideoCompositionLayerInstruction(assetTrack: dstVideo)
        layerInst.setTransform(uprightTx.concatenating(scaleTx), at: .zero)
        let inst = AVMutableVideoCompositionInstruction()
        inst.timeRange = CMTimeRange(start: .zero, duration: comp.duration)
        inst.layerInstructions = [layerInst]
        videoComp.instructions = [inst]

        let preURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("subtitle-pre-" + UUID().uuidString + ".mov")
        var preFinished = false
        defer { if !preFinished { try? FileManager.default.removeItem(at: preURL) } }

        guard let exporter = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetHighestQuality),
              exporter.supportedFileTypes.contains(.mov) else {
            throw SubtitleError("系统无法启动 1080p SDR 预处理转码。")
        }
        exporter.outputURL = preURL
        exporter.outputFileType = .mov
        exporter.videoComposition = videoComp

        let progTask = Task {
            while !Task.isCancelled {
                let p = min(0.075, max(0.002, Double(exporter.progress) * 0.075))
                progress?(p, "正在将超清/HDR视频转为 1080p SDR…")
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        await withTaskCancellationHandler(
            operation: { await exporter.export() },
            onCancel: { exporter.cancelExport() }
        )
        progTask.cancel()
        try Task.checkCancellation()
        guard exporter.status == .completed else {
            throw exporter.error ?? SubtitleError("超清或 HDR 视频转为 1080p SDR 失败。")
        }

        progress?(0.08, "1080p SDR 预处理完成，准备智能识别…")
        let preInfo = try await inspect(preURL)
        preFinished = true
        return (preURL, preInfo, true)
    }

    private static func playableExportAudioTracks(_ tracks: [AVAssetTrack]) async -> [AVAssetTrack] {
        var playable: [AVAssetTrack] = []
        var nonSpatial: [AVAssetTrack] = []
        let apacCode: FourCharCode = 0x6170_6163 // 'apac'
        for track in tracks {
            let isPlayable = (try? await track.load(.isPlayable)) ?? true
            guard isPlayable else { continue }
            playable.append(track)
            let fmts = (try? await track.load(.formatDescriptions)) ?? []
            let isAPAC = fmts.contains { CMFormatDescriptionGetMediaSubType($0) == apacCode }
            if !isAPAC { nonSpatial.append(track) }
        }
        if !nonSpatial.isEmpty { return nonSpatial }
        return playable
    }

    private static func primaryPreviewAudioTracks(_ audioTracks: [AVAssetTrack], in asset: AVURLAsset) async throws -> [AVAssetTrack] {
        guard audioTracks.count > 1 else { return audioTracks }
        var enabled: [AVAssetTrack] = []
        for track in audioTracks {
            if try await track.load(.isEnabled) { enabled.append(track) }
        }
        if let defaultAudible = try? await asset.loadMediaSelectionGroup(for: .audible)?.defaultOption,
           let match = await findTrackMatchingOption(defaultAudible, in: audioTracks, asset: asset) {
            return [match]
        }
        if let firstEnabled = enabled.first { return [firstEnabled] }
        return Array(audioTracks.prefix(1))
    }

    private static func findTrackMatchingOption(_ option: AVMediaSelectionOption,
                                                in tracks: [AVAssetTrack],
                                                asset: AVURLAsset) async -> AVAssetTrack? {
        let optLang = option.locale?.language.languageCode?.identifier ?? option.extendedLanguageTag
        for t in tracks {
            let isEn = (try? await t.load(.isEnabled)) ?? false
            let lang = try? await t.load(.languageCode)
            let ext = try? await t.load(.extendedLanguageTag)
            let tLang = lang ?? ext
            if isEn && (optLang == nil || tLang == optLang || tLang?.hasPrefix(optLang ?? "") == true) {
                return t
            }
        }
        return nil
    }

    private static func referenceFrames(_ asset: AVAsset, outside range: Range<Double>,
                                        duration: Double) async -> [CIImage] {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        var anchors: [CIImage] = []
        var times: [Double] = []
        if range.lowerBound > 0.002 { times.append(max(0, range.lowerBound - 0.002)) }
        if range.upperBound < duration - 0.002 { times.append(range.upperBound) }
        for time in times {
            let before = time < range.lowerBound
            generator.requestedTimeToleranceBefore = before ? CMTime(seconds: 0.12, preferredTimescale: 600) : .zero
            generator.requestedTimeToleranceAfter = before ? .zero : CMTime(seconds: 0.12, preferredTimescale: 600)
            if let (frame, actual) = try? await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)),
               !range.contains(actual.seconds) { anchors.append(CIImage(cgImage: frame)) }
        }
        return anchors
    }

    private static func muxPreviewAudio(picture: URL, sound: AVURLAsset, audioTracks: [AVAssetTrack],
                                        preview: CMTimeRange, to output: URL) async throws {
        let picAsset = AVURLAsset(url: picture)
        let composition = AVMutableComposition()
        guard let vTrack = try await picAsset.loadTracks(withMediaType: .video).first,
              let destV = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw SubtitleError("无法合并预览画面。")
        }
        let picDur = try await picAsset.load(.duration)
        try destV.insertTimeRange(CMTimeRange(start: .zero, duration: picDur), of: vTrack, at: .zero)

        let selectedAudio = try await primaryPreviewAudioTracks(audioTracks, in: sound)
        for track in selectedAudio {
            let tRange = try await track.load(.timeRange)
            let aRange = CMTimeRangeGetIntersection(tRange, otherRange: preview)
            guard !aRange.isEmpty else { continue }
            if let destA = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                let offsetInPreview = CMTimeSubtract(aRange.start, preview.start)
                let insertAt = CMTimeCompare(offsetInPreview, .zero) < 0 ? CMTime.zero : offsetInPreview
                try destA.insertTimeRange(aRange, of: track, at: insertAt)
                destA.isEnabled = true
                destA.languageCode = try await track.load(.languageCode)
                destA.extendedLanguageTag = try await track.load(.extendedLanguageTag)
            }
        }

        // Try fast passthrough first; if source audio codec (e.g. Opus) is unsupported in .mov passthrough,
        // automatically fall back to AVAssetExportPresetHighestQuality (AAC transcode) or direct AAC mux.
        func exportWithPreset(_ preset: String, destURL: URL) async throws -> Bool {
            guard let exporter = AVAssetExportSession(asset: composition, presetName: preset),
                  exporter.supportedFileTypes.contains(.mov) else { return false }
            exporter.outputURL = destURL
            exporter.outputFileType = .mov
            await withTaskCancellationHandler(operation: { await exporter.export() }, onCancel: { exporter.cancelExport() })
            try Task.checkCancellation()
            return exporter.status == .completed
        }

        if try await exportWithPreset(AVAssetExportPresetPassthrough, destURL: output) {
            return
        }
        try? FileManager.default.removeItem(at: output)
        if try await exportWithPreset(AVAssetExportPresetHighestQuality, destURL: output) {
            return
        }
        try? FileManager.default.removeItem(at: output)
        try await SubtitleMovieMux.copy(picture: picture, sound: sound, tracks: selectedAudio,
                                        duration: picDur, to: output, timeSlice: preview, forceAAC: true)
    }
}

private enum SubtitleMovieMux {
    private struct Transfer {
        let source: AVAssetReaderTrackOutput
        let target: AVAssetWriterInput
        let isTranscodedAudio: Bool
        var lastEndPTS: CMTime = .zero
        var finished = false
    }

    static func copy(picture: URL, sound: AVURLAsset, tracks: [AVAssetTrack],
                     duration: CMTime, to output: URL,
                     timeSlice: CMTimeRange? = nil, forceAAC: Bool = false) async throws {
        do {
            try await performCopy(picture: picture, sound: sound, tracks: tracks,
                                  duration: duration, to: output,
                                  timeSlice: timeSlice, forceAAC: forceAAC)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if !forceAAC && !tracks.isEmpty {
                try? FileManager.default.removeItem(at: output)
                try await performCopy(picture: picture, sound: sound, tracks: tracks,
                                      duration: duration, to: output,
                                      timeSlice: timeSlice, forceAAC: true)
            } else {
                throw error
            }
        }
    }

    private static func isPassthroughFriendlyAudio(_ format: CMFormatDescription?) -> Bool {
        guard let format else { return true }
        let sub = CMFormatDescriptionGetMediaSubType(format)
        let allowed: [FourCharCode] = [
            kAudioFormatMPEG4AAC,
            kAudioFormatMPEG4AAC_HE,
            kAudioFormatMPEG4AAC_HE_V2,
            kAudioFormatMPEG4AAC_LD,
            kAudioFormatMPEG4AAC_ELD,
            kAudioFormatAppleLossless,
            kAudioFormatLinearPCM,
            kAudioFormatAC3,
            kAudioFormatEnhancedAC3
        ]
        return allowed.contains(sub)
    }

    private static func snappedAACSampleRate(_ raw: Double) -> Double {
        let validRates: [Double] = [8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100, 48000]
        guard raw.isFinite, raw > 0 else { return 44_100 }
        let clamped = min(48_000, max(8_000, raw))
        return validRates.min { abs($0 - clamped) < abs($1 - clamped) } ?? 44_100
    }

    private static func aacTargetParams(for format: CMFormatDescription?) -> (sampleRate: Double, channels: Int, bitrate: Int) {
        var sampleRate: Double = 44_100
        var channels: Int = 2
        if let format, let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
            if asbd.mSampleRate > 0 {
                sampleRate = snappedAACSampleRate(asbd.mSampleRate)
            }
            if asbd.mChannelsPerFrame == 1 {
                channels = 1
            } else if asbd.mChannelsPerFrame >= 2 {
                channels = 2
            }
        }
        let bitrate = min(256_000, max(32_000, min(128_000 * channels, Int(sampleRate) * channels * 3)))
        return (sampleRate, channels, bitrate)
    }

    private static func aacSettings(for format: CMFormatDescription?) -> [String: Any] {
        let p = aacTargetParams(for: format)
        return [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVEncoderBitRateKey: p.bitrate,
            AVSampleRateKey: p.sampleRate,
            AVNumberOfChannelsKey: p.channels
        ]
    }

    private static func performCopy(picture: URL, sound: AVURLAsset, tracks: [AVAssetTrack],
                                    duration: CMTime, to output: URL,
                                    timeSlice: CMTimeRange?, forceAAC: Bool) async throws {
        let rendered = AVURLAsset(url: picture)
        guard let video = try await rendered.loadTracks(withMediaType: .video).first else {
            throw SubtitleError("无法读取修补后的视频画面。")
        }
        let pictureReader = try AVAssetReader(asset: rendered)
        let soundReader = try AVAssetReader(asset: sound)
        if let timeSlice {
            soundReader.timeRange = timeSlice
        }
        let writer = try AVAssetWriter(outputURL: output, fileType: .mov)
        writer.movieTimeScale = 60_000
        defer {
            if pictureReader.status == .reading { pictureReader.cancelReading() }
            if soundReader.status == .reading { soundReader.cancelReading() }
            if writer.status == .writing { writer.cancelWriting() }
        }

        var transfers: [Transfer] = []
        for track in [video] + tracks {
            let isVideo = track.mediaType == .video
            let reader = isVideo ? pictureReader : soundReader
            let format = try await track.load(.formatDescriptions).first
            let transcodeThisAudio = !isVideo && (forceAAC || !isPassthroughFriendlyAudio(format))

            let source: AVAssetReaderTrackOutput
            let target: AVAssetWriterInput
            if transcodeThisAudio {
                let p = aacTargetParams(for: format)
                let pcmSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: p.sampleRate,
                    AVNumberOfChannelsKey: p.channels,
                    AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false,
                    AVLinearPCMIsNonInterleaved: false,
                    AVLinearPCMIsBigEndianKey: false
                ]
                source = AVAssetReaderTrackOutput(track: track, outputSettings: pcmSettings)
                source.alwaysCopiesSampleData = false
                target = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings(for: format))
            } else {
                source = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                source.alwaysCopiesSampleData = false
                target = AVAssetWriterInput(mediaType: track.mediaType, outputSettings: nil, sourceFormatHint: format)
            }
            target.marksOutputTrackAsEnabled = try await track.load(.isEnabled)
            target.languageCode = try await track.load(.languageCode)
            target.extendedLanguageTag = try await track.load(.extendedLanguageTag)
            target.metadata = try await track.load(.metadata)
            if isVideo {
                target.transform = try await track.load(.preferredTransform)
                target.mediaTimeScale = try await track.load(.naturalTimeScale)
            }
            guard reader.canAdd(source), writer.canAdd(target) else {
                throw SubtitleError("无法保留当前视频的原始音轨格式。")
            }
            reader.add(source)
            writer.add(target)
            transfers.append(Transfer(source: source, target: target, isTranscodedAudio: transcodeThisAudio))
        }

        // QuickTime alternate groups make language tracks selectable in Apple players.
        if tracks.count > 1 {
            let movie = AVMovie(url: sound.url, options: nil)
            if let movieTracks = try? await movie.loadTracks(withMediaType: .audio) {
                let groups = Dictionary(grouping: movieTracks) { $0.alternateGroupID }
                for (id, members) in groups where id != 0 && members.count > 1 {
                    let memberIDs = Set(members.map(\.trackID))
                    let inputs = zip(tracks, transfers.dropFirst()).compactMap { track, transfer in
                        memberIDs.contains(track.trackID) ? transfer.target : nil
                    }
                    guard inputs.count > 1 else { continue }
                    let enabled = inputs.filter(\.marksOutputTrackAsEnabled)
                    guard enabled.count <= 1 else {
                        throw SubtitleError("无法保留原视频中设为默认的多条备选音轨。")
                    }
                    let group = AVAssetWriterInputGroup(inputs: inputs, defaultInput: enabled.first)
                    guard writer.canAdd(group) else { throw SubtitleError("无法保留原视频的多语言音轨选项。") }
                    writer.add(group)
                }
            }
        }

        try Task.checkCancellation()
        guard writer.startWriting(), pictureReader.startReading(),
              (tracks.isEmpty || soundReader.startReading()) else {
            throw writer.error ?? pictureReader.error ?? soundReader.error
                ?? SubtitleError("无法封装处理后的画面和原声音轨。")
        }
        writer.startSession(atSourceTime: .zero)
        let sliceOffset = timeSlice?.start ?? .zero
        var remaining = transfers.count
        while remaining > 0 {
            try Task.checkCancellation()
            guard writer.status == .writing else {
                throw writer.error ?? SubtitleError("视频写入已中断。")
            }
            var advanced = false
            for index in transfers.indices where !transfers[index].finished && transfers[index].target.isReadyForMoreMediaData {
                advanced = true
                let transfer = transfers[index]
                if let sample = transfer.source.copyNextSampleBuffer() {
                    let outSample: CMSampleBuffer
                    if transfer.isTranscodedAudio && CMTimeCompare(sliceOffset, .zero) > 0 {
                        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sample)
                        let totalDur = CMSampleBufferGetDuration(sample)
                        if totalDur.isValid && CMTimeCompare(totalDur, .zero) > 0
                            && CMTimeCompare(CMTimeAdd(rawPTS, totalDur), sliceOffset) <= 0 {
                            continue
                        }
                        var sampleTiming = CMSampleTimingInfo()
                        let gotTiming = CMSampleBufferGetSampleTimingInfo(sample, at: 0, timingInfoOut: &sampleTiming)
                        var perSampleDur = (gotTiming == noErr) ? sampleTiming.duration : .invalid
                        if !perSampleDur.isValid || CMTimeCompare(perSampleDur, .zero) <= 0 {
                            var rate: Int32 = 44_100
                            if let fmt = CMSampleBufferGetFormatDescription(sample),
                               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee,
                               asbd.mSampleRate >= 8_000 {
                                rate = Int32(asbd.mSampleRate.rounded())
                            }
                            perSampleDur = CMTime(value: 1, timescale: rate)
                        }
                        let shiftedRaw = CMTimeSubtract(rawPTS, sliceOffset)
                        let pts = max(transfer.lastEndPTS, max(.zero, shiftedRaw))
                        let nSamples = max(1, CMSampleBufferGetNumSamples(sample))
                        let spanDur = (totalDur.isValid && CMTimeCompare(totalDur, .zero) > 0)
                            ? totalDur
                            : CMTimeMultiply(perSampleDur, multiplier: Int32(nSamples))
                        transfers[index].lastEndPTS = CMTimeAdd(pts, spanDur)
                        var timing = CMSampleTimingInfo(duration: perSampleDur,
                                                        presentationTimeStamp: pts, decodeTimeStamp: .invalid)
                        var shifted: CMSampleBuffer?
                        if CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: sample,
                                                                 sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                                                 sampleBufferOut: &shifted) == noErr, let s = shifted {
                            outSample = s
                        } else {
                            outSample = sample
                        }
                    } else {
                        outSample = sample
                    }
                    guard transfer.target.append(outSample) else {
                        throw writer.error ?? SubtitleError("无法写入原始画面或音轨。")
                    }
                } else {
                    transfer.target.markAsFinished()
                    transfers[index].finished = true
                    remaining -= 1
                }
            }
            if !advanced { try await Task.sleep(nanoseconds: 1_000_000) }
        }
        guard pictureReader.status == .completed, (tracks.isEmpty || soundReader.status == .completed) else {
            throw pictureReader.error ?? soundReader.error ?? SubtitleError("画面或原声音轨未完整读取。")
        }
        writer.endSession(atSourceTime: duration)
        await withTaskCancellationHandler(operation: { await writer.finishWriting() },
                                          onCancel: { writer.cancelWriting() })
        try Task.checkCancellation()
        guard writer.status == .completed else {
            throw writer.error ?? SubtitleError("视频写入未完成，请检查可用空间。")
        }
    }
}

private struct SubtitleOriginalMatch {
    let video: AVAssetTrack
    let time: CMTimeRange
    let donorStart: CMTime
    let frameDuration: CMTime
    let transform: CGAffineTransform
    let uprightSize: CGSize
    let rawCrop: CGRect

    static func accepts(_ box: CGRect) -> Bool {
        CGRect(x: 0, y: 0, width: 1, height: 1).contains(box) &&
            box.width > 0 && box.height > 0 && box.height <= 0.34 && box.width * box.height <= 0.25
    }

    static func prepare(input: AVURLAsset, inputInfo: SubtitleInfo, donor: URL,
                        box: CGRect, interval: Range<Double>, donorStart: Double) async throws -> Self {
        guard donor.standardizedFileURL != input.url.standardizedFileURL else {
            throw SubtitleError("请选择加字幕前的原片文件。")
        }
        guard !inputInfo.hdr, max(inputInfo.size.width, inputInfo.size.height) <= 1920.01,
              min(inputInfo.size.width, inputInfo.size.height) <= 1080.01,
              accepts(box), interval.lowerBound >= 0, interval.upperBound <= inputInfo.seconds + 0.001,
              interval.lowerBound < interval.upperBound, donorStart.isFinite, donorStart >= 0 else {
            throw SubtitleError("请选择 1080p 以内的 SDR 视频，收紧字幕选区并确认两段开始时间。")
        }
        let donorInfo = try await SubtitleEngine.inspect(donor)
        let donorAsset = AVURLAsset(url: donor)
        guard !donorInfo.hdr, donorInfo.size == inputInfo.size,
              let source = try await input.loadTracks(withMediaType: .video).first,
              let reference = try await donorAsset.loadTracks(withMediaType: .video).first else {
            throw SubtitleError("原片和待处理视频需要画面尺寸相同，且都是 SDR 视频。")
        }
        let transform = try await source.load(.preferredTransform)
        let size = try await source.load(.naturalSize)
        let referenceTransform = try await reference.load(.preferredTransform)
        let referenceSize = try await reference.load(.naturalSize)
        let sourceRate = try await source.load(.nominalFrameRate)
        let referenceRate = try await reference.load(.nominalFrameRate)
        guard transform == referenceTransform, size == referenceSize,
              sourceRate >= 1, sourceRate <= 60, abs(sourceRate - referenceRate) < 0.005 else {
            throw SubtitleError("原片和待处理视频需要画面方向和帧率一致。")
        }
        let scale: CMTimeScale = 60_000
        let time = CMTimeRange(start: CMTime(seconds: interval.lowerBound, preferredTimescale: scale),
                               end: CMTime(seconds: interval.upperBound, preferredTimescale: scale))
        let donorTime = CMTime(seconds: donorStart, preferredTimescale: scale)
        let frame = CMTime(seconds: 1 / Double(sourceRate), preferredTimescale: scale)
        let donorRange = CMTimeRange(start: donorTime, duration: time.duration)
        let sourceTrackTime = try await source.load(.timeRange)
        let referenceTrackTime = try await reference.load(.timeRange)
        guard sourceTrackTime.containsTimeRange(time), referenceTrackTime.containsTimeRange(donorRange),
              time.duration.seconds >= 3 * frame.seconds - 0.002 else {
            throw SubtitleError("原片需要覆盖整个选段。请核对原片开始时间并至少选择三帧。")
        }
        let natural = CGRect(origin: .zero, size: size)
        let mapped = natural.applying(transform).standardized
        let upright = transform.concatenating(CGAffineTransform(translationX: -mapped.minX, y: -mapped.minY))
        let region = CGRect(x: box.minX * mapped.width, y: box.minY * mapped.height,
                            width: box.width * mapped.width, height: box.height * mapped.height)
        let crop = region.applying(upright.inverted()).standardized.integral.intersection(natural)
        guard crop.width >= 3, crop.height >= 3 else { throw SubtitleError("字幕选区太小。") }
        try verify(source: source, in: input, sourceTime: time, sourceTrackTime: sourceTrackTime,
                   reference: reference, in: donorAsset, referenceTime: donorRange, referenceTrackTime: referenceTrackTime,
                   frame: frame, crop: crop)
        return Self(video: reference, time: time, donorStart: donorTime, frameDuration: frame,
                    transform: upright, uprightSize: mapped.size, rawCrop: crop)
    }

    private static func verify(source: AVAssetTrack, in input: AVAsset, sourceTime: CMTimeRange,
                               sourceTrackTime: CMTimeRange, reference: AVAssetTrack, in donor: AVAsset,
                               referenceTime: CMTimeRange, referenceTrackTime: CMTimeRange,
                               frame: CMTime, crop: CGRect) throws {
        let extra = CMTimeMultiply(frame, multiplier: 2)
        let before = min(extra, min(sourceTime.start - sourceTrackTime.start, referenceTime.start - referenceTrackTime.start))
        let after = min(extra, min(sourceTrackTime.end - sourceTime.end, referenceTrackTime.end - referenceTrackTime.end))
        let contextDuration = before + sourceTime.duration + after
        guard (before + after).seconds >= frame.seconds - 0.002 else {
            throw SubtitleError("选段前后须保留至少一帧未被字幕覆盖的原画，用于对齐核验。")
        }
        let sourceReader = try SubtitleOriginalReader(asset: input, track: source,
            time: CMTimeRange(start: sourceTime.start - before, duration: contextDuration))
        let donorReader = try SubtitleOriginalReader(asset: donor, track: reference,
            time: CMTimeRange(start: referenceTime.start - before, duration: contextDuration))
        defer {
            if sourceReader.reader.status == .reading { sourceReader.reader.cancelReading() }
            if donorReader.reader.status == .reading { donorReader.reader.cancelReading() }
        }
        let detector = SubtitleOriginalPixels(roi: crop)
        var matched = 0, changed = 0, bookends = 0
        while true {
            try Task.checkCancellation()
            let done: Bool = try autoreleasepool {
                guard let left = sourceReader.output.copyNextSampleBuffer() else { return true }
                guard let right = donorReader.output.copyNextSampleBuffer(),
                      let original = CMSampleBufferGetImageBuffer(left),
                      let donor = CMSampleBufferGetImageBuffer(right) else {
                    throw SubtitleError("原片有缺帧。请选择覆盖完整选段的原片。")
                }
                let timestamp = CMSampleBufferGetPresentationTimeStamp(left)
                let offset = timestamp - sourceTime.start
                let donorOffset = CMSampleBufferGetPresentationTimeStamp(right) - referenceTime.start
                guard abs((offset - donorOffset).seconds) <= min(0.008, frame.seconds * 0.16) else {
                    throw SubtitleError("两段视频的帧时间不一致。请核对原片开始时间。")
                }
                let active = sourceTime.containsTime(timestamp)
                let result = detector.compare(original, donor, checkingCrop: !active)
                guard result.matches else {
                    throw SubtitleError("两段视频的可见画面不匹配，或原片不够清晰。请核对起点与原片。")
                }
                if active {
                    matched += 1
                    if result.hasCaption { changed += 1 }
                } else {
                    bookends += 1
                }
                return false
            }
            if done { break }
        }
        guard donorReader.output.copyNextSampleBuffer() == nil,
              sourceReader.reader.status == .completed, donorReader.reader.status == .completed,
              matched >= 3, bookends > 0 else {
            throw SubtitleError("无法核对完整画面和选段前后。请重新选择时间。")
        }
        guard changed * 2 >= matched else {
            throw SubtitleError("未确认选区有可恢复的字幕差异。请确认原片未加字幕，并贴紧字幕框选。")
        }
        if detector.containsRetainedCaption(minimumRun: max(3, Int((0.15 / frame.seconds).rounded(.up)))) {
            throw SubtitleError("原片选段也有持续出现的字幕。请选择加字幕前的原片，或重新核对选段。")
        }
    }

    func composition(from composition: AVMutableComposition, duration: CMTime) throws -> AVVideoComposition {
        guard let original = composition.tracks(withMediaType: .video).first,
              let donorTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw SubtitleError("无法建立原片恢复轨。")
        }
        try donorTrack.insertTimeRange(CMTimeRange(start: donorStart, duration: time.duration), of: video, at: time.start)
        let result = AVMutableVideoComposition()
        result.renderSize = uprightSize
        result.frameDuration = frameDuration
        result.sourceTrackIDForFrameTiming = original.trackID
        func instruction(_ range: CMTimeRange, restored: Bool) -> AVMutableVideoCompositionInstruction {
            let rule = AVMutableVideoCompositionInstruction()
            rule.timeRange = range
            let originalLayer = AVMutableVideoCompositionLayerInstruction(assetTrack: original)
            originalLayer.setTransform(transform, at: range.start)
            rule.layerInstructions = [originalLayer]
            if restored {
                let donor = AVMutableVideoCompositionLayerInstruction(assetTrack: donorTrack)
                donor.setCropRectangle(rawCrop, at: range.start)
                donor.setTransform(transform, at: range.start)
                rule.layerInstructions.insert(donor, at: 0)
            }
            return rule
        }
        let pieces = [CMTimeRange(start: .zero, end: time.start), time, CMTimeRange(start: time.end, end: duration)]
        result.instructions = pieces.enumerated().compactMap { index, range in
            range.isEmpty ? nil : instruction(range, restored: index == 1)
        }
        return result
    }
}

private struct SubtitleOriginalReader {
    let reader: AVAssetReader
    let output: AVAssetReaderTrackOutput

    init(asset: AVAsset, track: AVAssetTrack, time: CMTimeRange) throws {
        reader = try AVAssetReader(asset: asset)
        output = AVAssetReaderTrackOutput(track: track,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw SubtitleError("系统无法读取原片逐帧画面。") }
        reader.add(output)
        reader.timeRange = time
        guard reader.startReading() else { throw reader.error ?? SubtitleError("无法核对原片画面。") }
    }
}

private final class SubtitleOriginalPixels {
    private let roi: CGRect
    private var visibleInBookends: [Bool] = []
    private var currentStrokeRuns: [Int] = []
    private var longestStrokeRuns: [Int] = []
    private let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private let context = CIContext(options: [.cacheIntermediates: false])

    init(roi: CGRect) {
        self.roi = roi
    }

    func containsRetainedCaption(minimumRun: Int) -> Bool {
        longestStrokeRuns.indices.lazy.filter {
            self.longestStrokeRuns[$0] >= minimumRun && !self.visibleInBookends[$0]
        }.prefix(8).count == 8
    }

    func compare(_ original: CVPixelBuffer, _ donor: CVPixelBuffer,
                 checkingCrop: Bool) -> (matches: Bool, hasCaption: Bool) {
        let width = CVPixelBufferGetWidth(original), height = CVPixelBufferGetHeight(original)
        guard width == CVPixelBufferGetWidth(donor), height == CVPixelBufferGetHeight(donor) else {
            return (false, false)
        }
        let scale = min(1, 320 / CGFloat(max(width, height)))
        let w = Int(CGFloat(width) * scale), h = Int(CGFloat(height) * scale)
        guard w >= 3, h >= 3 else { return (false, false) }
        let crop = CGRect(x: roi.minX * scale, y: roi.minY * scale,
                          width: roi.width * scale, height: roi.height * scale).integral
        let margin = crop.insetBy(dx: -4, dy: -4)
        let interior = crop.insetBy(dx: 3, dy: 3)
        func pixels(_ value: CVPixelBuffer) -> [UInt8] {
            let reduced = CIImage(cvPixelBuffer: value).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            var bytes = [UInt8](repeating: 0, count: w * h * 4)
            context.render(reduced, toBitmap: &bytes, rowBytes: w * 4,
                           bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBA8, colorSpace: space)
            return bytes
        }
        let current = pixels(original), clean = pixels(donor)
        if visibleInBookends.isEmpty {
            visibleInBookends = [Bool](repeating: false, count: w * h)
            currentStrokeRuns = [Int](repeating: 0, count: w * h)
            longestStrokeRuns = [Int](repeating: 0, count: w * h)
        }
        guard currentStrokeRuns.count == w * h else { return (false, false) }
        func outlinedBright(_ x: Int, _ y: Int) -> Bool {
            let directions = [(0, 1), (1, 0), (1, 1), (1, -1)]
            for (dx, dy) in directions {
                var left = false, right = false
                for step in 1...4 {
                    let xx = x - step * dx, yy = y - step * dy
                    let x2 = x + step * dx, y2 = y + step * dy
                    if xx >= 0 && yy >= 0 && xx < w && yy < h,
                       clean[(yy * w + xx) * 4 + 1] < 107 { left = true }
                    if x2 >= 0 && y2 >= 0 && x2 < w && y2 < h,
                       clean[(y2 * w + x2) * 4 + 1] < 107 { right = true }
                }
                if left && right { return true }
            }
            return false
        }
        var visible = 0, error = 0, outliers = 0
        var marked = 0, bright = 0, unlikeInk = 0, writtenOnDonor = 0
        var strokePixels: [Int] = []
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                let r = Int(current[i]), g = Int(current[i + 1]), b = Int(current[i + 2])
                let rr = Int(clean[i]), gg = Int(clean[i + 1]), bb = Int(clean[i + 2])
                let difference = (abs(r - rr) + abs(g - gg) + abs(b - bb)) / 3
                let at = CGPoint(x: x, y: y)
                if interior.contains(at) {
                    let pixel = y * w + x
                    let referenceBright = min(rr, gg, bb) >= 148 && max(rr, gg, bb) - min(rr, gg, bb) < 58
                    if checkingCrop {
                        if referenceBright { visibleInBookends[pixel] = true }
                    } else if referenceBright && difference < 36 && min(r, g, b) >= 148 && outlinedBright(x, y) {
                        currentStrokeRuns[pixel] += 1
                        longestStrokeRuns[pixel] = max(longestStrokeRuns[pixel], currentStrokeRuns[pixel])
                    } else {
                        currentStrokeRuns[pixel] = 0
                    }
                }
                if checkingCrop || !margin.contains(at) {
                    visible += 1
                    error += difference
                    if difference >= 15 { outliers += 1 }
                } else if crop.contains(at) && difference >= 35 {
                    marked += 1
                    let neutral = max(r, g, b) - min(r, g, b) < 58
                    if neutral && min(r, g, b) >= 148 && r + g + b > rr + gg + bb + 105 {
                        bright += 1
                        strokePixels.append(y * w + x)
                    } else if !neutral || (min(r, g, b) < 148 && max(r, g, b) > 115) { unlikeInk += 1 }
                    if min(rr, gg, bb) >= 174 && rr + gg + bb > r + g + b + 130 { writtenOnDonor += 1 }
                }
            }
        }
        let aligned = visible > 0 && error * 10 <= visible * 38 && outliers * 100 <= visible * 4
        let caption = marked >= 12 && bright >= 8 && unlikeInk * 100 <= marked * 45
        let donorText = writtenOnDonor > bright && writtenOnDonor * 100 > marked * 32
        guard aligned && !donorText else { return (false, false) }
        guard !checkingCrop else { return (true, false) }
        var strokeBand = [Bool](repeating: false, count: w * h)
        for seed in strokePixels {
            let x = seed % w, y = seed / w
            for yy in max(0, y - 3)...min(h - 1, y + 3) {
                for xx in max(0, x - 3)...min(w - 1, x + 3) where (xx - x) * (xx - x) + (yy - y) * (yy - y) <= 10 {
                    strokeBand[yy * w + xx] = true
                }
            }
        }
        var confirmed = 0, localError = 0
        var localOutliers: Set<Int> = []
        for y in max(0, Int(crop.minY))..<min(h, Int(crop.maxY)) {
            for x in max(0, Int(crop.minX))..<min(w, Int(crop.maxX)) where !strokeBand[y * w + x] {
                let i = (y * w + x) * 4
                let delta = (abs(Int(current[i]) - Int(clean[i])) +
                             abs(Int(current[i + 1]) - Int(clean[i + 1])) +
                             abs(Int(current[i + 2]) - Int(clean[i + 2]))) / 3
                confirmed += 1
                localError += delta
                if delta >= 26 { localOutliers.insert(y * w + x) }
            }
        }
        guard confirmed >= max(12, Int(crop.width * crop.height * 0.08)),
              localError * 10 <= confirmed * 38, localOutliers.count * 100 <= confirmed else { return (false, false) }
        for pixel in localOutliers {
            let x = pixel % w, y = pixel / w
            var neighbors = 0
            for yy in max(0, y - 1)...min(h - 1, y + 1) {
                for xx in max(0, x - 1)...min(w - 1, x + 1) where localOutliers.contains(yy * w + xx) {
                    neighbors += 1
                }
            }
            if neighbors >= 6 { return (false, false) }
        }
        return (true, caption)
    }
}

/// Neural manual repair engine: combines temporal clean-frame borrowing (with local motion compensation)
/// and adaptive-context CoreML MI-GAN + feathered blending. Handles bare strokes, dark/colored backing
/// plates, logos, and full-region targets cleanly without face-overlap or missing-stroke deadlocks.
private final class SubtitleNeuralManualRepair: @unchecked Sendable {
    private typealias ROI = SubtitleAutoV9Engine.ROI

    private let box: CGRect
    private let migan: SubtitleAutoV9Engine.MiganCoreMLEngine?
    private let miganInitError: Swift.Error?
    private let tileCache = SubtitleAutoV9Engine.TileCache()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let anchorImages: [CIImage]
    private var weightCache: [Int: [Float]] = [:]

    init(anchors: [CIImage], box: CGRect, info: SubtitleInfo) throws {
        self.box = box
        self.anchorImages = anchors
        if anchors.isEmpty {
            self.migan = try SubtitleAutoV9Engine.MiganCoreMLEngine()
            self.miganInitError = nil
        } else {
            do {
                self.migan = try SubtitleAutoV9Engine.MiganCoreMLEngine()
                self.miganInitError = nil
            } catch {
                self.migan = nil
                self.miganInitError = error
            }
        }
        for ts in [256, 320, 352, 384, 416, 448, 480, 512] {
            weightCache[ts] = SubtitleAutoV9Engine.makeTileWeight(ts)
        }
        _ = info
    }

    /// Renders top-down RGB bytes from a CIImage for a top-down pixel ROI `[x0..<x1, y0..<y1]`.
    private func renderRGB(_ image: CIImage, roi: ROI, imgW: Int, imgH: Int) -> [UInt8] {
        let bounds = image.extent
        let ciRect = CGRect(
            x: bounds.minX + CGFloat(roi.x0),
            y: bounds.minY + CGFloat(imgH - roi.y1),
            width: CGFloat(roi.w),
            height: CGFloat(roi.h)
        )
        var rgba = [UInt8](repeating: 0, count: roi.w * roi.h * 4)
        context.render(image, toBitmap: &rgba, rowBytes: roi.w * 4,
                       bounds: ciRect, format: .RGBA8, colorSpace: colorSpace)
        var rgb = [UInt8](repeating: 0, count: roi.w * roi.h * 3)
        for p in 0..<(roi.w * roi.h) {
            let s = p * 4, d = p * 3
            rgb[d] = rgba[s]
            rgb[d + 1] = rgba[s + 1]
            rgb[d + 2] = rgba[s + 2]
        }
        return rgb
    }

    private func compositeRGB(_ rgb: [UInt8], roi: ROI, imgH: Int, over base: CIImage) -> CIImage {
        let count = roi.w * roi.h
        var rgba = [UInt8](repeating: 255, count: count * 4)
        for p in 0..<count {
            let s = p * 3, d = p * 4
            rgba[d] = rgb[s]
            rgba[d + 1] = rgb[s + 1]
            rgba[d + 2] = rgb[s + 2]
        }
        let bounds = base.extent
        let ciY = bounds.minY + CGFloat(imgH - roi.y1)
        let patch = CIImage(bitmapData: Data(rgba), bytesPerRow: roi.w * 4,
                            size: CGSize(width: roi.w, height: roi.h),
                            format: .RGBA8, colorSpace: colorSpace)
            .transformed(by: CGAffineTransform(translationX: bounds.minX + CGFloat(roi.x0), y: ciY))
        return patch.composited(over: base)
    }

    func frame(_ image: CIImage, seconds: Double) throws -> CIImage {
        _ = seconds
        let bounds = image.extent
        let imgW = Int(bounds.width.rounded())
        let imgH = Int(bounds.height.rounded())
        guard imgW >= 4, imgH >= 4 else { return image }

        // User selection in top-down pixel coords
        let boxTL = ROI.clamped(
            x0: Int((Double(box.minX) * Double(imgW)).rounded(.down)),
            y0: Int((Double(box.minY) * Double(imgH)).rounded(.down)),
            x1: Int((Double(box.maxX) * Double(imgW)).rounded(.up)),
            y1: Int((Double(box.maxY) * Double(imgH)).rounded(.up)),
            width: imgW, height: imgH
        )
        guard boxTL.w >= 3 && boxTL.h >= 3 else { return image }

        // Search ROI around user box to inspect surrounding clean background & detect backing plates
        let padX = max(36, min(imgW / 5, boxTL.w / 3 + 36))
        let padY = max(32, min(imgH / 5, boxTL.h / 2 + 32))
        let searchROI = ROI.clamped(
            x0: boxTL.x0 - padX, y0: boxTL.y0 - padY,
            x1: boxTL.x1 + padX, y1: boxTL.y1 + padY,
            width: imgW, height: imgH
        )
        let sw = searchROI.w, sh = searchROI.h
        guard sw >= 4 && sh >= 4 else { return image }

        let curSearchRGB = renderRGB(image, roi: searchROI, imgW: imgW, imgH: imgH)
        let curFloat = curSearchRGB.map(Float.init)
        let tbLocal = ROI.clamped(
            x0: boxTL.x0 - searchROI.x0, y0: boxTL.y0 - searchROI.y0,
            x1: boxTL.x1 - searchROI.x0, y1: boxTL.y1 - searchROI.y0,
            width: sw, height: sh
        )

        // Compare against outside anchors if available (and verify background alignment)
        var alignedAnchors: [([UInt8], [(Int, Int)])] = []
        var bestAnchorFloat: [Float]?
        var bestAnchorErr = Double.infinity

        for anc in anchorImages {
            let ancBounds = anc.extent
            guard Int(ancBounds.width.rounded()) == imgW, Int(ancBounds.height.rounded()) == imgH else { continue }
            let ancRGB = renderRGB(anc, roi: searchROI, imgW: imgW, imgH: imgH)
            var bErr = 0, bCnt = 0
            for y in 0..<sh {
                for x in 0..<sw {
                    if x >= tbLocal.x0 && x < tbLocal.x1 && y >= tbLocal.y0 && y < tbLocal.y1 { continue }
                    let o = (y * sw + x) * 3
                    bErr += abs(Int(curSearchRGB[o]) - Int(ancRGB[o])) +
                        abs(Int(curSearchRGB[o + 1]) - Int(ancRGB[o + 1])) +
                        abs(Int(curSearchRGB[o + 2]) - Int(ancRGB[o + 2]))
                    bCnt += 3
                }
            }
            let meanB = bCnt > 0 ? Double(bErr) / Double(bCnt) : 999.0
            if meanB < 22.0 {
                let offsets = computeLocalBlockOffsets(cur: curSearchRGB, ref: ancRGB, tb: tbLocal, w: sw, h: sh)
                alignedAnchors.append((ancRGB, offsets))
                if meanB < bestAnchorErr {
                    bestAnchorErr = meanB
                    bestAnchorFloat = ancRGB.map(Float.init)
                }
            }
        }

        // Step 1: Detect subtitles, colored text, thick dark text, backing plates/capsules inside user box
        let adaptiveDilate = max(2, min(5, min(imgW, imgH) / 150))
        var rawMask = SubtitleAutoV9Engine.detectBoxMask(
            medRGB: curFloat, stdMap: nil, otherMedRGB: bestAnchorFloat,
            w: sw, h: sh, textBox: tbLocal, dilatePx: adaptiveDilate,
            tightGlyphBounds: true
        )

        // Allow detected backing plates / rim halos to extend horizontally for rounded ends while
        // keeping vertical boundaries tight around the user box so hair/lips aren't accidentally absorbed.
        let isBannerShape = boxTL.w >= boxTL.h * 2 && Double(boxTL.w * boxTL.h) / Double(imgW * imgH) <= 0.25
        let marginAllowX = isBannerShape ? 40 : 14
        let marginAllowY = isBannerShape ? 16 : 12
        let limitROI = ROI.clamped(x0: tbLocal.x0 - marginAllowX, y0: tbLocal.y0 - marginAllowY,
                                   x1: tbLocal.x1 + marginAllowX, y1: tbLocal.y1 + marginAllowY, width: sw, height: sh)
        var maskCount = 0
        for y in 0..<sh {
            let row = y * sw
            for x in 0..<sw {
                if x < limitROI.x0 || x >= limitROI.x1 || y < limitROI.y0 || y >= limitROI.y1 {
                    rawMask[row + x] = false
                } else if rawMask[row + x] {
                    maskCount += 1
                }
            }
        }

        // Step 2: Fallback for compact uniform/solid badge or sticker when almost no strokes/plate were found
        let tbArea = max(1, tbLocal.w * tbLocal.h)
        let selAreaRatio = Double(boxTL.w * boxTL.h) / Double(imgW * imgH)
        if selAreaRatio <= 0.16 && maskCount * 100 < tbArea * 20 {
            let plateCheck = detectUniformSolidInSelection(rgb: curSearchRGB, w: sw, h: sh, tb: tbLocal)
            for p in 0..<(sw * sh) where plateCheck[p] {
                let py = p / sw, px = p - py * sw
                if px >= limitROI.x0 && px < limitROI.x1 && py >= limitROI.y0 && py < limitROI.y1 {
                    if !rawMask[p] { rawMask[p] = true; maskCount += 1 }
                }
            }
        }

        // Step 3: If user selected a compact region with very sparse detections (e.g. faint watermark / no-ink / blur),
        // never abort with "未找到亮色字幕笔画": either follow anchor differences or repair the compact selected interior.
        if maskCount < max(16, tbArea / 35) {
            if let ancF = bestAnchorFloat {
                for y in tbLocal.y0..<tbLocal.y1 {
                    for x in tbLocal.x0..<tbLocal.x1 {
                        let p = y * sw + x, o = p * 3
                        let dm = max(abs(curFloat[o] - ancF[o]),
                                     max(abs(curFloat[o + 1] - ancF[o + 1]), abs(curFloat[o + 2] - ancF[o + 2])))
                        if dm > 20.0 { rawMask[p] = true; maskCount += 1 }
                    }
                }
                if maskCount > 0 {
                    rawMask = SubtitleAutoV9Engine.dilateEllipse(rawMask, w: sw, h: sh, k: 7)
                    maskCount = rawMask.filter { $0 }.count
                }
            }
            if maskCount < 16 {
                let areaRatio = Double(boxTL.w * boxTL.h) / Double(imgW * imgH)
                if areaRatio <= 0.25 {
                    let inset = min(2, min(tbLocal.w, tbLocal.h) / 6)
                    for y in (tbLocal.y0 + inset)..<(tbLocal.y1 - inset) {
                        for x in (tbLocal.x0 + inset)..<(tbLocal.x1 - inset) {
                            rawMask[y * sw + x] = true
                        }
                    }
                    maskCount = rawMask.filter { $0 }.count
                } else {
                    return image
                }
            }
        }

        guard maskCount > 0 else { return image }

        // Step 4: Temporal clean-frame borrowing (ONLY if anchor actually differs significantly inside mask!)
        var workingSearchRGB = curSearchRGB
        var remainingMask = rawMask
        var anyTemporal = false
        let maskIndices = (0..<(sw * sh)).filter { rawMask[$0] }
        if !alignedAnchors.isEmpty && !maskIndices.isEmpty {
            let dilM = SubtitleAutoV9Engine.dilateBox(rawMask, w: sw, h: sh, k: 9)
            let ringIdx = (0..<(sw * sh)).filter { dilM[$0] && !rawMask[$0] }
            let cols = (sw + 31) / 32
            for (ancRGB, offsets) in alignedAnchors {
                guard !ringIdx.isEmpty else { break }

                // Verify anchor is actually clean inside the masked interior (not holding the same bar/text!)
                var interiorChanged = 0, interiorDiffSum = 0
                for p in maskIndices {
                    let x = p % sw, y = p / sw
                    let (dx, dy) = offsets[(y / 32) * cols + (x / 32)]
                    let rx = x + dx, ry = y + dy
                    guard rx >= 0, rx < sw, ry >= 0, ry < sh else { continue }
                    let a = p * 3, b = (ry * sw + rx) * 3
                    let diff = (abs(Int(curSearchRGB[a]) - Int(ancRGB[b])) +
                                abs(Int(curSearchRGB[a + 1]) - Int(ancRGB[b + 1])) +
                                abs(Int(curSearchRGB[a + 2]) - Int(ancRGB[b + 2]))) / 3
                    interiorDiffSum += diff
                    if diff >= 18 { interiorChanged += 1 }
                }
                let meanInteriorDiff = Double(interiorDiffSum) / Double(maskIndices.count)
                let changedFrac = Double(interiorChanged) / Double(maskIndices.count)
                let isHeavyPlateMask = maskIndices.count * 100 >= tbArea * 45
                if isHeavyPlateMask {
                    guard meanInteriorDiff >= 18.0 && changedFrac >= 0.60 else { continue }
                } else {
                    guard meanInteriorDiff >= 16.0 || changedFrac >= 0.35 else { continue }
                }

                var ringErr = 0, ringCnt = 0, ringGood = 0
                for p in ringIdx {
                    let x = p % sw, y = p / sw
                    let (dx, dy) = offsets[(y / 32) * cols + (x / 32)]
                    let rx = x + dx, ry = y + dy
                    guard rx >= 0, rx < sw, ry >= 0, ry < sh else { continue }
                    let a = p * 3, b = (ry * sw + rx) * 3
                    let pxDiff = abs(Int(curSearchRGB[a]) - Int(ancRGB[b])) +
                        abs(Int(curSearchRGB[a + 1]) - Int(ancRGB[b + 1])) +
                        abs(Int(curSearchRGB[a + 2]) - Int(ancRGB[b + 2]))
                    ringErr += pxDiff
                    if pxDiff < 30 { ringGood += 1 }
                    ringCnt += 3
                }
                let goodFrac = ringIdx.isEmpty ? 0.0 : Double(ringGood) / Double(ringIdx.count)
                guard ringCnt >= 18, (Double(ringErr) / Double(ringCnt) < 8.0 || goodFrac >= 0.65) else { continue }

                // Check each masked pixel locally so moving scene foreground objects aren't ghosted
                let rBand = max(2, min(6, min(imgW, imgH) / 140))
                var filled = [Bool](repeating: false, count: sw * sh)
                for p in 0..<(sw * sh) where remainingMask[p] {
                    let x = p % sw, y = p / sw
                    let (dx, dy) = offsets[(y / 32) * cols + (x / 32)]
                    let rx = x + dx, ry = y + dy
                    guard rx >= 0, rx < sw, ry >= 0, ry < sh else { continue }
                    var locCost = 0, locSamples = 0
                    for oy in [-rBand * 3, 0, rBand * 3] {
                        for ox in [-rBand * 3, 0, rBand * 3] {
                            let x1 = x + ox, y1 = y + oy, x2 = rx + ox, y2 = ry + oy
                            guard min(x1, x2) >= 0, max(x1, x2) < sw, min(y1, y2) >= 0, max(y1, y2) < sh,
                                  !rawMask[y1 * sw + x1] else { continue }
                            let q1 = (y1 * sw + x1) * 3, q2 = (y2 * sw + x2) * 3
                            locCost += abs(Int(curSearchRGB[q1]) - Int(ancRGB[q2])) +
                                abs(Int(curSearchRGB[q1 + 1]) - Int(ancRGB[q2 + 1])) +
                                abs(Int(curSearchRGB[q1 + 2]) - Int(ancRGB[q2 + 2]))
                            locSamples += 3
                        }
                    }
                    if locSamples >= 9 && Double(locCost) / Double(locSamples) < 12.0 {
                        let q = (ry * sw + rx) * 3, d = p * 3
                        workingSearchRGB[d] = ancRGB[q]
                        workingSearchRGB[d + 1] = ancRGB[q + 1]
                        workingSearchRGB[d + 2] = ancRGB[q + 2]
                        filled[p] = true
                        remainingMask[p] = false
                        anyTemporal = true
                    }
                }
                if anyTemporal {
                    // Blend edges of temporal patch smoothly
                    let edge = SubtitleAutoV9Engine.erodeBox(filled, w: sw, h: sh, k: 3)
                    for p in 0..<(sw * sh) where filled[p] && !edge[p] {
                        let d = p * 3
                        workingSearchRGB[d] = UInt8((Int(curSearchRGB[d]) + Int(workingSearchRGB[d]) * 2) / 3)
                        workingSearchRGB[d + 1] = UInt8((Int(curSearchRGB[d + 1]) + Int(workingSearchRGB[d + 1]) * 2) / 3)
                        workingSearchRGB[d + 2] = UInt8((Int(curSearchRGB[d + 2]) + Int(workingSearchRGB[d + 2]) * 2) / 3)
                    }
                }
            }
        }

        // Compute remaining hole bounds in full-image top-down coordinates
        var remMinX = sw, remMaxX = -1, remMinY = sh, remMaxY = -1
        for y in 0..<sh {
            let row = y * sw
            for x in 0..<sw where remainingMask[row + x] {
                if x < remMinX { remMinX = x }; if x > remMaxX { remMaxX = x }
                if y < remMinY { remMinY = y }; if y > remMaxY { remMaxY = y }
            }
        }

        if remMaxX < remMinX {
            // 100% cleanly restored by temporal reference frames!
            return anyTemporal ? compositeRGB(workingSearchRGB, roi: searchROI, imgH: imgH, over: image) : image
        }

        // Step 5: Adaptive-Context CoreML MI-GAN + Exact TileCache + Feathered Blending
        guard let migan else {
            throw miganInitError ?? SubtitleError("智能去字幕 AI 模型需要 iOS 18.1 或更高版本系统，请先升级系统或提供无字幕原片。")
        }

        let hx0 = searchROI.x0 + remMinX, hx1 = searchROI.x0 + remMaxX + 1
        let hy0 = searchROI.y0 + remMinY, hy1 = searchROI.y0 + remMaxY + 1
        let T = SubtitleAutoV9Engine.adaptiveTileSize(holeW: hx1 - hx0, holeH: hy1 - hy0, imgW: imgW, imgH: imgH)
        let ctxMargin = max(32, min(T / 4, (hy1 - hy0) / 2 + 24))
        let xsList = SubtitleAutoV9Engine.makeEvenStarts(hx0, hx1, limit: imgW, tsz: T, margin: ctxMargin)
        let ysList = SubtitleAutoV9Engine.makeEvenStarts(hy0, hy1, limit: imgH, tsz: T, margin: ctxMargin)
        let ux0 = xsList.first!, ux1 = xsList.last! + T
        let uy0 = ysList.first!, uy1 = ysList.last! + T
        let unionROI = ROI.clamped(x0: ux0, y0: uy0, x1: ux1, y1: uy1, width: imgW, height: imgH)
        let uw = unionROI.w, uh = unionROI.h
        guard uw >= T && uh >= T else { return image }

        var unionOrigRGB = renderRGB(image, roi: unionROI, imgW: imgW, imgH: imgH)
        if anyTemporal {
            // Splice temporally filled pixels inside searchROI into unionOrigRGB
            let ix0 = max(unionROI.x0, searchROI.x0), iy0 = max(unionROI.y0, searchROI.y0)
            let ix1 = min(unionROI.x1, searchROI.x1), iy1 = min(unionROI.y1, searchROI.y1)
            for y in iy0..<iy1 {
                for x in ix0..<ix1 {
                    let sp = (y - searchROI.y0) * sw + (x - searchROI.x0)
                    if rawMask[sp] && !remainingMask[sp] {
                        let up = (y - unionROI.y0) * uw + (x - unionROI.x0)
                        unionOrigRGB[up * 3] = workingSearchRGB[sp * 3]
                        unionOrigRGB[up * 3 + 1] = workingSearchRGB[sp * 3 + 1]
                        unionOrigRGB[up * 3 + 2] = workingSearchRGB[sp * 3 + 2]
                    }
                }
            }
        }

        let w2d = weightCache[T] ?? SubtitleAutoV9Engine.makeTileWeight(T)
        var acc = [Float](repeating: 0, count: uw * uh * 3)
        var wacc = [Float](repeating: 0, count: uw * uh)

        // Map remainingMask into unionROI space
        var remUnion = [Bool](repeating: false, count: uw * uh)
        let ix0 = max(unionROI.x0, searchROI.x0), iy0 = max(unionROI.y0, searchROI.y0)
        let ix1 = min(unionROI.x1, searchROI.x1), iy1 = min(unionROI.y1, searchROI.y1)
        for y in iy0..<iy1 {
            for x in ix0..<ix1 {
                if remainingMask[(y - searchROI.y0) * sw + (x - searchROI.x0)] {
                    remUnion[(y - unionROI.y0) * uw + (x - unionROI.x0)] = true
                }
            }
        }

        for ty0 in ysList {
            for tx0 in xsList {
                var holeSum = 0
                var thole = [Bool](repeating: false, count: T * T)
                var patchRGB = [UInt8](repeating: 0, count: T * T * 3)
                for y in 0..<T {
                    let uy = ty0 + y - unionROI.y0
                    let dstRow = y * T
                    let srcRow = uy * uw + (tx0 - unionROI.x0)
                    for x in 0..<T {
                        if remUnion[srcRow + x] {
                            thole[dstRow + x] = true
                            holeSum += 1
                        }
                    }
                    let sOff = srcRow * 3
                    let dOff = dstRow * 3
                    for c in 0..<(T * 3) {
                        patchRGB[dOff + c] = unionOrigRGB[sOff + c]
                    }
                }
                if holeSum == 0 { continue }

                let key = SubtitleAutoV9Engine.TileCache.makeKey(tx0: tx0, ty0: ty0, T: T, holeSum: holeSum, thole: thole)
                @inline(__always)
                func accumulateTile<TVal>(_ buf: [TVal], _ toFloat: (TVal) -> Float) {
                    let ax0 = tx0 - unionROI.x0, ay0 = ty0 - unionROI.y0
                    for y in 0..<T {
                        let dstRow = (ay0 + y) * uw + ax0
                        let srcRow = y * T
                        for x in 0..<T {
                            let wVal = w2d[srcRow + x]
                            wacc[dstRow + x] += wVal
                            let ds = (dstRow + x) * 3
                            let ss = (srcRow + x) * 3
                            acc[ds] += toFloat(buf[ss]) * wVal
                            acc[ds + 1] += toFloat(buf[ss + 1]) * wVal
                            acc[ds + 2] += toFloat(buf[ss + 2]) * wVal
                        }
                    }
                }

                if let cachedU8 = tileCache.lookup(key, patchRGB: patchRGB, thole: thole) {
                    accumulateTile(cachedU8) { Float($0) }
                } else {
                    let ran = try migan.runTile(rgbPatch: patchRGB, hole: thole, tileSize: T)
                    let dilHole = SubtitleAutoV9Engine.dilateBox(thole, w: T, h: T, k: 13)
                    var ringIdx: [Int] = []
                    ringIdx.reserveCapacity(T * 12)
                    for p in 0..<(T * T) where dilHole[p] && !thole[p] { ringIdx.append(p) }
                    if !ringIdx.isEmpty {
                        var curRingBytes: [UInt8] = []
                        curRingBytes.reserveCapacity(ringIdx.count * 3)
                        for p in ringIdx {
                            let o = p * 3
                            curRingBytes.append(patchRGB[o])
                            curRingBytes.append(patchRGB[o + 1])
                            curRingBytes.append(patchRGB[o + 2])
                        }
                        let u8Tile = ran.map { UInt8(min(255, max(0, Int($0 + 0.5)))) }
                        tileCache.store(key, thole: thole, ringIdx: ringIdx, ringVals: curRingBytes, restored: u8Tile)
                    }
                    accumulateTile(ran) { $0 }
                }
            }
        }

        var resUnionRGB = unionOrigRGB
        let localUnionROI = ROI(x0: 0, y0: 0, x1: uw, y1: uh)
        SubtitleAutoV9Engine.blendFeatheredPatch(
            resRGB: &resUnionRGB, origRGB: unionOrigRGB, imgW: uw, imgH: uh,
            compMaskLocal: remUnion, roi: localUnionROI,
            acc: acc, wacc: wacc, ux0: 0, uy0: 0, uw: uw, uh: uh, featherPx: 5
        )
        return compositeRGB(resUnionRGB, roi: unionROI, imgH: imgH, over: image)
    }

    /// Detects an empty solid/translucent dark or colored bar inside manual selection when no text glyphs remain.
    private func detectUniformSolidInSelection(rgb: [UInt8], w: Int, h: Int, tb: ROI) -> [Bool] {
        var mask = [Bool](repeating: false, count: w * h)
        var bgRs: [Int] = [], bgGs: [Int] = [], bgBs: [Int] = []
        for y in 0..<h {
            for x in 0..<w where y < 4 || y >= h - 4 || x < 4 || x >= w - 4 {
                let o = (y * w + x) * 3
                bgRs.append(Int(rgb[o])); bgGs.append(Int(rgb[o + 1])); bgBs.append(Int(rgb[o + 2]))
            }
        }
        guard !bgRs.isEmpty else { return mask }
        bgRs.sort(); bgGs.sort(); bgBs.sort()
        let bgR = bgRs[bgRs.count / 2], bgG = bgGs[bgGs.count / 2], bgB = bgBs[bgBs.count / 2]

        var bins: [Int: (cnt: Int, sr: Int, sg: Int, sb: Int)] = [:]
        // Sample center sub-strip when wide so centered narrower capsules aren't missed
        let cX0 = tb.w >= 90 ? (tb.x0 + tb.w / 4) : tb.x0
        let cX1 = tb.w >= 90 ? (tb.x1 - tb.w / 4) : tb.x1
        let cY0 = tb.y0 + tb.h / 6, cY1 = max(cY0 + 1, tb.y1 - tb.h / 6)
        for y in cY0..<cY1 {
            for x in cX0..<cX1 {
                let o = (y * w + x) * 3
                let r = Int(rgb[o]), g = Int(rgb[o + 1]), b = Int(rgb[o + 2])
                let key = ((r >> 5) << 6) | ((g >> 5) << 3) | (b >> 5)
                var cur = bins[key] ?? (0, 0, 0, 0)
                cur.cnt += 1; cur.sr += r; cur.sg += g; cur.sb += b
                bins[key] = cur
            }
        }
        let sampleArea = max(1, (cX1 - cX0) * (cY1 - cY0))
        guard let dom = bins.values.max(by: { $0.cnt < $1.cnt }),
              dom.cnt * 3 >= sampleArea else { return mask }
        let dr = dom.sr / dom.cnt, dg = dom.sg / dom.cnt, db = dom.sb / dom.cnt
        let distFromOuter = max(abs(dr - bgR), max(abs(dg - bgG), abs(db - bgB)))
        guard distFromOuter >= 22 || (dr < 48 && dg < 48 && db < 48) else { return mask }

        var raw = [Bool](repeating: false, count: w * h)
        for y in max(0, tb.y0 - 2)..<min(h, tb.y1 + 2) {
            for x in max(0, tb.x0 - 4)..<min(w, tb.x1 + 4) {
                let o = (y * w + x) * 3
                let d = max(abs(Int(rgb[o]) - dr), max(abs(Int(rgb[o + 1]) - dg), abs(Int(rgb[o + 2]) - db)))
                if d <= 26 { raw[y * w + x] = true }
            }
        }
        raw = SubtitleAutoV9Engine.morphCloseBox(raw, w: w, h: h, k: 5)
        // Keep only components overlapping center horizontal band of selection
        let cc = SubtitleAutoV9Engine.connectedComponents(mask: raw, w: w, h: h)
        var keepLabel = Set<Int32>()
        for y in cY0..<cY1 {
            for x in cX0..<cX1 {
                let lb = cc.labels[y * w + x]
                if lb > 0 && cc.stats[Int(lb)].area >= 64 { keepLabel.insert(lb) }
            }
        }
        for p in 0..<(w * h) where keepLabel.contains(cc.labels[p]) { mask[p] = true }
        return SubtitleAutoV9Engine.dilateEllipse(mask, w: w, h: h, k: 9)
    }

    private func computeLocalBlockOffsets(cur: [UInt8], ref: [UInt8], tb: ROI, w: Int, h: Int) -> [(Int, Int)] {
        var offsets: [(Int, Int)] = []
        for top in stride(from: 0, to: h, by: 32) {
            for left in stride(from: 0, to: w, by: 32) {
                var best = Int.max, choice = (0, 0)
                var samples: [Int] = []
                for y in stride(from: top + 2, to: min(top + 32, h), by: 4) {
                    for x in stride(from: left + 2, to: min(left + 32, w), by: 4) {
                        if !(x >= tb.x0 && x < tb.x1 && y >= tb.y0 && y < tb.y1) {
                            samples.append(y * w + x)
                        }
                    }
                }
                if samples.isEmpty {
                    for y in stride(from: top + 2, to: min(top + 32, h), by: 4) {
                        for x in stride(from: left + 2, to: min(left + 32, w), by: 4) {
                            samples.append(y * w + x)
                        }
                    }
                }
                func consider(_ dx: Int, _ dy: Int) {
                    var error = 0, count = 0
                    for i in samples {
                        let x = i % w + dx, y = i / w + dy
                        guard x >= 0, x < w, y >= 0, y < h else { continue }
                        error += min(64, abs(Int(cur[i * 3 + 1]) - Int(ref[(y * w + x) * 3 + 1])))
                        count += 1
                    }
                    guard count >= max(4, samples.count / 2) else { return }
                    let score = error * 12 / count + abs(dx) + abs(dy)
                    if score < best { best = score; choice = (dx, dy) }
                }
                for dy in -4...4 {
                    for dx in -4...4 { consider(dx, dy) }
                }
                if best > 65 {
                    let local = choice, localScore = best
                    for dy in stride(from: -16, through: 16, by: 4) {
                        for dx in stride(from: -20, through: 20, by: 4) { consider(dx, dy) }
                    }
                    let coarse = choice
                    for dy in (coarse.1 - 2)...(coarse.1 + 2) {
                        for dx in (coarse.0 - 2)...(coarse.0 + 2) { consider(dx, dy) }
                    }
                    if best + 12 >= localScore { choice = local }
                }
                offsets.append(choice)
            }
        }
        return offsets
    }
}

/// Owns only files created by this tool. External input is always borrowed.
struct SubtitleFiles {
    private var imported: URL?
    private var originalName: String?
    private var useOriginal = true
    private(set) var cleanReference: URL?
    private(set) var cleanReferenceName: String?
    var preview: URL?
    var result: URL?

    func source(fallback: URL?) -> URL? { imported ?? (useOriginal ? fallback : nil) }

    func displayName(fallback: URL?, name: String) -> String? {
        guard let url = source(fallback: fallback) else { return nil }
        if let originalName { return originalName }
        let supplied = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return supplied.isEmpty ? url.lastPathComponent : supplied
    }

    mutating func discardOutputs() {
        for file in [preview, result].compactMap({ $0 }) { try? FileManager.default.removeItem(at: file) }
        preview = nil; result = nil
    }

    mutating func beginReplacement() {
        discardOutputs()
        useOriginal = false
        discardCleanReference()
        if let imported { try? FileManager.default.removeItem(at: imported) }
        imported = nil; originalName = nil
    }

    mutating func selectOwned(_ url: URL, originalName: String) {
        imported = url; self.originalName = originalName
    }

    mutating func detachSession() -> Self {
        let retired = self
        self = Self(useOriginal: false)
        return retired
    }

    mutating func selectCleanReference(_ url: URL, name: String) {
        discardCleanReference()
        cleanReference = url
        cleanReferenceName = name
    }

    mutating func discardCleanReference() {
        discardOutputs()
        if let cleanReference { try? FileManager.default.removeItem(at: cleanReference) }
        cleanReference = nil
        cleanReferenceName = nil
    }
}

#if os(iOS)
import AVKit
import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import UIKit

@MainActor
private final class SubtitleKeepAlive {
    private static var activeCount = 0
    private final class Token: @unchecked Sendable {
        private let lock = NSLock()
        private var taskID: UIBackgroundTaskIdentifier = .invalid
        private var expired = false
        private var released = false
        func store(_ id: UIBackgroundTaskIdentifier) -> UIBackgroundTaskIdentifier {
            var obsolete: UIBackgroundTaskIdentifier = .invalid
            lock.lock()
            if expired { obsolete = id } else { taskID = id }
            lock.unlock()
            return obsolete
        }
        func takeTaskID() -> UIBackgroundTaskIdentifier {
            lock.lock(); expired = true; let id = taskID; taskID = .invalid; lock.unlock(); return id
        }
        func markReleased() -> Bool {
            lock.lock(); defer { lock.unlock() }; guard !released else { return false }; released = true; return true
        }
    }
    private let token = Token()
    static func begin(name: String) -> SubtitleKeepAlive { SubtitleKeepAlive(name: name) }
    private init(name: String) {
        let token = self.token
        Self.activeCount += 1
        UIApplication.shared.isIdleTimerDisabled = true
        let id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            let expiredID = token.takeTaskID()
            if expiredID != .invalid { UIApplication.shared.endBackgroundTask(expiredID) }
            Task { @MainActor [weak self] in self?.releaseIdleAndCounter(using: token) }
        }
        let obsolete = token.store(id)
        if obsolete != .invalid { UIApplication.shared.endBackgroundTask(obsolete) }
    }
    func end() {
        let id = token.takeTaskID()
        if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
        releaseIdleAndCounter(using: token)
    }
    private func releaseIdleAndCounter(using token: Token) {
        guard token.markReleased() else { return }
        if Self.activeCount > 0 {
            Self.activeCount -= 1
            if Self.activeCount == 0 { UIApplication.shared.isIdleTimerDisabled = false }
        }
    }
}

private enum SubtitlePhotoSaveError: LocalizedError, Equatable {
    case unreadable, permissionDenied, restricted, failed(String?)
    var errorDescription: String? {
        switch self {
        case .unreadable: return "生成的视频文件无法读取，请重新生成后再保存。"
        case .permissionDenied: return "没有添加到相册的权限。请在 iPhone“设置”中允许“自媒体助手”添加照片后重试。"
        case .restricted: return "当前设备受系统限制，无法保存到相册。"
        case .failed(let detail):
            if let detail, !detail.isEmpty {
                return "保存到相册失败（\(detail)），请检查剩余空间后重试。"
            }
            return "保存到相册失败，请检查剩余空间后重试。"
        }
    }
}

private func saveProcessedVideoToPhotoLibrary(_ fileURL: URL) async throws {
    guard fileURL.isFileURL, FileManager.default.isReadableFile(atPath: fileURL.path) else {
        throw SubtitlePhotoSaveError.unreadable
    }
    let authorization = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
    switch authorization {
    case .authorized, .limited: break
    case .restricted: throw SubtitlePhotoSaveError.restricted
    default: throw SubtitlePhotoSaveError.permissionDenied
    }
    do {
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .video, fileURL: fileURL, options: nil)
        }
    } catch {
        let detail = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        throw SubtitlePhotoSaveError.failed(detail.isEmpty ? nil : detail)
    }
}

private final class SubtitleSessionLifecycle: ObservableObject {
    var activeTask: Task<Void, Never>?
    var saveTask: Task<Void, Never>?
    var filesSnapshot = SubtitleFiles()

    deinit {
        let pending = activeTask
        let pendingSave = saveTask
        pending?.cancel()
        var retired = filesSnapshot.detachSession()
        Task.detached {
            _ = await pending?.result
            _ = await pendingSave?.result
            retired.beginReplacement()
        }
    }
}

struct SubtitleTools: View {
    let source: URL?
    var sourceName: String = ""
    var onBusyChange: ((Bool) -> Void)? = nil
    let onSave: (URL, String, String) throws -> Void
    @Environment(\.openURL) private var openURL
    @StateObject private var lifecycle = SubtitleSessionLifecycle()
    @State private var files = SubtitleFiles()
    @State private var info: SubtitleInfo?
    @State private var photo: UIImage?
    @State private var start = 0.0
    @State private var end = 0.0
    private enum ModeTab: Hashable { case auto, manual, soft }
    @State private var box = CGRect(x: 0.08, y: 0.72, width: 0.84, height: 0.17)
    @State private var draggingBox = false
    @GestureState private var isBoxDragActive = false
    @State private var modeTab: ModeTab = .auto
    @State private var autoOptions = SubtitleAutoV9Engine.AutoOptions.default
    @State private var previewBoxes: [SubtitleAutoV9Engine.PreviewOverlayBox] = []
    @State private var picker = false
    @State private var albumSelection: PhotosPickerItem?
    @State private var pickCleanReference = false
    @State private var cleanReferenceSeconds = 0.0
    @State private var cleanReferenceStart = 0.0
    @State private var status = ""
    @State private var progressValue: Double?
    @State private var task: Task<Void, Never>?
    @State private var busy = false
    @State private var player: AVPlayer?
    private var previewURL: URL? { files.preview }
    private var resultURL: URL? { files.result }
    @State private var saved = false
    @State private var savedToPhotos = false
    @State private var savingToPhotos = false
    @State private var photoPermissionDenied = false
    @State private var previewWarning: String?
    @State private var token = UUID()
    private var current: URL? { files.source(fallback: source) }
    private var currentName: String? { files.displayName(fallback: source, name: sourceName) }
    private var settings: Settings {
        Settings(url: current, modeTab: modeTab, autoOptions: autoOptions, region: box, start: start, end: end,
                 cleanReference: files.cleanReference, cleanReferenceStart: cleanReferenceStart)
    }
    private struct Settings: Equatable {
        let url: URL?
        let modeTab: ModeTab
        let autoOptions: SubtitleAutoV9Engine.AutoOptions
        let region: CGRect
        let start: Double
        let end: Double
        let cleanReference: URL?
        let cleanReferenceStart: Double
    }
    private struct Frame: Equatable { let url: URL?; let time: Double }
    private enum VideoSelection {
        case file(URL)
        case album(PhotosPickerItem)
    }

    private var canExportFull: Bool {
        canProcess && previewWarning == nil && !(modeTab == .manual && files.cleanReference != nil && previewURL == nil)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let info {
                    HStack(spacing: 10) {
                        Image(systemName: "film.fill")
                            .font(.title3)
                            .foregroundStyle(.blue)
                            .frame(width: 36, height: 36)
                            .background(Color.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(currentName ?? "已选视频").font(.subheadline.weight(.semibold)).lineLimit(1)
                            Text("\(Int(info.size.width))×\(Int(info.size.height)) · \(info.seconds, specifier: "%.1f") 秒").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(12)
                    .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 14))
                    MovieSourceButtons(albumSelection: $albumSelection) {
                        pickCleanReference = false
                        picker = true
                    }.disabled(busy)

                    if let player {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Label(resultURL == nil ? "第 3 步 · 预览片段" : "第 3 步 · 处理完成", systemImage: resultURL == nil ? "play.rectangle" : "checkmark.seal.fill")
                                    .font(.headline)
                                    .foregroundStyle(resultURL == nil ? Color.primary : Color.green)
                                Spacer()
                                Button(resultURL == nil ? "从头播放预览" : "从头播放完整视频") {
                                    activatePlaybackAudioSession()
                                    player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { ready in
                                        if ready { player.play() }
                                    }
                                }.buttonStyle(.bordered)
                            }
                            VideoPlayer(player: player)
                                .frame(height: 230)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                        }
                        .padding(12)
                        .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 16))
                    }

                    if resultURL == nil {
                        VStack(alignment: .leading, spacing: 12) {
                            Label("第 2 步 · 设置去字幕范围", systemImage: "slider.horizontal.3")
                                .font(.headline)
                            controls(info).disabled(busy)
                        }
                        .padding(14)
                        .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 16))
                    } else {
                        DisclosureGroup("重新调整参数 / 换档位再试") {
                            VStack(alignment: .leading, spacing: 12) {
                                controls(info).disabled(busy)
                            }
                            .padding(.top, 8)
                        }
                        .padding(14)
                        .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 16))
                    }
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 10) {
                            Image(systemName: "wand.and.stars")
                                .font(.title2)
                                .foregroundStyle(.blue)
                                .frame(width: 44, height: 44)
                                .background(Color.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                            VStack(alignment: .leading, spacing: 3) {
                                Text("第 1 步 · 选择需要去字幕的视频").font(.headline)
                                Text("选好视频后，直接点击「生成完整视频」即可完成；也可先框选区域或生成 4 秒预览。").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        MovieSourceButtons(albumSelection: $albumSelection) {
                            pickCleanReference = false
                            picker = true
                        }.disabled(busy)
                    }
                    .padding(16)
                    .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 16))
                    if busy {
                        ProgressView("正在读取视频…")
                            .frame(maxWidth: .infinity)
                            .padding()
                            .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 14))
                    }
                    if !status.isEmpty {
                        Text(status).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("subtitleStatus")
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 12))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding()
        }
        .scrollDisabled(draggingBox)
        .onChange(of: isBoxDragActive) { _, active in
            if !active { draggingBox = false }
        }
        .safeAreaInset(edge: .bottom) {
            if info != nil {
                VStack(alignment: .leading, spacing: 10) {
                    if !status.isEmpty {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("subtitleStatus")
                    }
                    if busy {
                        HStack(spacing: 12) {
                            if let progressValue {
                                ProgressView(value: progressValue)
                            } else {
                                ProgressView()
                            }
                            Button("取消处理") {
                                status = "正在取消处理…"
                                task?.cancel()
                            }
                            .buttonStyle(.bordered)
                        }
                    } else if let resultURL {
                        VStack(spacing: 8) {
                            Button {
                                saveResultToPhotos(resultURL)
                            } label: {
                                Label(savingToPhotos ? "正在保存到相册…" : (savedToPhotos ? "已保存到相册" : "保存到相册"), systemImage: savedToPhotos ? "checkmark.circle.fill" : "square.and.arrow.down")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(savingToPhotos || savedToPhotos)

                            if photoPermissionDenied {
                                Button("打开系统设置授权相册") {
                                    if let url = URL(string: UIApplication.openSettingsURLString) {
                                        openURL(url)
                                    }
                                }
                                .font(.caption)
                            }

                            HStack(spacing: 10) {
                                Button(saved ? "已保存到记录" : "保存到记录") {
                                    do {
                                        guard let currentName else { throw SubtitleError("请重新选择原视频。") }
                                        try onSave(resultURL, "去字幕视频", currentName)
                                        saved = true
                                        status = "视频已保存到记录。"
                                    } catch { status = error.localizedDescription }
                                }
                                .disabled(saved)
                                .buttonStyle(.bordered)
                                .frame(maxWidth: .infinity)

                                ShareLink(item: resultURL) {
                                    Label("导出视频副本", systemImage: "square.and.arrow.up")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                    } else {
                        HStack(spacing: 10) {
                            Button("生成连续预览") { run(preview: true) }
                                .buttonStyle(.bordered)
                                .disabled(!canProcess)
                            Button("生成完整视频") { run(preview: false) }
                                .buttonStyle(.borderedProminent)
                                .disabled(!canExportFull)
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.ultraThinMaterial)
                .overlay(alignment: .top) { Divider() }
            }
        }
        .navigationTitle("视频去字幕").navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $picker, allowedContentTypes: [.movie]) { result in
            do {
                let url = try result.get()
                if pickCleanReference { importCleanReference(url) }
                else { importPicked(.file(url)) }
            }
            catch { if (error as NSError).code != NSUserCancelledError { status = error.localizedDescription } }
        }
        .onChange(of: albumSelection) { item in
            guard let item else { return }
            albumSelection = nil
            importPicked(.album(item))
        }
        .onChange(of: modeTab) { newMode in
            draggingBox = false
            guard let info else { return }
            if newMode == .auto {
                start = min(max(0, start), max(0, info.seconds - 0.1))
                end = max(min(end, info.seconds), min(info.seconds, start + 0.05))
                Task { await refreshPreviewBoxes(cgImage: photo?.cgImage) }
            } else {
                previewBoxes = []
                if newMode == .manual {
                    start = min(max(0, start), max(0, info.seconds - 0.01))
                    end = max(min(end, info.seconds), min(info.seconds, start + 0.01))
                }
            }
        }
        .task(id: current) { await loadVideo() }
        .task(id: Frame(url: current, time: start)) { await loadFrame() }
        .onChange(of: autoOptions) { _ in
            Task { await refreshPreviewBoxes(cgImage: photo?.cgImage) }
        }
        .onChange(of: busy || savingToPhotos) { _, isBusy in
            onBusyChange?(isBusy)
        }
        .onChange(of: settings) { _ in
            if resultURL != nil || previewURL != nil { discardOutput(); status = "" }
        }
        .onChange(of: files.preview) { _ in syncLifecycle() }
        .onChange(of: files.result) { _ in syncLifecycle() }
        .onChange(of: files.cleanReference) { _ in syncLifecycle() }
        .onDisappear {
            player?.pause()
            onBusyChange?(false)
            syncLifecycle()
        }
    }

    private func syncLifecycle() {
        lifecycle.filesSnapshot = files
        lifecycle.activeTask = task
    }

    private func activatePlaybackAudioSession() {
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    private var canProcess: Bool {
        guard let info else { return false }
        switch modeTab {
        case .soft: return info.hasSoft
        case .auto:
            return autoOptions.hasAnyRemovalTarget && SubtitleAutoV9Engine.supportsNeuralInpainting
        case .manual:
            if files.cleanReference != nil {
                return end > start && cleanReferenceStart >= 0 &&
                    cleanReferenceStart + end - start <= cleanReferenceSeconds + 0.001 &&
                    SubtitleOriginalMatch.accepts(box)
            }
            return SubtitleAutoV9Engine.supportsNeuralInpainting &&
                end > start && box.width * box.height <= 0.6
        }
    }

    @ViewBuilder private func controls(_ info: SubtitleInfo) -> some View {
        let needsDownscaleSDR = info.hdr || max(info.size.width, info.size.height) > 1920.01 || min(info.size.width, info.size.height) > 1080.01
        Picker("处理方式", selection: $modeTab) {
            Text("智能自动").tag(ModeTab.auto)
            Text("手动框选").tag(ModeTab.manual)
            if info.hasSoft {
                Text("去软字幕").tag(ModeTab.soft)
            }
        }.pickerStyle(.segmented)
        switch modeTab {
        case .soft:
            Text("检测到独立外挂/内嵌字幕轨，将无损剥离该字幕轨并保留完整原画与原声。").font(.footnote).foregroundStyle(.secondary)
        case .auto:
            Text("AI 自动识别并无痕擦除底部字幕、中部动态字幕、顶部标题与全屏/角落水印，同时保护中部演示界面。").font(.footnote).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                Text("去字幕档位").font(.subheadline.weight(.medium))
                Picker("去字幕档位", selection: $autoOptions.qualityTier) {
                    Text("均衡").tag(SubtitleAutoV9Engine.QualityTier.balanced)
                    Text("无痕").tag(SubtitleAutoV9Engine.QualityTier.seamless)
                }
                .pickerStyle(.segmented)
                Text(autoOptions.qualityTier == .seamless
                     ? "无痕档位：逐帧扫描与高精度背景修复，耗时略长但痕迹更少。"
                     : "均衡档位：速度与无痕兼顾，适合日常口播与快速出片。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 2)
            VStack(alignment: .leading, spacing: 6) {
                Toggle("消除底部字幕", isOn: $autoOptions.removeBottomSubtitles)
                Toggle("消除中部动态字幕", isOn: $autoOptions.removeMidSubtitles)
                Toggle("消除顶部大标题", isOn: $autoOptions.removeTopTitles)
                Toggle("消除全屏及角落水印", isOn: $autoOptions.removeWatermarks)
                Toggle("保护中部演示界面", isOn: $autoOptions.protectMidScreenUI)
            }
            .font(.subheadline)
            if !autoOptions.hasAnyRemovalTarget {
                Text("请至少开启一项需要消除的区域。").font(.footnote).foregroundStyle(.orange)
            }
            if !SubtitleAutoV9Engine.supportsNeuralInpainting {
                Text("智能去字幕 AI 模型需要 iOS 18.1 及以上系统，请升级系统后使用。").font(.footnote).foregroundStyle(.red)
            } else if needsDownscaleSDR {
                Text("检测到高分辨率或 HDR 视频，导出前将自动转为 1080p SDR 后处理，原片不受影响。").font(.footnote).foregroundStyle(.blue)
            }
            if let photo {
                Image(uiImage: photo).resizable().aspectRatio(contentMode: .fit)
                    .frame(maxHeight: 255)
                    .overlay {
                        GeometryReader { proxy in
                            let sz = proxy.size
                            ForEach(previewBoxes) { boxItem in
                                let r = boxItem.rect
                                if boxItem.kind == .protectedUI {
                                    ZStack(alignment: .topLeading) {
                                        Rectangle()
                                            .stroke(Color.green, lineWidth: 2)
                                            .background(Color.green.opacity(0.08))
                                        Text("界面已保护")
                                            .font(.caption2.bold())
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 2)
                                            .background(Color.green.opacity(0.85))
                                            .foregroundStyle(.white)
                                    }
                                    .frame(width: sz.width * r.width, height: sz.height * r.height)
                                    .position(x: sz.width * r.midX, y: sz.height * r.midY)
                                } else {
                                    Rectangle()
                                        .stroke(Color.red, style: StrokeStyle(lineWidth: 1.8, dash: [6, 3]))
                                        .background(Color.red.opacity(0.08))
                                        .frame(width: sz.width * r.width, height: sz.height * r.height)
                                        .position(x: sz.width * r.midX, y: sz.height * r.midY)
                                }
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("待处理视频预览帧")
                if !previewBoxes.isEmpty {
                    HStack(spacing: 12) {
                        Label("红色虚线：待消除区域", systemImage: "square.dashed").foregroundStyle(.red)
                        Label("绿色实框：受保护界面", systemImage: "checkmark.shield").foregroundStyle(.green)
                    }
                    .font(.caption2)
                }
            }
            if info.seconds > 0.05 {
                rangeSlider("开始", value: Binding(get: { start }, set: { start = min($0, max(0, end - 0.05)) }), duration: info.seconds)
                rangeSlider("结束", value: Binding(get: { end }, set: { end = max($0, min(info.seconds, start + 0.05)) }), duration: info.seconds)
            }
        case .manual:
            Text("在下方画面上直接拖动框选水印或字幕区域，松手即锁定；底部按钮可直接生成。").font(.footnote).foregroundStyle(.secondary)
            if let photo {
                Image(uiImage: photo).resizable().aspectRatio(contentMode: .fit)
                    .frame(maxHeight: 255)
                    .overlay {
                        GeometryReader { proxy in
                            let size = proxy.size
                            Rectangle().stroke(.yellow, lineWidth: 2)
                                .frame(width: size.width * box.width, height: size.height * box.height)
                                .position(x: size.width * box.midX, y: size.height * box.midY)
                            Color.clear.contentShape(Rectangle())
                                .highPriorityGesture(
                                    DragGesture(minimumDistance: 4)
                                        .updating($isBoxDragActive) { _, state, _ in
                                            state = true
                                        }
                                        .onChanged { value in
                                            draggingBox = true
                                            let w = max(1, size.width)
                                            let h = max(1, size.height)
                                            let x1 = min(1, max(0, value.startLocation.x / w))
                                            let y1 = min(1, max(0, value.startLocation.y / h))
                                            let x2 = min(1, max(0, value.location.x / w))
                                            let y2 = min(1, max(0, value.location.y / h))
                                            if abs(x2 - x1) >= 0.025 && abs(y2 - y1) >= 0.015 {
                                                box = CGRect(x: min(x1, x2), y: min(y1, y2), width: abs(x2 - x1), height: abs(y2 - y1))
                                            }
                                        }
                                        .onEnded { _ in
                                            draggingBox = false
                                        }
                                )
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("视频画面，可在下方调整选区")
            }
            DisclosureGroup("微调边框位置") {
                edge("左边", get: { box.minX }, update: { x in
                    let clamped = min(1.0, max(0.0, x))
                    let edge = min(box.maxX - 0.025, clamped)
                    box = CGRect(x: edge, y: box.minY, width: box.maxX - edge, height: box.height)
                })
                edge("右边", get: { box.maxX }, update: { x in
                    let right = min(1.0, max(box.minX + 0.025, x))
                    box.size.width = right - box.minX
                })
                edge("上边", get: { box.minY }, update: { y in
                    let clamped = min(1.0, max(0.0, y))
                    let edge = min(box.maxY - 0.015, clamped)
                    box = CGRect(x: box.minX, y: edge, width: box.width, height: box.maxY - edge)
                })
                edge("下边", get: { box.maxY }, update: { y in
                    let bottom = min(1.0, max(box.minY + 0.015, y))
                    box.size.height = bottom - box.minY
                })
            }
            if files.cleanReference == nil {
                if !SubtitleAutoV9Engine.supportsNeuralInpainting {
                    Text("画面 AI 修补需要 iOS 18.1 及以上系统，可使用「用无字幕原片」恢复或升级系统。").font(.footnote).foregroundStyle(.red)
                } else if needsDownscaleSDR {
                    Text("检测到高分辨率或 HDR 视频，导出前将自动转为 1080p SDR 后处理，原片不受影响。").font(.footnote).foregroundStyle(.blue)
                }
            }
            rangeSlider("开始", value: Binding(get: { start }, set: { start = min($0, max(0, end - 0.01)) }), duration: info.seconds)
            rangeSlider("结束", value: Binding(get: { end }, set: { end = max($0, min(info.seconds, start + 0.01)) }), duration: info.seconds)
            if box.width * box.height > 0.60 { Text("请缩小选区到画面的六成以内。").font(.footnote) }
            cleanReferenceControls
        }
    }

    private var cleanReferenceControls: some View {
        DisclosureGroup("用无字幕原片") {
            VStack(alignment: .leading, spacing: 10) {
                Text("使用同一视频加字幕前的原片，框选需要恢复的字幕区域。请核对两个起点，导出沿用当前视频的声音。")
                    .font(.footnote)
                Button(files.cleanReference == nil ? "选择无字幕原片" : "更换无字幕原片") {
                    pickCleanReference = true
                    picker = true
                }.accessibilityIdentifier("subtitleCleanReferencePicker")
                if let name = files.cleanReferenceName {
                    Text(name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    HStack {
                        Text("原片起点（秒）")
                        TextField("原片起点（秒）", value: $cleanReferenceStart, format: .number.precision(.fractionLength(0...3)))
                            .keyboardType(.decimalPad)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityIdentifier("subtitleCleanReferenceStart")
                    }
                    Button("与待处理视频起点相同") { cleanReferenceStart = start }
                    Button("移除原片") {
                        discardOutput()
                        files.discardCleanReference()
                        syncLifecycle()
                        status = ""
                    }.accessibilityIdentifier("subtitleCleanReferenceRemove")
                    if cleanReferenceStart < 0 || cleanReferenceStart + end - start > cleanReferenceSeconds + 0.001 {
                        Text("原片需要覆盖整个选段。请核对原片起点与字幕时长。").font(.footnote)
                    }
                    if !SubtitleOriginalMatch.accepts(box) {
                        Text("请将选区贴紧字幕，选区不能超过画面高度约三分之一或画面面积四分之一。").font(.footnote)
                    }
                }
            }.padding(.top, 8)
        }
    }

    private func edge(_ name: String, get: @escaping () -> CGFloat,
                      update: @escaping (CGFloat) -> Void) -> some View {
        HStack {
            Text(name).font(.caption)
            Slider(value: Binding(get: { Double(get()) }, set: { update(CGFloat($0)) }), in: 0...1)
                .accessibilityLabel(name).accessibilityValue("\(Int(get() * 100))%")
        }
    }

    private func rangeSlider(_ title: String, value: Binding<Double>, duration: Double) -> some View {
        VStack(alignment: .leading) {
            Text("\(title)  \(value.wrappedValue, specifier: "%.2f") 秒").font(.subheadline.monospacedDigit())
            Slider(value: value, in: 0...max(0.01, duration)).accessibilityLabel(title + "时间")
        }
    }

    @MainActor private func importPicked(_ selection: VideoSelection) {
        guard !busy else { return }
        discardOutput()
        files.beginReplacement()
        syncLifecycle()
        info = nil; photo = nil
        start = 0; end = 0
        busy = true
        progressValue = nil
        status = "正在读取视频…"
        let ticket = UUID()
        token = ticket
        task = Task {
            defer {
                if token == ticket {
                    token = UUID()
                    busy = false
                    progressValue = nil
                    task = nil
                    syncLifecycle()
                }
            }
            var ownedURL: URL?
            do {
                let movie: ImportedMovie
                switch selection {
                case .file(let url):
                    let ext = url.pathExtension
                    let base = FileManager.default.temporaryDirectory.appendingPathComponent("subtitle-source-" + UUID().uuidString)
                    let to = ext.isEmpty ? base : base.appendingPathExtension(ext)
                    ownedURL = to
                    try await Self.copyImportedVideo(url, to: to)
                    movie = ImportedMovie(url: to, originalName: url.lastPathComponent)
                case .album(let item):
                    movie = try await ImportedMovie.loadFromAlbum(item)
                    ownedURL = movie.url
                }
                try Task.checkCancellation()
                guard token == ticket else { throw CancellationError() }
                files.selectOwned(movie.url, originalName: movie.originalName)
                syncLifecycle()
                status = ""
            } catch {
                if let ownedURL { try? FileManager.default.removeItem(at: ownedURL) }
                if token == ticket {
                    status = Task.isCancelled ? "已取消读取。" : ("新视频未载入，请重新选择。 " + error.localizedDescription)
                }
            }
        }
        syncLifecycle()
    }

    @MainActor private func importCleanReference(_ url: URL) {
        guard !busy else { return }
        discardOutput()
        files.discardCleanReference()
        syncLifecycle()
        busy = true
        progressValue = nil
        status = "正在读取原片…"
        let ticket = UUID()
        token = ticket
        task = Task {
            defer {
                if token == ticket {
                    token = UUID()
                    busy = false
                    progressValue = nil
                    task = nil
                    syncLifecycle()
                }
            }
            let ext = url.pathExtension
            let base = FileManager.default.temporaryDirectory.appendingPathComponent("subtitle-reference-" + UUID().uuidString)
            let path = ext.isEmpty ? base : base.appendingPathExtension(ext)
            do {
                try await Self.copyImportedVideo(url, to: path)
                let reference = try await SubtitleEngine.inspect(path)
                try Task.checkCancellation()
                guard token == ticket else { throw CancellationError() }
                guard let info, !info.hdr, reference.size == info.size, !reference.hdr else {
                    throw SubtitleError("原片和待处理视频需要画面尺寸相同，且都是 SDR 视频。")
                }
                files.selectCleanReference(path, name: url.lastPathComponent)
                syncLifecycle()
                cleanReferenceSeconds = reference.seconds
                cleanReferenceStart = start
                status = "原片已载入。请先生成连续预览，核对时间和选区。"
            } catch {
                try? FileManager.default.removeItem(at: path)
                if token == ticket { status = Task.isCancelled ? "已取消处理。" : error.localizedDescription }
            }
        }
        syncLifecycle()
    }

    private static func copyImportedVideo(_ url: URL, to path: URL) async throws {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        try await Task.detached(priority: .userInitiated) { try FileManager.default.copyItem(at: url, to: path) }.value
        try Task.checkCancellation()
    }

    @MainActor private func loadVideo() async {
        info = nil
        guard let current else { return }
        do {
            let data = try await SubtitleEngine.inspect(current)
            try Task.checkCancellation()
            let forceManual = ProcessInfo.processInfo.environment["V07_SUBTITLE_REFERENCE_FIXTURES"] == "1"
            start = 0; end = data.seconds
            modeTab = data.hasSoft ? .soft : (forceManual ? .manual : .auto)
            info = data
        } catch {
            if !Task.isCancelled {
                discardOutput()
                files.beginReplacement()
                syncLifecycle()
                photo = nil
                status = "视频未载入，请重新选择。 " + error.localizedDescription
            }
        }
    }

    @MainActor private func loadFrame() async {
        guard let current else { photo = nil; previewBoxes = []; return }
        do {
            try await Task.sleep(nanoseconds: 100_000_000)
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: current))
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 850, height: 850)
            let (frame, _) = try await gen.image(at: CMTime(seconds: start, preferredTimescale: 600))
            try Task.checkCancellation()
            photo = UIImage(cgImage: frame)
            await refreshPreviewBoxes(cgImage: frame)
        } catch {
            if !Task.isCancelled {
                photo = nil
                previewBoxes = []
            }
        }
    }

    @MainActor private func refreshPreviewBoxes(cgImage: CGImage?) async {
        guard let cgImage, modeTab == .auto else {
            previewBoxes = []
            return
        }
        let opts = autoOptions
        let detected = await Task.detached(priority: .userInitiated) {
            SubtitleAutoV9Engine.inspectPreviewBoxes(cgImage: cgImage, options: opts)
        }.value
        if !Task.isCancelled && modeTab == .auto && autoOptions == opts {
            previewBoxes = detected
        }
    }

    private func discardOutput() {
        player?.pause()
        player = nil
        files.discardOutputs()
        syncLifecycle()
        previewWarning = nil
        saved = false
        savedToPhotos = false
        photoPermissionDenied = false
    }

    @MainActor private func saveResultToPhotos(_ fileURL: URL) {
        guard !savingToPhotos, !savedToPhotos else { return }
        savingToPhotos = true
        photoPermissionDenied = false
        status = "正在保存到相册…"
        let sessionLifecycle = lifecycle
        let taskRef = Task { [weak sessionLifecycle] in
            defer {
                savingToPhotos = false
                sessionLifecycle?.saveTask = nil
            }
            do {
                try await saveProcessedVideoToPhotoLibrary(fileURL)
                savedToPhotos = true
                photoPermissionDenied = false
                status = "处理后的视频已保存到相册。"
            } catch {
                photoPermissionDenied = (error as? SubtitlePhotoSaveError) == .permissionDenied
                status = error.localizedDescription
            }
        }
        lifecycle.saveTask = taskRef
    }

    @MainActor private func run(preview: Bool) {
        guard let url = current, let info, !busy, canProcess else { return }
        let selectedMode = modeTab
        let mode: SubtitleMode
        switch selectedMode {
        case .soft: mode = .soft
        case .auto: mode = .auto
        case .manual:
            if let cleanReference = files.cleanReference {
                mode = .original(box, start..<end, cleanReference, cleanReferenceStart)
            } else { mode = .repair(box, start..<end) }
        }
        let offset = (selectedMode == .soft) ? 0.0 : min(start, max(0, info.seconds - 0.1))
        let endBound = (selectedMode == .manual) ? end : info.seconds
        let previewLen = max(0.1, min(4.0, endBound - offset))
        let range = CMTimeRange(start: CMTime(seconds: offset, preferredTimescale: 600),
                                duration: CMTime(seconds: previewLen, preferredTimescale: 600))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("去字幕-" + UUID().uuidString + ".mov")
        let ticket = UUID()
        token = ticket
        busy = true
        progressValue = (selectedMode == .auto) ? 0.01 : nil
        status = preview ? "正在生成连续预览…" : "正在生成完整视频…"
        let keepAlive = SubtitleKeepAlive.begin(name: preview ? "VideoScribeSubtitlePreview" : "VideoScribeSubtitleExport")
        task = Task {
            defer {
                keepAlive.end()
                if token == ticket {
                    token = UUID()
                    busy = false
                    progressValue = nil
                    task = nil
                    syncLifecycle()
                }
            }
            do {
                let output = try await SubtitleEngine.export(
                    url, mode: mode, to: file, preview: preview ? range : nil, autoOptions: autoOptions
                ) { frac, msg in
                    Task { @MainActor in
                        guard self.token == ticket, !Task.isCancelled else { return }
                        self.progressValue = frac
                        self.status = "\(msg) \(Int((frac * 100).rounded()))%"
                    }
                }
                try Task.checkCancellation()
                guard token == ticket else { throw CancellationError() }
                activatePlaybackAudioSession()
                player?.pause()
                player = AVPlayer(url: file)
                if preview {
                    if let previous = previewURL { try? FileManager.default.removeItem(at: previous) }
                    files.preview = file
                    previewWarning = output.warning
                    let success: String
                    if selectedMode == .auto {
                        success = "智能去字幕预览已生成，请播放核对画面和原声。"
                    } else if selectedMode == .manual && files.cleanReference != nil {
                        success = "已从原片恢复选区，请播放预览核对画面和原声。"
                    } else {
                        success = "请播放预览核对修补区域和原声。"
                    }
                    status = output.warning ?? success
                } else {
                    files.result = file
                    savedToPhotos = false
                    photoPermissionDenied = false
                    status = "完整视频已生成，可回放并保存到相册。"
                }
                syncLifecycle()
            } catch {
                try? FileManager.default.removeItem(at: file)
                if token == ticket { status = Task.isCancelled ? "已取消处理。" : error.localizedDescription }
            }
        }
        syncLifecycle()
    }
}
#endif

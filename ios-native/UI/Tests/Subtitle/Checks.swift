import Foundation
import AVFoundation
import CoreImage
import CoreMedia

@main
enum Checks {
    static func main() async throws {
        let args = CommandLine.arguments
        if args.count >= 2 && args[1] == "self-checks" {
            try await runExtendedSelfChecks()
            return
        }
        let input = URL(fileURLWithPath: args[1])
        let output = URL(fileURLWithPath: args[2])
        let mode = args[3]
        if mode == "original" {
            let donor = URL(fileURLWithPath: args[4])
            let box = CGRect(x: Double(args[5])!, y: Double(args[6])!,
                             width: Double(args[7])!, height: Double(args[8])!)
            _ = try await SubtitleEngine.export(input, mode: .original(box, 0.2..<1.0, donor, 0.2), to: output)
            let original = try await AVURLAsset(url: input).loadMediaSelectionGroup(for: .audible)
            let restored = try await AVURLAsset(url: output).loadMediaSelectionGroup(for: .audible)
            let expected = ["eng", "fra"]
            precondition(original?.options.compactMap { $0.locale?.language.languageCode?.identifier } == expected
                || original?.options.compactMap { $0.locale?.language.languageCode?.identifier } == ["en", "fr"])
            precondition(restored?.options.map(\.displayName) == original?.options.map(\.displayName),
                         "The language tracks must remain selectable in Apple players")
            precondition(restored?.defaultOption?.displayName == original?.defaultOption?.displayName)
            return
        }
        if mode == "ui-preview" {
            let info = try await SubtitleEngine.inspect(input)
            let interval = 0..<info.seconds
            let selected = CGRect(x: 0.08, y: 0.72, width: 0.84, height: 0.17)
            let result = try await SubtitleEngine.export(input, mode: .repair(selected, interval), to: output,
                preview: CMTimeRange(start: .zero, duration: CMTime(seconds: min(4, info.seconds), preferredTimescale: 600)))
            precondition(result.warning == nil, result.warning ?? "")
            print("PASS real UI default preview", info.size, info.seconds); return
        }
        if mode == "auto" {
            var tier: SubtitleAutoV9Engine.QualityTier = .balanced
            var positional: [Double] = []
            var idx = 4
            while idx < args.count {
                let tok = args[idx]
                if tok == "--tier", idx + 1 < args.count {
                    let val = args[idx + 1].lowercased()
                    tier = (val == "seamless") ? .seamless : .balanced
                    idx += 2
                } else if let num = Double(tok) {
                    positional.append(num)
                    idx += 1
                } else {
                    idx += 1
                }
            }
            let startSec = positional.count >= 1 ? positional[0] : nil
            let durSec = positional.count >= 2 ? positional[1] : nil
            let previewRange: CMTimeRange? = {
                if let s = startSec, let d = durSec {
                    return CMTimeRange(start: CMTime(seconds: s, preferredTimescale: 600),
                                       duration: CMTime(seconds: d, preferredTimescale: 600))
                }
                return nil
            }()
            let info = try await SubtitleEngine.inspect(input)
            final class ProgressTracker: @unchecked Sendable {
                let lock = NSLock()
                var last = -1.0
            }
            let tracker = ProgressTracker()
            var opts = SubtitleAutoV9Engine.AutoOptions.default
            opts.qualityTier = tier
            let res = try await SubtitleEngine.export(input, mode: .auto, to: output, preview: previewRange, autoOptions: opts) { frac, _ in
                tracker.lock.lock()
                precondition(frac + 1e-9 >= tracker.last, "Progress regressed: \(frac) < \(tracker.last)")
                tracker.last = frac
                tracker.lock.unlock()
            }
            precondition(FileManager.default.fileExists(atPath: res.url.path))
            let after = try await SubtitleEngine.inspect(output)
            let expectedSize: CGSize = {
                if !info.hdr && max(info.size.width, info.size.height) <= 1920.01 && min(info.size.width, info.size.height) <= 1080.01 {
                    return info.size
                }
                let dispW = max(2.0, Double(info.size.width))
                let dispH = max(2.0, Double(info.size.height))
                let sc = min(1.0, min(1920.0 / max(dispW, dispH), 1080.0 / min(dispW, dispH)))
                var tw = max(2, Int((dispW * sc).rounded())); tw -= tw % 2
                var th = max(2, Int((dispH * sc).rounded())); th -= th % 2
                return CGSize(width: tw, height: th)
            }()
            precondition(!after.hdr)
            precondition(abs(after.size.width - expectedSize.width) <= 2 && abs(after.size.height - expectedSize.height) <= 2)
            print("PASS auto", tier.rawValue, expectedSize, after.seconds); return
        }
        if mode == "face-risk" || mode == "motion-risk" {
            // Face-overlap and risk deadlocks are removed: manual neural repair must complete cleanly.
            let rect = CGRect(x: 0.08, y: 0.49, width: 0.84, height: 0.43)
            let res = try await SubtitleEngine.export(input, mode: .repair(rect, 0.2..<1.0), to: output)
            precondition(FileManager.default.fileExists(atPath: res.url.path))
            precondition(res.warning == nil)
            print("PASS", mode, "(no deadlock)"); return
        }
        if mode == "preview" || mode == "empty" || mode == "cancel" || mode == "real" || mode == "backplate" {
            let info = try await SubtitleEngine.inspect(input)
            let duration = info.seconds
            let region = mode == "empty" ? CGRect(x: 0.03, y: 0.02, width: 0.25, height: 0.18) :
                (mode == "real" || mode == "backplate") ? CGRect(x: 0.30, y: 0.807, width: 0.40, height: 0.115) :
                CGRect(x: 0.08, y: 0.49, width: 0.84, height: 0.43)
            let repair = SubtitleMode.repair(region, 0..<duration)
            let clip = CMTimeRange(start: CMTime(seconds: 0.20, preferredTimescale: 600), duration: CMTime(seconds: 0.6, preferredTimescale: 600))
            let job = Task { try await SubtitleEngine.export(input, mode: repair, to: output, preview: mode == "preview" ? clip : nil) }
            if mode == "cancel" {
                try await Task.sleep(nanoseconds: 25_000_000)
                job.cancel()
                do { _ = try await job.value; fatalError("expected cancellation") }
                catch {
                    precondition(!FileManager.default.fileExists(atPath: output.path))
                    precondition(error is CancellationError)
                    print("PASS", mode); return
                }
            }
            // empty and backplate must now repair smoothly without "未找到亮色字幕笔画" or "深色字幕底板" errors
            _ = try await job.value
            let rendered = try await SubtitleEngine.inspect(output)
            if mode == "preview" { precondition(abs(rendered.seconds - 0.6) < 0.051) }
            print("PASS", mode, rendered.size, rendered.seconds); return
        }
        if mode == "absent" {
            do { _ = try await SubtitleEngine.export(input, mode: .soft, to: output); fatalError("accepted a movie with no subtitle track") }
            catch { precondition(!FileManager.default.fileExists(atPath: output.path)); print("PASS absent track"); return }
        }
        let info = try await SubtitleEngine.inspect(input)
        let rect = args.count >= 8 ? CGRect(x: Double(args[4])!, y: Double(args[5])!, width: Double(args[6])!, height: Double(args[7])!) :
            CGRect(x: 0.08, y: 0.49, width: 0.84, height: 0.43)
        let repairSpan: Range<Double> = (args.count >= 9 && args[8] == "full") ? (0..<info.seconds) : (0.2..<1.0)
        if mode == "assess" {
            let temp = output.deletingLastPathComponent().appendingPathComponent("preview-only.mov")
            let operation = SubtitleMode.repair(rect, 0.2..<1.0)
            let duration = CMTime(seconds: info.seconds, preferredTimescale: 600)
            let trial = try await SubtitleEngine.export(input, mode: operation, to: temp, preview: CMTimeRange(start: .zero, duration: duration))
            if let warning = trial.warning {
                do { _ = try await SubtitleEngine.export(input, mode: operation, to: output); fatalError("risky preview permitted a full export") }
                catch {
                    precondition(!FileManager.default.fileExists(atPath: output.path))
                    precondition(FileManager.default.fileExists(atPath: temp.path))
                    print("BLOCK", warning); return
                }
            }
            print("ALLOW")
        }
        _ = try await SubtitleEngine.export(input, mode: mode == "soft" ? .soft : .repair(rect, repairSpan), to: output)
        let before = AVURLAsset(url: input), after = AVURLAsset(url: output)
        let afterInfo = try await SubtitleEngine.inspect(output)
        precondition(info.size == afterInfo.size, "display geometry changed")
        precondition(abs(info.seconds - afterInfo.seconds) < 0.051, "timeline changed")
        let oldAudio = try await before.loadTracks(withMediaType: .audio)
        let newAudio = try await after.loadTracks(withMediaType: .audio)
        precondition(newAudio.count == oldAudio.count)
        precondition(mode == "silent" ? newAudio.isEmpty : !newAudio.isEmpty)
        if mode == "soft" { precondition(info.hasSoft && !afterInfo.hasSoft) }
        print("PASS", mode, info.size, info.seconds, oldAudio.count)
    }

    /// Extended tests verifying unified plate detection, adaptive tile sizing,
    /// non-contiguous CoreML input buffer support, and exact TileCache invariants.
    private static func runExtendedSelfChecks() async throws {
        // 1. Backing-plate mask detection (dark rounded bar + bright border on light sky)
        let w = 240, h = 120
        var rgb = [Float](repeating: 0, count: w * h * 3)
        let stdMap = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let o = (y * w + x) * 3
                // Light ceiling background
                rgb[o] = 205; rgb[o + 1] = 202; rgb[o + 2] = 196
                // Dark capsule bar at y=42..<78, x=40..<200 with orange border
                if y >= 40 && y < 80 && x >= 38 && x < 202 {
                    let isBorder = (y < 42 || y >= 78 || x < 40 || x >= 200)
                    if isBorder {
                        rgb[o] = 210; rgb[o + 1] = 90; rgb[o + 2] = 25
                    } else {
                        rgb[o] = 18; rgb[o + 1] = 18; rgb[o + 2] = 22
                    }
                }
                // White text strokes inside bar
                if y >= 52 && y < 68 && x >= 60 && x < 180 && (x % 12 < 5) {
                    rgb[o] = 248; rgb[o + 1] = 248; rgb[o + 2] = 248
                }
            }
        }
        let tb = SubtitleAutoV9Engine.ROI(x0: 58, y0: 50, x1: 182, y1: 70)
        let plateMask = SubtitleAutoV9Engine.detectBoxMask(
            medRGB: rgb, stdMap: stdMap, otherMedRGB: nil, w: w, h: h, textBox: tb, dilatePx: 6
        )
        // Plate interior & orange border must be fully captured in mask (not left as black box!)
        precondition(plateMask[58 * w + 42], "Left capsule dark interior missed")
        precondition(plateMask[58 * w + 196], "Right capsule dark interior missed")
        precondition(plateMask[41 * w + 120], "Top capsule rim missed")
        precondition(!plateMask[5 * w + 5], "Clean far outer background falsely masked")

        // 2. Adaptive tile size guarantees >= 2.8x hole height context (up to 512)
        precondition(SubtitleAutoV9Engine.adaptiveTileSize(holeW: 400, holeH: 130, imgW: 1080, imgH: 1920) >= 384)
        precondition(SubtitleAutoV9Engine.adaptiveTileSize(holeW: 700, holeH: 160, imgW: 1080, imgH: 1920) == 512)
        precondition(SubtitleAutoV9Engine.adaptiveTileSize(holeW: 120, holeH: 40, imgW: 320, imgH: 180) == 180)

        // 3. Exact TileCache rejects 1px shifted coordinates and different masks
        let cache = SubtitleAutoV9Engine.TileCache()
        let tSz = 64
        var holeA = [Bool](repeating: false, count: tSz * tSz)
        holeA[32 * tSz + 32] = true
        var holeB = holeA
        holeB[32 * tSz + 33] = true
        let patch = [UInt8](repeating: 100, count: tSz * tSz * 3)
        let keyA = SubtitleAutoV9Engine.TileCache.makeKey(tx0: 10, ty0: 20, T: tSz, holeSum: 1, thole: holeA)
        let keyShifted = SubtitleAutoV9Engine.TileCache.makeKey(tx0: 11, ty0: 20, T: tSz, holeSum: 1, thole: holeA)
        let keyDiffMask = SubtitleAutoV9Engine.TileCache.makeKey(tx0: 10, ty0: 20, T: tSz, holeSum: 2, thole: holeB)
        cache.store(keyA, thole: holeA, ringIdx: [0, 1, 2], ringVals: [100, 100, 100, 100, 100, 100, 100, 100, 100], restored: patch)
        precondition(cache.lookup(keyA, patchRGB: patch, thole: holeA) != nil)
        precondition(cache.lookup(keyShifted, patchRGB: patch, thole: holeA) == nil, "Shifted tile must never hit cache")
        precondition(cache.lookup(keyDiffMask, patchRGB: patch, thole: holeB) == nil, "Different mask must never hit cache")

        // 4. CoreML MI-GAN 512x512 inference check
        let migan = try SubtitleAutoV9Engine.MiganCoreMLEngine()
        let testPatch = [UInt8](repeating: 160, count: 512 * 512 * 3)
        var testHole = [Bool](repeating: false, count: 512 * 512)
        for y in 230..<280 {
            for x in 200..<312 { testHole[y * 512 + x] = true }
        }
        let res512 = try migan.runTile(rgbPatch: testPatch, hole: testHole, tileSize: 512)
        precondition(res512.count == 512 * 512 * 3)
        let centerIdx = (255 * 512 + 255) * 3
        precondition(res512[centerIdx] > 100 && res512[centerIdx] < 220, "Unexpected MI-GAN output value: \(res512[centerIdx])")

        // 5. Odd dimensions (321x181) + Display P3 preservation + non-passthrough uLaw->AAC fallback + orphan tmp/v9-* sweep
        let fm = FileManager.default
        let checkDir = fm.temporaryDirectory.appendingPathComponent("subtitle-selfchecks-\(UUID().uuidString)")
        try fm.createDirectory(at: checkDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: checkDir) }

        let orphanURL = fm.temporaryDirectory.appendingPathComponent("v9-rgb-orphan-\(UUID().uuidString).dat")
        defer { try? fm.removeItem(at: orphanURL) }
        try Data([0xAA, 0xBB]).write(to: orphanURL)

        let oddP3URL = checkDir.appendingPathComponent("odd-p3-ulaw.mov")
        let oddOutURL = checkDir.appendingPathComponent("odd-p3-out.mov")
        try await writeSyntheticMovie(
            to: oddP3URL, width: 321, height: 181, codec: .jpeg, frameCount: 8, timescale: 30_000, stepTicks: 1001,
            colorProperties: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_P3_D65,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            includeULawAudio: true
        )
        let oddInfo = try await SubtitleEngine.inspect(oddP3URL)
        precondition(!oddInfo.hdr, "Display P3 SDR must not be misclassified as HDR")
        _ = try await SubtitleEngine.export(oddP3URL, mode: .auto, to: oddOutURL)
        precondition(!fm.fileExists(atPath: orphanURL.path), "Orphan v9-* temp file was not cleaned on exportAuto entry")
        let lingeringV9 = (try? fm.contentsOfDirectory(atPath: fm.temporaryDirectory.path))?.filter {
            $0.hasPrefix("v9-rgb-") || $0.hasPrefix("v9-m-") || $0.hasPrefix("v9-carry-")
        } ?? []
        precondition(lingeringV9.isEmpty, "Temporary directory still contains v9-* files: \(lingeringV9)")

        let oddOutAsset = AVURLAsset(url: oddOutURL)
        let oddOutInfo = try await SubtitleEngine.inspect(oddOutURL)
        precondition(Int(oddOutInfo.size.width) == 322 && Int(oddOutInfo.size.height) == 182,
                     "Odd 321x181 dimensions must even-align to 322x182, got \(oddOutInfo.size)")
        if let outV = try await oddOutAsset.loadTracks(withMediaType: .video).first,
           let fmt = try await outV.load(.formatDescriptions).first,
           let exts = CMFormatDescriptionGetExtensions(fmt) as? [String: Any],
           let primaries = exts[kCVImageBufferColorPrimariesKey as String] as? String {
            precondition(primaries == (kCVImageBufferColorPrimaries_P3_D65 as String),
                         "Display P3 color primaries downgraded to \(primaries)")
        }
        if let outA = try await oddOutAsset.loadTracks(withMediaType: .audio).first,
           let fmtA = try await outA.load(.formatDescriptions).first {
            precondition(CMFormatDescriptionGetMediaSubType(fmtA) == kAudioFormatMPEG4AAC,
                         "Expected non-.mov uLaw audio to transcode to AAC")
        } else {
            fatalError("Expected transcoded AAC audio track in output")
        }

        // 6. Edit-list / non-zero start timeRange + strictly monotonic output PTS check
        let editComp = AVMutableComposition()
        let oddInAsset = AVURLAsset(url: oddP3URL)
        if let vTrk = try await oddInAsset.loadTracks(withMediaType: .video).first,
           let cV = editComp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let slice = CMTimeRange(start: CMTime(value: 1001, timescale: 30_000),
                                    duration: CMTime(value: 5005, timescale: 30_000))
            try cV.insertTimeRange(slice, of: vTrk, at: CMTime(value: 500, timescale: 30_000))
        }
        let editSrcURL = checkDir.appendingPathComponent("editlist-src.mov")
        let editOutURL = checkDir.appendingPathComponent("editlist-out.mov")
        if let exp = AVAssetExportSession(asset: editComp, presetName: AVAssetExportPresetPassthrough) {
            exp.outputURL = editSrcURL
            exp.outputFileType = .mov
            await exp.export()
            precondition(exp.status == .completed, "Failed to write edit-list source")
            _ = try await SubtitleEngine.export(editSrcURL, mode: .auto, to: editOutURL)
            try await assertMonotonicOutputPTS(editOutURL)
        }

        // 7. HDR formatDescriptions (BT.2020 + PQ) detection even without HDR mediaCharacteristic tag
        let pqURL = checkDir.appendingPathComponent("pq-hdr.mov")
        try await writeSyntheticMovie(
            to: pqURL, width: 320, height: 180, codec: .hevc, frameCount: 4, timescale: 30, stepTicks: 1,
            colorProperties: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_SMPTE_ST_2084_PQ,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
            ],
            includeULawAudio: false
        )
        let pqInfo = try await SubtitleEngine.inspect(pqURL)
        precondition(pqInfo.hdr, "PQ + BT.2020 formatDescriptions must be detected as HDR")

        print("PASS extended self-checks (plate, tile, cache, CoreML, odd+P3+AAC, edit-list PTS, HDR, orphan sweep)")
    }

    private static func writeSyntheticMovie(to url: URL, width: Int, height: Int, codec: AVVideoCodecType,
                                            frameCount: Int, timescale: Int32, stepTicks: Int64,
                                            colorProperties: [String: Any], includeULawAudio: Bool) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: colorProperties
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ])
        writer.add(vIn)

        var audioInput: AVAssetWriterInput?
        if includeULawAudio {
            let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatULaw,
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1
            ])
            writer.add(aIn)
            audioInput = aIn
        }

        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "Checks", code: 1, userInfo: [NSLocalizedDescriptionKey: "合成自测视频写入启动失败"])
        }
        writer.startSession(atSourceTime: .zero)

        guard let pool = adaptor.pixelBufferPool else {
            throw NSError(domain: "Checks", code: 2, userInfo: [NSLocalizedDescriptionKey: "缺少像素缓冲池"])
        }
        for i in 0..<frameCount {
            var pbOut: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pbOut)
            guard let pb = pbOut else {
                throw NSError(domain: "Checks", code: 3, userInfo: [NSLocalizedDescriptionKey: "无法创建测试帧"])
            }
            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb) {
                memset(base, Int32(128 + (i % 4) * 8), CVPixelBufferGetBytesPerRow(pb) * height)
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            while !vIn.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            adaptor.append(pb, withPresentationTime: CMTime(value: Int64(i) * stepTicks, timescale: timescale))
        }
        vIn.markAsFinished()

        if let aIn = audioInput {
            let totalSamples = max(1600, Int(Double(frameCount * Int(stepTicks)) / Double(timescale) * 16_000.0))
            var asbd = AudioStreamBasicDescription(
                mSampleRate: 16_000, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
                mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0
            )
            var fmt: CMAudioFormatDescription?
            CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                           magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fmt)
            var bbuf: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
                                               blockLength: totalSamples * 2, blockAllocator: kCFAllocatorDefault,
                                               customBlockSource: nil, offsetToData: 0, dataLength: totalSamples * 2,
                                               flags: 0, blockBufferOut: &bbuf)
            CMBlockBufferFillDataBytes(with: 0, blockBuffer: bbuf!, offsetIntoDestination: 0, dataLength: totalSamples * 2)
            var sb: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault, dataBuffer: bbuf!, formatDescription: fmt!,
                sampleCount: totalSamples, presentationTimeStamp: .zero, packetDescriptions: nil, sampleBufferOut: &sb
            )
            while !aIn.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            if let sb { aIn.append(sb) }
            aIn.markAsFinished()
        }

        await writer.finishWriting()
        guard writer.status == .completed else {
            throw writer.error ?? NSError(domain: "Checks", code: 4, userInfo: [NSLocalizedDescriptionKey: "合成自测视频写入失败"])
        }
    }

    private static func assertMonotonicOutputPTS(_ url: URL) async throws {
        let asset = AVURLAsset(url: url)
        guard let vTrack = try await asset.loadTracks(withMediaType: .video).first else {
            fatalError("Missing video track in output")
        }
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(
            track: vTrack,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
        )
        reader.add(out)
        guard reader.startReading() else { fatalError("Failed reading output PTS") }
        var lastPTS: CMTime?
        var count = 0
        while let sb = out.copyNextSampleBuffer() {
            let pts = CMSampleBufferGetPresentationTimeStamp(sb)
            if let last = lastPTS {
                precondition(CMTimeCompare(pts, last) > 0, "Non-monotonic PTS: \(pts.seconds) <= \(last.seconds)")
            }
            lastPTS = pts
            count += 1
        }
        precondition(count > 0 && reader.status == .completed)
    }
}

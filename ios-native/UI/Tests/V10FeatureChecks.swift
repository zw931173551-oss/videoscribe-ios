import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

private final class HangingDownloader: PlatformVideoDownloading {
    func download(shareText: String) async throws -> URL {
        try await Task.sleep(nanoseconds: 30_000_000_000)
        throw CancellationError()
    }
}

private struct DummyTranscriber: OnDeviceTranscribing {
    func transcribe(fileURL: URL) async throws -> TranscriptResult {
        TranscriptResult(transcript: "测试文本", keyPoints: [])
    }
}

private struct DummyVideoSaver: VideoSaving {
    func saveVideo(fileURL: URL) async throws {}
}

private final class HangingVideoSaver: VideoSaving {
    func saveVideo(fileURL: URL) async throws {
        try await Task.sleep(nanoseconds: 30_000_000_000)
    }
}

@main
enum V10FeatureChecks {
    @MainActor
    static func main() async throws {
        try checkComplianceAndCopywriting()
        try await checkCopywritingEngineOfflineFallback()
        try checkCopywritingURLAndErrorParsing()
        try checkPhotoEraseWithRealCoreML()
        try checkPhotoEraseTransparencyPreservation()
        try checkPhotoCutoutAndStickerStroke()
        try await checkVideoToolModelCancellation()
        try await checkVideoToolModelGenerationAndTempCleanup()
        try checkBYOKStoreDraftsAndValidation()
        try checkShareInboxImageAndMultiFile()
        try checkToolArchiveImageKind()
        print("PASS: V10FeatureChecks all assertions succeeded")
    }

    private static func assertTrue(_ cond: Bool, _ msg: String) throws {
        if !cond {
            throw NSError(domain: "V10FeatureChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    private static func checkComplianceAndCopywriting() throws {
        try assertTrue(ComplianceChecker.builtInRules.count >= 100, "Expected 100+ builtInRules, got \(ComplianceChecker.builtInRules.count)")
        let sample = "这是全网第一的方法，彻底治愈失眠，加微信私聊我，保证稳赚不赔，还有专有禁用词。"
        let hits = ComplianceChecker.scan(sample, customTerms: ["专有禁用词"])
        let categories = Set(hits.map(\.category))
        for expected in ["极限绝对词", "医疗功效词", "导流诱导词", "收益承诺词", "自定义避讳词"] {
            try assertTrue(categories.contains(expected), "Missing compliance category: \(expected)")
        }

        let replaced = ComplianceChecker.applySafeReplacements(to: sample, customTerms: ["专有禁用词"])
        try assertTrue(replaced.replacedCount >= 4, "Expected >= 4 replacements, got \(replaced.replacedCount)")
        for banned in ["全网第一", "彻底治愈", "加微信", "稳赚不赔"] {
            try assertTrue(!replaced.text.contains(banned), "Banned word '\(banned)' remained after replacement")
        }
        try assertTrue(replaced.text.contains("专有禁用词"), "Custom term should remain untouched by built-in replacement")

        let tele = ComplianceChecker.formatForTeleprompter("第一句很短，第二句故意写得非常非常长用来测试自动断行排版功能，第三句收尾！", maxCharsPerLine: 16)
        let lines = tele.split(separator: "\n")
        try assertTrue(lines.count >= 3, "Expected >= 3 teleprompter lines")
        try assertTrue(lines.allSatisfy { $0.count <= 16 }, "Expected every line <= 16 chars: \(lines)")
        try assertTrue(ComplianceChecker.estimatedSpeakingSeconds(for: sample) > 0, "Expected speaking seconds > 0")

        let caseHits = ComplianceChecker.scan("这是vip专属福利", customTerms: ["VIP"])
        try assertTrue(caseHits.contains(where: { $0.term == "VIP" }), "Expected case-insensitive scan match for VIP")

        let overlapHits = ComplianceChecker.scan("0000ABABA", customTerms: ["0000AB", "ABA"])
        try assertTrue(overlapHits.contains(where: { $0.term == "0000AB" }) && overlapHits.contains(where: { $0.term == "ABA" }),
                       "Expected overlapping prefix step not to skip subsequent ABA hit, got: \(overlapHits.map(\.term))")
        print("PASS: ComplianceChecker + Teleprompter formatting (incl. case-insensitive & overlap)")
    }

    private static func checkCopywritingURLAndErrorParsing() throws {
        let localURLs = [
            "http://localhost:11434/v1",
            "http://127.0.0.1:8080/v1",
            "http://192.168.1.20:11434/v1",
            "http://mac.local/v1",
            "https://api.deepseek.com/v1"
        ]
        for raw in localURLs {
            _ = try CopywritingEngine.resolveEndpointURL(baseURL: raw)
        }
        var rejectedInsecure = false
        do {
            _ = try CopywritingEngine.resolveEndpointURL(baseURL: "http://api.deepseek.com/v1")
        } catch CopywritingError.insecureEndpoint {
            rejectedInsecure = true
        }
        try assertTrue(rejectedInsecure, "Expected public http:// endpoint to throw insecureEndpoint")

        let openaiData = Data(#"{"error":{"message":"invalid key"}}"#.utf8)
        let minimaxData = Data(#"{"base_resp":{"status_code":1004,"status_msg":"minimax auth error"}}"#.utf8)
        let geminiArrayData = Data(#"[{"error":{"message":"gemini array error"}}]"#.utf8)
        try assertTrue(CopywritingEngine.parseAPIErrorMessage(from: openaiData) == "invalid key", "OpenAI error parse mismatch")
        try assertTrue(CopywritingEngine.parseAPIErrorMessage(from: minimaxData) == "minimax auth error", "MiniMax base_resp parse mismatch")
        try assertTrue(CopywritingEngine.parseAPIErrorMessage(from: geminiArrayData) == "gemini array error", "Gemini array error parse mismatch")
        print("PASS: CopywritingEngine LAN/HTTPS endpoint guard & OpenAI/MiniMax/Gemini error parsing")
    }

    private static func checkCopywritingEngineOfflineFallback() async throws {
        let ep1 = try CopywritingEngine.resolveEndpointURL(baseURL: "https://api.deepseek.com/v1/")
        try assertTrue(ep1.absoluteString == "https://api.deepseek.com/v1/chat/completions", "Unexpected URL: \(ep1)")
        let ep2 = try CopywritingEngine.resolveEndpointURL(baseURL: "https://example.com/v1/chat/completions")
        try assertTrue(ep2.absoluteString == "https://example.com/v1/chat/completions", "Unexpected URL: \(ep2)")

        let body = try CopywritingEngine.buildOpenAIChatBody(model: "deepseek-chat", systemPrompt: "sys", userPrompt: "usr")
        let obj = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        try assertTrue(obj?["model"] as? String == "deepseek-chat", "Missing model in OpenAI JSON body")
        let msgs = obj?["messages"] as? [[String: Any]]
        try assertTrue(msgs?.count == 2, "Expected 2 messages in OpenAI JSON body")

        let input = "家人们，这款全网第一的剪辑工具真的稳赚不赔。加微信看教程。"
        let hits = ComplianceChecker.scan(input)
        let out = try await CopywritingEngine.generate(
            input: input,
            mode: .dedupRewrite,
            customInstruction: "",
            hits: hits,
            customTerms: [],
            provider: .deepseek,
            baseURL: BYOKProvider.deepseek.defaultBaseURL,
            modelName: BYOKProvider.deepseek.defaultModel,
            apiKey: nil
        )
        try assertTrue(out.usedOfflineFallback, "Expected offline fallback when no API key is provided")
        try assertTrue(!out.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Offline output must not be empty")
        print("PASS: CopywritingEngine endpoint, body JSON & offline rule fallback")
    }

    private static func checkPhotoEraseWithRealCoreML() throws {
        let w = 640
        let h = 640
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let idx = (y * w + x) * 4
                rgba[idx] = UInt8(30 + (x * 60) / w)
                rgba[idx + 1] = UInt8(110 + (y * 80) / h)
                rgba[idx + 2] = UInt8(180 + (x * 50) / w)
                rgba[idx + 3] = 255
            }
        }
        // Paint a high-contrast solid red bar simulating text watermark.
        for y in 480..<528 {
            for x in 160..<480 {
                let idx = (y * w + x) * 4
                rgba[idx] = 245
                rgba[idx + 1] = 20
                rgba[idx + 2] = 20
                rgba[idx + 3] = 255
            }
        }
        let origCG = try makeRGBACGImage(rgba: rgba, width: w, height: h)
        let normRect = CGRect(x: 160.0 / Double(w), y: 480.0 / Double(h), width: 320.0 / Double(w), height: 48.0 / Double(h))
        let stroke = PhotoBrushStroke(points: [CGPoint(x: 0.2, y: 0.2), CGPoint(x: 0.25, y: 0.2)], normalizedRadius: 0.015)
        let mask = PhotoEraseEngine.rasterizeMask(width: w, height: h, strokes: [stroke], rects: [normRect], dilatePx: 4)
        try assertTrue(mask.count == w * h && mask.contains(true), "Rasterized mask must contain active pixels")

        let erasedCG = try PhotoEraseEngine.erase(cgImage: origCG, mask: mask)
        let origPx = try extractRGBABytes(origCG)
        let outPx = try extractRGBABytes(erasedCG)
        var maxUnmaskedDiff = 0
        for i in 0..<(w * h) where !mask[i] {
            let p = i * 4
            for c in 0..<3 {
                maxUnmaskedDiff = max(maxUnmaskedDiff, abs(Int(origPx[p + c]) - Int(outPx[p + c])))
            }
        }
        try assertTrue(maxUnmaskedDiff == 0, "Expected unmasked pixels untouched (maxDiff == 0), got \(maxUnmaskedDiff)")

        var redMinusBlueSum = 0.0
        var count = 0
        for y in 492..<516 {
            for x in 200..<440 {
                let p = (y * w + x) * 4
                redMinusBlueSum += Double(Int(outPx[p]) - Int(outPx[p + 2]))
                count += 1
            }
        }
        let meanRedDom = redMinusBlueSum / Double(count)
        try assertTrue(meanRedDom < 30.0, "Expected red bar inpainted toward blue/teal background, got R-B=\(meanRedDom)")
        print("PASS: PhotoEraseEngine real CoreML erase (unmasked maxDiff=0, masked R-B=\(String(format: "%.1f", meanRedDom)))")
    }

    private static func checkPhotoEraseTransparencyPreservation() throws {
        let w = 128
        let h = 128
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let p = (y * w + x) * 4
                if x < 24 && y < 24 {
                    rgba[p] = 0; rgba[p + 1] = 0; rgba[p + 2] = 0; rgba[p + 3] = 0
                } else if x < 48 && y < 48 {
                    rgba[p] = 60; rgba[p + 1] = 80; rgba[p + 2] = 100; rgba[p + 3] = 128
                } else {
                    rgba[p] = 40; rgba[p + 1] = 130; rgba[p + 2] = 200; rgba[p + 3] = 255
                }
            }
        }
        var mask = [Bool](repeating: false, count: w * h)
        for y in 72..<96 {
            for x in 56..<104 {
                let p = (y * w + x) * 4
                rgba[p] = 240; rgba[p + 1] = 20; rgba[p + 2] = 20; rgba[p + 3] = 255
                mask[y * w + x] = true
            }
        }
        let origCG = try makeRGBACGImage(rgba: rgba, width: w, height: h)
        let outCG = try PhotoEraseEngine.erase(cgImage: origCG, mask: mask)
        let outPx = try extractRGBABytes(outCG)
        let cornerAlpha = outPx[(8 * w + 8) * 4 + 3]
        let semiAlpha = outPx[(32 * w + 32) * 4 + 3]
        let maskedAlpha = outPx[(84 * w + 80) * 4 + 3]
        try assertTrue(cornerAlpha == 0, "Expected transparent corner alpha == 0, got \(cornerAlpha)")
        try assertTrue(semiAlpha == 128, "Expected unmasked semi-transparent pixel alpha == 128, got \(semiAlpha)")
        try assertTrue(maskedAlpha == 255, "Expected masked pixel alpha == 255, got \(maskedAlpha)")
        print("PASS: PhotoEraseEngine alpha channel preservation (corner=0, semi=128, masked=255)")
    }

    private static func checkPhotoCutoutAndStickerStroke() throws {
        let size = 256
        var subj = [UInt8](repeating: 0, count: size * size * 4)
        var maskBytes = [UInt8](repeating: 0, count: size * size * 4)
        let cx = 128.0
        let cy = 128.0
        let r2 = 60.0 * 60.0
        for y in 0..<size {
            for x in 0..<size {
                let p = (y * size + x) * 4
                subj[p] = 230
                subj[p + 1] = 110
                subj[p + 2] = 60
                subj[p + 3] = 255
                let dx = Double(x) - cx
                let dy = Double(y) - cy
                let inside = (dx * dx + dy * dy) <= r2
                let mv: UInt8 = inside ? 255 : 0
                maskBytes[p] = mv
                maskBytes[p + 1] = mv
                maskBytes[p + 2] = mv
                maskBytes[p + 3] = 255
            }
        }
        let subjectCG = try makeRGBACGImage(rgba: subj, width: size, height: size)
        let maskCG = try makeRGBACGImage(rgba: maskBytes, width: size, height: size)
        let maskCI = CIImage(cgImage: maskCG)

        let plain = try PhotoCutoutEngine.compose(subject: subjectCG, mask: maskCI, backdrop: .transparent, whiteStickerStrokePx: 0)
        try assertTrue(plain.pngData.starts(with: [0x89, 0x50, 0x4E, 0x47]), "Expected PNG header bytes")
        let plainPx = try extractRGBABytes(plain.image)
        let cornerAlpha = plainPx[(8 * size + 8) * 4 + 3]
        let centerAlpha = plainPx[(128 * size + 128) * 4 + 3]
        try assertTrue(cornerAlpha == 0, "Expected corner alpha == 0, got \(cornerAlpha)")
        try assertTrue(centerAlpha > 200, "Expected center alpha > 200, got \(centerAlpha)")

        let sticker = try PhotoCutoutEngine.compose(subject: subjectCG, mask: maskCI, backdrop: .transparent, whiteStickerStrokePx: 10)
        let stickerPx = try extractRGBABytes(sticker.image)
        let haloIdx = ((128 + 65) * size + 128) * 4
        let haloAlpha = stickerPx[haloIdx + 3]
        try assertTrue(haloAlpha > 150, "Expected opaque white sticker halo at r+5px, got alpha=\(haloAlpha)")
        try assertTrue(stickerPx[(8 * size + 8) * 4 + 3] == 0, "Expected far corner still transparent")
        print("PASS: PhotoCutoutEngine transparent PNG + white sticker stroke")
    }

    @MainActor
    private static func checkVideoToolModelCancellation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("v10-cancel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let model = VideoToolModel(
            transcriber: DummyTranscriber(),
            downloader: HangingDownloader(),
            videoSaver: DummyVideoSaver()
        )
        model.shareText = "https://v.douyin.com/2DjnuTxID58/"
        let task = Task {
            await model.downloadVideoToPhotos()
        }
        model.setActiveJobTask(task)

        for _ in 0..<50 {
            if model.isBusy { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try assertTrue(model.isBusy, "Expected model.isBusy == true before cancellation")
        model.cancelActiveJob()
        try assertTrue(!model.isBusy, "Expected model.isBusy == false immediately after cancel")
        try assertTrue(model.progress == nil, "Expected progress cleared on cancel")
        try assertTrue(model.status == "已取消当前操作。", "Unexpected cancel status: \(model.status)")
        await task.value
        print("PASS: VideoToolModel active job cancellation")
    }

    @MainActor
    private static func checkVideoToolModelGenerationAndTempCleanup() async throws {
        let model = VideoToolModel(
            transcriber: DummyTranscriber(),
            downloader: HangingDownloader(),
            videoSaver: HangingVideoSaver()
        )
        model.shareText = "https://v.douyin.com/2DjnuTxID58/"
        let task1 = Task { await model.downloadVideoToPhotos() }
        model.setActiveJobTask(task1)
        for _ in 0..<50 {
            if model.isBusy { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try assertTrue(model.isBusy, "Expected job 1 busy")
        model.cancelActiveJob()
        let task2 = Task { await model.downloadVideoToPhotos() }
        model.setActiveJobTask(task2)
        try await Task.sleep(nanoseconds: 50_000_000)
        try assertTrue(model.isBusy, "Delayed exit of cancelled job 1 must not clear job 2 isBusy")
        model.cancelActiveJob()
        _ = await (task1.value, task2.value)

        let dummyClip = FileManager.default.temporaryDirectory.appendingPathComponent("v10-save-cancel-\(UUID().uuidString).mp4")
        try Data("MP4".utf8).write(to: dummyClip)
        defer { try? FileManager.default.removeItem(at: dummyClip) }
        model.importFile(dummyClip)
        let saveTask = Task { await model.saveCurrentVideoToPhotos() }
        model.setActiveJobTask(saveTask)
        for _ in 0..<50 {
            if model.isBusy { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try assertTrue(model.isBusy, "Expected saveCurrentVideoToPhotos busy")
        model.cancelActiveJob()
        try assertTrue(!model.isBusy && model.status == "已取消当前操作。", "Expected cancelled saveCurrentVideoToPhotos state")
        await saveTask.value

        let tmp = FileManager.default.temporaryDirectory
        let token = UUID().uuidString
        let scratchFiles = [
            tmp.appendingPathComponent("视频原声-\(token).wav"),
            tmp.appendingPathComponent("背景音乐-\(token).wav"),
            tmp.appendingPathComponent("人声-\(token).wav"),
            tmp.appendingPathComponent("图片擦除-\(token).png"),
            tmp.appendingPathComponent("一键抠图-\(token).png"),
            tmp.appendingPathComponent("提词录制-\(token).mov")
        ]
        let keptFile = tmp.appendingPathComponent("图片擦除-keep-\(token).png")
        let freshFile = tmp.appendingPathComponent("图片擦除-fresh-\(token).png")
        defer {
            for u in scratchFiles + [keptFile, freshFile] { try? FileManager.default.removeItem(at: u) }
        }
        for u in scratchFiles + [keptFile, freshFile] {
            try Data("X".utf8).write(to: u)
        }
        VideoToolModel.cleanupTemporaryFiles(keeping: [keptFile], includeAllTemp: false)
        try assertTrue(FileManager.default.fileExists(atPath: freshFile.path), "Recent scratch file should be spared when includeAllTemp is false")

        VideoToolModel.cleanupTemporaryFiles(keeping: [keptFile], includeAllTemp: true)
        for u in scratchFiles + [freshFile] {
            try assertTrue(!FileManager.default.fileExists(atPath: u.path), "Expected scratch file cleaned on includeAllTemp sweep: \(u.lastPathComponent)")
        }
        try assertTrue(FileManager.default.fileExists(atPath: keptFile.path), "Expected protected scratch file kept")
        print("PASS: VideoToolModel job generation guard, saveCurrent cancel & expanded temp cleanup")
    }

    @MainActor
    private static func checkBYOKStoreDraftsAndValidation() throws {
        let store = BYOKSettingsStore()
        let originalProvider = store.provider
        let otherProvider: BYOKProvider = (originalProvider == .gemini) ? .deepseek : .gemini
        let draft = store.draftConfig(for: otherProvider)
        try assertTrue(!draft.baseURL.isEmpty && !draft.modelName.isEmpty, "Expected non-empty draftConfig")
        try assertTrue(store.provider == originalProvider, "draftConfig must not mutate active provider")

        var blockedPublicHTTP = false
        do {
            try store.applyConfig(
                provider: .custom,
                baseURL: "http://api.deepseek.com/v1",
                modelName: "",
                apiKeyInput: "",
                customForbiddenWordsText: store.customForbiddenWordsText
            )
        } catch CopywritingError.insecureEndpoint {
            blockedPublicHTTP = true
        }
        try assertTrue(blockedPublicHTTP && store.provider == originalProvider, "Expected applyConfig to reject public http without mutating provider")
        print("PASS: BYOKSettingsStore non-mutating drafts & public HTTP rejection")
    }

    private static func checkShareInboxImageAndMultiFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("v10-share-\(UUID().uuidString)")
        let srcDir = root.appendingPathComponent("src")
        let inboxDir = root.appendingPathComponent("inbox")
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: inboxDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let img1 = srcDir.appendingPathComponent("one.png")
        let img2 = srcDir.appendingPathComponent("two.jpg")
        let vid3 = srcDir.appendingPathComponent("clip.mp4")
        try Data("PNG_ONE".utf8).write(to: img1)
        try Data("JPG_TWO".utf8).write(to: img2)
        try Data("MP4_THREE".utf8).write(to: vid3)

        let inbox = ShareInbox(root: inboxDir)
        try inbox.enqueueImage(from: img1)
        try inbox.enqueueImage(from: img2)
        try inbox.enqueueMovie(from: vid3)

        let snap = try inbox.scan()
        try assertTrue(snap.ready.count == 3, "Expected 3 queued items, got \(snap.ready.count)")

        var receivedExts: [String] = []
        for entry in snap.ready {
            _ = try inbox.receive(entry) { payload in
                if case .file(let url) = payload {
                    receivedExts.append(url.pathExtension.lowercased())
                }
                return true
            }
        }
        try assertTrue(Set(receivedExts) == ["png", "jpg", "mp4"], "Unexpected received extensions: \(receivedExts)")
        print("PASS: ShareInbox image + multi-file enqueue & receive")
    }

    @MainActor
    private static func checkToolArchiveImageKind() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("v10-archive-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let src = root.appendingPathComponent("edited.png")
        let payload = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        try payload.write(to: src)

        let archive = ToolArchive(directory: root.appendingPathComponent("store"))
        _ = try archive.save(src, title: "AI图片擦除", kind: .image, sourceName: "sample.png")
        let reopened = ToolArchive(directory: root.appendingPathComponent("store"))
        try assertTrue(reopened.items.count == 1, "Expected 1 archived image record")
        try assertTrue(reopened.items[0].kind == .image, "Expected .image kind")
        let restoredBytes = try Data(contentsOf: reopened.file(reopened.items[0]))
        try assertTrue(restoredBytes == payload, "Archived image bytes mismatch")
        print("PASS: ToolArchive .image persistence")
    }

    private static func makeRGBACGImage(rgba: [UInt8], width: Int, height: Int) throws -> CGImage {
        var mutable = rgba
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let cg = mutable.withUnsafeMutableBytes({ raw -> CGImage? in
            guard let ptr = raw.baseAddress,
                  let ctx = CGContext(data: ptr, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: cs, bitmapInfo: info) else {
                return nil
            }
            return ctx.makeImage()
        }) else {
            throw NSError(domain: "V10FeatureChecks", code: 2, userInfo: [NSLocalizedDescriptionKey: "CGImage creation failed"])
        }
        return cg
    }

    private static func extractRGBABytes(_ image: CGImage) throws -> [UInt8] {
        let w = image.width
        let h = image.height
        var out = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let ok = out.withUnsafeMutableBytes { raw -> Bool in
            guard let ptr = raw.baseAddress,
                  let ctx = CGContext(data: ptr, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: info) else {
                return false
            }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        try assertTrue(ok, "RGBA pixel extraction failed")
        return out
    }
}

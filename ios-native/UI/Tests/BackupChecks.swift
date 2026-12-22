import Foundation
import AVFoundation
import CryptoKit

@main @MainActor struct BackupChecks {
    private static let date = Date(timeIntervalSince1970: 1_700_000_000)
    private static let marker = Data("本机原有字节".utf8)
    private static let sourceTranscript = UUID(uuidString: "99999999-0000-4000-8000-000000000001")!
    private static let sourceDraft = UUID(uuidString: "99999999-0000-4000-8000-000000000002")!
    private static let sourceOCR = UUID(uuidString: "99999999-0000-4000-8000-000000000003")!
    private static let sourceRecording = UUID(uuidString: "99999999-0000-4000-8000-000000000004")!
    private static let sourceVideo = UUID(uuidString: "99999999-0000-4000-8000-000000000005")!
    private static let pendingRecording = UUID(uuidString: "99999999-0000-4000-8000-000000000006")!
    private static let deletedTranscript = UUID(uuidString: "99999999-0000-4000-8000-000000000007")!
    private static let deletedTool = UUID(uuidString: "99999999-0000-4000-8000-000000000008")!
    private static let sourceDeal = UUID(uuidString: "99999999-0000-4000-8000-000000000009")!
    private static let newDeal = UUID(uuidString: "99999999-0000-4000-8000-000000000010")!
    private static let recordingFile = "CaptureRecordings/\(sourceRecording.uuidString).caf"
    private static let videoFile = "DownloadedVideos/\(sourceVideo.uuidString).mp4"
    private static let fm = FileManager.default
    private static let sourceRenewalState: [String: Any] = [
        "renewal.lastObservedExpirationDate": date,
        "renewal.acknowledgedExpirationDate": date,
        "renewal.automaticEnabled": true
    ]

    static func main() async throws {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.count == 6, arguments[1] == "--crash" {
            let at = try locations(URL(fileURLWithPath: arguments[2]), domain: arguments[3])
            let plan = try LocalBackupRestore.preview(URL(fileURLWithPath: arguments[4]), at: at)
            try LocalBackupRestore.applyForTesting(plan, at: at) { checkpoint in
                if checkpoint == Int(arguments[5]) { exit(97) }
            }
            fail("child unexpectedly reached end of commit")
        }
        guard arguments.count == 4 || arguments.count == 6 else {
            fail("usage: BackupChecks recording.caf video.mp4 image.jpg [--fixture output.zip]")
        }
        let resources = arguments[1...3].map { URL(fileURLWithPath: $0) }
        let root = fm.temporaryDirectory.appendingPathComponent("backup-checks-" + UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        try ignoresForeignRenewalState(root)
        let source = try locations(root.appendingPathComponent("source"))
        defer { source.defaults.removePersistentDomain(forName: source.domain) }
        try seedFixture(source, resources: resources)
        let zip = try LocalBackupRestore.create(at: source)
        defer { try? fm.removeItem(at: zip) }
        if arguments.count == 6 {
            guard arguments[4] == "--fixture" else { fail("unknown fixture argument") }
            let target = URL(fileURLWithPath: arguments[5])
            if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
            try fm.copyItem(at: zip, to: target)
            print("PASS exported complete synthetic ZIP fixture")
        }
        try await freshRoundtrip(root, source: source, zip: zip)
        try legacyRoundtrip(root, source: source)
        try conflictRoundtrip(root, zip: zip)
        try validation(root, source: source, zip: zip)
        try rollback(root, zip: zip)
        try snapshotRace(source)
        try extendedMacOSMetadataAndEdgeCases(root, resources: resources)
        try extendedZIP64Checks(root)
    }

    private static func fail(_ reason: String) -> Never {
        FileHandle.standardError.write(Data("FAIL \(reason)\n".utf8))
        exit(1)
    }

    private static func require(_ condition: Bool, _ reason: String) {
        if !condition { fail(reason) }
    }

    private static func locations(_ folder: URL, domain: String = "com.videoscribe.backupcheck.\(UUID().uuidString)") throws -> LocalBackupRestore.Locations {
        let docs = folder.appendingPathComponent("Documents", isDirectory: true)
        let support = folder.appendingPathComponent("Support", isDirectory: true)
        try fm.createDirectory(at: docs, withIntermediateDirectories: true)
        try fm.createDirectory(at: support, withIntermediateDirectories: true)
        return .init(documents: docs, support: support, defaults: UserDefaults(suiteName: domain)!, domain: domain)
    }

    private static func write(_ data: Data, _ path: String, _ root: URL) throws {
        let output = root.appendingPathComponent(path)
        try fm.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: output)
    }

    private static func json(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) }

    private static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    private static func transcript(_ id: UUID, _ title: String, _ media: String?) -> SavedTranscript {
        SavedTranscript(id: id, date: date, title: title, source: "合成素材",
                        result: TranscriptResult(transcript: title, keyPoints: ["合成测试内容"]), mediaPath: media)
    }

    private static func deal(_ id: UUID, _ name: String) -> [String: Any] {
        ["id": id.uuidString, "name": name, "date": date.timeIntervalSinceReferenceDate,
         "fee": "800.00", "main": "160.00", "backup": "", "received": "0", "useBackup": false]
    }

    private static func metric(_ source: String, _ captured: String, _ views: Int) -> [String: Any] {
        ["video_id": "synthetic-work-001", "title": "合成作品采样", "captured_at": captured, "source": source, "play_count": views]
    }

    private static func metrics(_ roots: LocalBackupRestore.Locations) throws -> [[String: Any]] {
        let data = roots.defaults.data(forKey: "creator.metrics.v1") ?? Data()
        let wrapper = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return wrapper?["rows"] as? [[String: Any]] ?? []
    }

    private static func tool(_ id: UUID, _ kind: ToolRecord.Kind, _ title: String, file: String, reference: Bool = false) -> ToolRecord {
        ToolRecord(id: id, date: date, title: title, kind: kind, filename: file,
                   sourceName: "合成素材", recordingReference: reference)
    }

    private static func seedFixture(_ roots: LocalBackupRestore.Locations, resources: [URL]) throws {
        let audio = try Data(contentsOf: resources[0])
        let video = try Data(contentsOf: resources[1])
        let image = try Data(contentsOf: resources[2])
        let docs = roots.documents, support = roots.support
        let archivedVideo = "ToolRecords/\(sourceVideo.uuidString)/result.mp4"
        let ocrFolder = "ToolRecords/\(sourceOCR.uuidString)"
        try write(audio, recordingFile, docs)
        try write(audio, "CaptureRecordings/\(pendingRecording.uuidString).caf", docs)
        try write(Data(), "CaptureRecordings/\(pendingRecording.uuidString).pending", docs)
        try write(video, videoFile, docs)
        try write(video, "LibraryMedia/fixture-copy.mp4", docs)
        try write(video, archivedVideo, docs)
        try write(JSONEncoder().encode(tool(sourceVideo, .video, "备份验收导出视频", file: "result.mp4")),
                  "ToolRecords/\(sourceVideo.uuidString)/record.json", docs)
        try write(JSONEncoder().encode(tool(sourceOCR, .textImage, "备份验收识字", file: "result.vocr")), ocrFolder + "/record.json", docs)
        let ocr = try PropertyListSerialization.data(fromPropertyList: ["image": image, "originalText": "识字自动原文",
                  "text": "识字校对初稿", "sourceName": "合成图片"], format: .binary, options: 0)
        try write(ocr, ocrFolder + "/result.vocr", docs)
        try write(OCRCorrection(base: "识字校对初稿", text: "来自备份的未保存校对").data(), ocrFolder + "/.ocr-correction.plist", docs)
        try write(JSONEncoder().encode(tool(sourceRecording, .recording, "备份验收现场录音", file: URL(fileURLWithPath: recordingFile).lastPathComponent, reference: true)),
                  "ToolRecords/\(sourceRecording.uuidString)/record.json", docs)
        try write(JSONEncoder().encode(tool(deletedTool, .video, "备份内待删除视频", file: "result.mp4")),
                  "ToolRecords/\(deletedTool.uuidString)/record.json", docs)
        try write(video, "ToolRecords/\(deletedTool.uuidString)/result.mp4", docs)
        try write(marker, "ToolRecords/.purge-\(UUID().uuidString)/not-in-backup.txt", docs)
        try write(JSONEncoder().encode([transcript(sourceTranscript, "备份验收已保存文稿", recordingFile),
                                        transcript(deletedTranscript, "备份内待删除文稿", nil)]), "transcript-library-v1.json", docs)
        try write(JSONEncoder().encode(transcript(sourceDraft, "备份验收待保存草稿", videoFile)),
                  "TranscriptDrafts/\(sourceDraft.uuidString).json", docs)
        try write(JSONEncoder().encode(HistoryDeletionRequest(transcripts: [deletedTranscript], tools: [deletedTool])),
                  "pending-history-deletion-v1.json", docs)
        try write(JSONEncoder().encode(Set([deletedTranscript])), "transcript-deletions-v1.json", docs)
        try write(image, "appearance-background.jpg", support)
        let html = Data("<html lang=\"zh\"><head><title>合成备份简报</title></head><body>离线正文</body></html>".utf8)
        let manifest = try json(["title": "合成备份简报", "files": [["name": "index.html", "sha256": hash(html), "bytes": html.count]]])
        let offline = "OfflineBriefs/\(hash(manifest))"
        try write(manifest, offline + "/manifest.json", support)
        try write(html, offline + "/index.html", support)
        try write(json([["url": "https://example.feishu.cn/docx/backup-test", "lines": ["合成商单文字"],
                        "summary": "备份测试", "date": date.timeIntervalSinceReferenceDate]]), "brief-text-v1.json", support)
        let period = try json(["start": date.timeIntervalSinceReferenceDate,
                               "end": date.timeIntervalSinceReferenceDate + 86400, "added": 10, "closing": 80])
        let shot: [String: Any] = ["id": UUID().uuidString, "frame": "备份合成画面", "speech": "备份合成口播", "scale": "中景", "done": true]
        let firstList = metric("browser_list", "2026-11-22T12:00:00Z", 105)
        let detail = metric("browser_detail", "2026-11-22T12:00:00Z", 112)
        let corrected = metric("browser_list", "2026-11-22T12:00:00Z", 106)
        let later = metric("browser_list", "2026-11-22T19:00:00Z", 245)
        var preferences: [String: Any] = [
            "creator.deals.v1": try json([deal(sourceDeal, "备份测试商单"), deal(newDeal, "备份独立商单")]),
            "creator.shots.v1": try json([["id": UUID().uuidString, "title": "备份分镜", "shots": [shot], "guide": "合成数据"]]),
            "creator.metrics.v1": try json(["rows": [firstList, detail, firstList, corrected, later]]),
            "creator.public.v1": try json(["accounts": [["sec_uid": "backup-check-account", "nickname": "测试账号", "last_seen": 100,
                                                        "posts": [], "hot": [], "terms": [], "history": []]]]),
            "creator.period.v1": period,
            "creator.myProfile.link": "https://example.test/backup-check",
            "creator.myProfile.uid": "backup-check-uid",
            "creator.service.url": "https://example.test/excluded-setting",
            "appearance.background": "custom",
            "appearance.fade": 0.42,
            "bf.rules.terms": ["shots": ["备份测试词"]],
            "brief-checklist.v1.example.feishu.cn/docx/backup-test": ["42"],
            "renewalReminderDate": date.timeIntervalSince1970
        ]
        preferences.merge(sourceRenewalState) { _, source in source }
        roots.defaults.setPersistentDomain(preferences, forName: roots.domain)
    }

    private static func freshRoundtrip(_ root: URL, source: LocalBackupRestore.Locations, zip: URL) async throws {
        let fresh = try locations(root.appendingPathComponent("fresh"))
        defer { fresh.defaults.removePersistentDomain(forName: fresh.domain) }
        let plan = try LocalBackupRestore.preview(zip, at: fresh)
        require(!plan.legacy && plan.hasChanges, "new archive did not produce a recoverable preview")
        let contents = try fm.contentsOfDirectory(atPath: fresh.documents.path)
        require(contents.isEmpty && fresh.preferences.isEmpty, "preview mutated live data before confirmation")
        try LocalBackupRestore.apply(plan, at: fresh)
        let library = TranscriptLibrary(directory: fresh.documents)
        let tools = ToolArchive(directory: fresh.documents)
        require(library.records.map(\.id) == [sourceTranscript] && library.drafts[sourceDraft] != nil, "both transcript states were not reopened")
        require(Set(tools.items.map(\.id)) == [sourceOCR, sourceRecording, sourceVideo], "incorrect recovered tools")
        guard let record = tools.items.first(where: { $0.id == sourceOCR }) else { fail("OCR record missing") }
        let sidecar = try Data(contentsOf: tools.file(record).deletingLastPathComponent().appendingPathComponent(".ocr-correction.plist"))
        let correction = try PropertyListDecoder().decode(OCRCorrection.self, from: sidecar)
        require(correction.text == "来自备份的未保存校对", "OCR correction was not recovered")
        guard let source = library.records.first.flatMap({ library.mediaURL(for: $0) }),
              let draft = library.drafts[sourceDraft].flatMap({ library.mediaURL(for: $0) }),
              let video = tools.items.first(where: { $0.id == sourceVideo }).map({ tools.file($0) }) else { fail("missing restored media URL") }
        let audio = try AVAudioFile(forReading: source)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 4096) else { fail("audio format unavailable") }
        try audio.read(into: pcm)
        guard let samples = pcm.floatChannelData?.pointee else { fail("restored recording has no PCM samples") }
        require(audio.length > 10_000 && (0..<Int(pcm.frameLength)).contains(where: { abs(samples[$0]) > 0.01 }),
                "restored recording does not decode to an audible sample")
        for path in [draft, video] {
            let asset = AVURLAsset(url: path)
            let duration = try await asset.load(.duration)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            require(duration.seconds >= 1 && !tracks.isEmpty, "restored video does not have playable video content")
            let frame = try await AVAssetImageGenerator(asset: asset).image(at: .zero)
            require(frame.image.width == 160 && frame.image.height == 120, "restored video frame did not decode")
        }
        require(fresh.preferences["appearance.background"] as? String == "custom", "background setting lost")
        require(fresh.preferences["creator.service.url"] == nil, "unbacked network setting was imported")
        try requireRenewalExportPolicy(zip, recovered: fresh)
        require(fresh.preferences["creator.period.v1"] != nil && fresh.preferences["creator.shots.v1"] != nil, "business data was lost")
        let recoveredMetrics = try metrics(fresh)
        require(recoveredMetrics.compactMap { $0["play_count"] as? Int } == [105, 112, 106, 245],
                "metrics restore lost list/detail, later, or conflicting same-capture rows, or duplicated an identical row")
        require(fm.fileExists(atPath: fresh.documents.appendingPathComponent("CaptureRecordings/\(pendingRecording.uuidString).pending").path), "recording recovery marker missing")
        require(!fm.fileExists(atPath: fresh.documents.appendingPathComponent("pending-history-deletion-v1.json").path), "source deletion task replayed")
        let repeatPlan = try LocalBackupRestore.preview(zip, at: fresh)
        require(!repeatPlan.hasChanges, "same backup import is not idempotent")
        print("PASS fresh restore opens transcript, draft, OCR correction, pending recording and business settings; decodes audible PCM and video frames")
    }

    private static func legacyRoundtrip(_ root: URL, source: LocalBackupRestore.Locations) throws {
        let fresh = try locations(root.appendingPathComponent("legacy"))
        defer { fresh.defaults.removePersistentDomain(forName: fresh.domain) }
        let scratch = "OfflineBriefs/.\(UUID().uuidString)"
        try write(Data("abandoned import".utf8), scratch + "/index.html", source.support)
        defer { try? fm.removeItem(at: source.support.appendingPathComponent(scratch)) }
        let zip = try LocalBackup.create(documents: source.documents, support: source.support, preferences: source.preferences)
        defer { try? fm.removeItem(at: zip) }
        let contents = try BackupZIP.Reader(url: zip).entries
        require(contents.contains(where: { $0.name.hasSuffix(scratch + "/index.html") }),
                "the legacy ZIP did not exercise abandoned staging")
        let plan = try LocalBackupRestore.preview(zip, at: fresh)
        require(plan.legacy && plan.hasChanges, "legacy coordinator ZIP did not pass integrity and layout")
        try LocalBackupRestore.apply(plan, at: fresh)
        let library = TranscriptLibrary(directory: fresh.documents)
        require(library.records.map(\.id) == [sourceTranscript] && library.drafts[sourceDraft] != nil, "legacy records lost")
        let recoveredMetrics = try metrics(fresh)
        require(recoveredMetrics.compactMap { $0["play_count"] as? Int } == [105, 112, 106, 245], "legacy metrics rows lost")
        require(!fm.fileExists(atPath: fresh.support.appendingPathComponent(scratch).path), "abandoned legacy import folder was activated")
        try requireRenewalExportPolicy(zip, recovered: fresh)
        print("PASS production legacy ZIP imports list/detail metrics and ignores abandoned offline-bundle staging")
    }

    private static func requireRenewalExportPolicy(_ zip: URL, recovered: LocalBackupRestore.Locations) throws {
        let reader = try BackupZIP.Reader(url: zip)
        guard let entry = reader.entries.first(where: { $0.name.hasSuffix("/设置与业务记录.plist") }) else {
            fail("archive preferences are missing")
        }
        let extracted = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: extracted) }
        _ = try reader.extract(entry, to: extracted)
        let saved = try PropertyListSerialization.propertyList(from: Data(contentsOf: extracted), format: nil) as? [String: Any]
        require(saved?["renewalReminderDate"] as? Double == date.timeIntervalSince1970,
                "original manual reminder date was not exported")
        require(sourceRenewalState.keys.allSatisfy { saved?[$0] == nil && recovered.preferences[$0] == nil },
                "automatic renewal state leaked into backup or restore")
        require(recovered.defaults.double(forKey: "renewalReminderDate") == date.timeIntervalSince1970,
                "original manual reminder date was not restored")
    }

    private static func ignoresForeignRenewalState(_ root: URL) throws {
        let source = root.appendingPathComponent("自媒体助手备份")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        var foreign = sourceRenewalState
        foreign["renewalReminderDate"] = date.timeIntervalSince1970
        foreign["renewalReminderRequestID"] = "videoscribe.renewal.foreign"
        let data = try PropertyListSerialization.data(fromPropertyList: foreign, format: .xml, options: 0)
        try write(data, "设置与业务记录.plist", source)
        let zip = root.appendingPathComponent("renewal-foreign.zip")
        try command("/usr/bin/ditto", ["-c", "-k", "--keepParent", source.path, zip.path])

        let target = try locations(root.appendingPathComponent("renewal-target"))
        defer { target.defaults.removePersistentDomain(forName: target.domain) }
        let local: [String: Any] = [
            "renewal.lastObservedExpirationDate": date + 86_400,
            "renewal.acknowledgedExpirationDate": date + 86_400,
            "renewal.automaticEnabled": false,
            "renewalReminderRequestID": "videoscribe.renewal.local"
        ]
        target.defaults.setPersistentDomain(local, forName: target.domain)
        let plan = try LocalBackupRestore.preview(zip, at: target)
        require(plan.notes.isEmpty && plan.hasChanges, "device-local renewal keys were not silently ignored")
        try LocalBackupRestore.apply(plan, at: target)
        var expected = local
        expected["renewalReminderDate"] = date.timeIntervalSince1970
        require(NSDictionary(dictionary: target.preferences).isEqual(to: expected),
                "restoring a legacy backup changed this device's signing state")
        print("PASS cross-device restore preserves local signing state and imports the legacy manual date")
    }

    private static func conflictRoundtrip(_ root: URL, zip: URL) throws {
        let target = try locations(root.appendingPathComponent("conflict"))
        defer { target.defaults.removePersistentDomain(forName: target.domain) }
        let local = transcript(sourceTranscript, "本机文稿优先", recordingFile)
        try write(JSONEncoder().encode([local]), "transcript-library-v1.json", target.documents)
        try write(marker, videoFile, target.documents)
        target.defaults.set(try json([deal(sourceDeal, "本机财务优先")]), forKey: "creator.deals.v1")
        target.defaults.set("linen", forKey: "appearance.background")
        target.defaults.set(try json(["rows": [metric("browser_list", "2026-11-22T12:00:00Z", 100)]]), forKey: "creator.metrics.v1")
        let plan = try LocalBackupRestore.preview(zip, at: target)
        require(plan.notes.contains(where: { $0.kind == .conflict && $0.name.contains("备份验收已保存文稿") }), "transcript collision not previewed")
        require(plan.notes.contains(where: { $0.kind == .missing && $0.name.contains("备份验收待保存草稿") }), "media conflict is not disclosed")
        try LocalBackupRestore.apply(plan, at: target)
        let library = TranscriptLibrary(directory: target.documents)
        require(library.records.first?.title == local.title, "restore overwrote local transcript conflict")
        require(library.drafts[sourceDraft]?.mediaPath == nil, "restore pointed a recovered draft at unrelated local media")
        let original = try Data(contentsOf: target.documents.appendingPathComponent(videoFile))
        require(original == marker, "restore overwrote local video")
        let deals = try JSONSerialization.jsonObject(with: target.defaults.data(forKey: "creator.deals.v1")!) as! [[String: Any]]
        require(deals.compactMap { $0["name"] as? String } == ["本机财务优先", "备份独立商单"], "deal merge changed local value or dropped new deal")
        require(target.defaults.string(forKey: "appearance.background") == "linen", "restore overwrote background selection")
        let recoveredMetrics = try metrics(target)
        require(recoveredMetrics.compactMap { $0["play_count"] as? Int } == [100, 105, 112, 106, 245],
                "metrics merge overwrote or duplicated an observation")
        require(plan.notes.contains { $0.category == "作品数据" && $0.name.contains("保留多个样本") },
                "metrics variants were not disclosed in preview")
        print("PASS conflict preview preserves local text, media, settings and financial records")
    }

    private static func validation(_ root: URL, source: LocalBackupRestore.Locations, zip: URL) throws {
        let target = try locations(root.appendingPathComponent("validation"))
        defer { target.defaults.removePersistentDomain(forName: target.domain) }
        let archive = try BackupZIP.Reader(url: zip)
        guard let entry = archive.entries.first(where: { $0.name.hasSuffix("/" + recordingFile) }) else { fail("archive missing audio entry") }
        let corrupted = root.appendingPathComponent("corrupted.zip")
        var data = try Data(contentsOf: zip)
        data[Int(entry.dataOffset + entry.compressedSize / 2)] ^= 16
        try data.write(to: corrupted)
        do { _ = try LocalBackupRestore.preview(corrupted, at: target); fail("damaged archive became an applicable preview") }
        catch is BackupZIP.Failure {}
        let unpacked = root.appendingPathComponent("unpacked")
        try command("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path])
        let payload = unpacked.appendingPathComponent("自媒体助手备份")
        try write(marker, recordingFile, payload)
        let changed = root.appendingPathComponent("manifest-invalid.zip")
        try command("/usr/bin/ditto", ["-c", "-k", "--keepParent", payload.path, changed.path])
        do { _ = try LocalBackupRestore.preview(changed, at: target); fail("ZIP with correct CRC and wrong manifest became a preview") }
        catch is BackupZIP.Failure {}
        let unrecognized = root.appendingPathComponent("unrecognized.zip")
        let wrong = root.appendingPathComponent("unrecognized.txt")
        try marker.write(to: wrong)
        try command("/usr/bin/ditto", ["-c", "-k", wrong.path, unrecognized.path])
        do { _ = try LocalBackupRestore.preview(unrecognized, at: target); fail("unrelated ZIP accepted") }
        catch is BackupZIP.Failure {}
        let unsafe = root.appendingPathComponent("unsafe-link.zip")
        let linkSource = payload.appendingPathComponent("DownloadedVideos/link.mp4")
        try fm.createSymbolicLink(at: linkSource, withDestinationURL: wrong)
        try command("/usr/bin/ditto", ["-c", "-k", "--keepParent", payload.path, unsafe.path])
        do { _ = try LocalBackupRestore.preview(unsafe, at: target); fail("non-regular ZIP entry accepted") }
        catch is BackupZIP.Failure {}
        let contents = try fm.contentsOfDirectory(atPath: target.documents.path)
        require(contents.isEmpty && target.preferences.isEmpty, "failed validation modified live data")
        print("PASS rejects corrupt CRC, SHA mismatch, foreign archive and symbolic links")
    }

    private static func rollback(_ root: URL, zip: URL) throws {
        let folder = root.appendingPathComponent("rollback")
        let target = try locations(folder)
        defer { target.defaults.removePersistentDomain(forName: target.domain) }
        let local = transcript(UUID(), "回滚前本机文稿", nil)
        let original = try JSONEncoder().encode([local])
        try write(original, "transcript-library-v1.json", target.documents)
        target.defaults.set("paper", forKey: "appearance.background")
        target.defaults.set(try json([deal(UUID(), "回滚前本机财务")]), forKey: "creator.deals.v1")
        require(target.defaults.synchronize(), "could not persist test settings")
        let oldPrefs = target.preferences
        let plan = try LocalBackupRestore.preview(zip, at: target)
        struct InjectedFailure: Error {}
        do {
            try LocalBackupRestore.applyForTesting(plan, at: target) { if $0 == 0 { throw InjectedFailure() } }
            fail("injected partial commit reached success")
        } catch is InjectedFailure {}
        try checkRollback(target, original: original, settings: oldPrefs)
        for checkpoint in ["2", "0"] {
            let status = try command(ProcessInfo.processInfo.arguments[0], ["--crash", folder.path, target.domain, zip.path, checkpoint], expected: 97)
            require(status == 97, "child did not terminate inside restore")
            try LocalBackupRestore.recoverInterruptedRestore(at: target)
            try checkRollback(target, original: original, settings: oldPrefs)
        }
        let rollbackFailure = try LocalBackupRestore.preview(zip, at: target)
        let originals = target.support.appendingPathComponent(".backup-restore-v1/originals")
        let temporarilyUnavailable = folder.appendingPathComponent("unavailable-originals")
        do {
            try LocalBackupRestore.applyForTesting(rollbackFailure, at: target) {
                if $0 == 0 {
                    try fm.moveItem(at: originals, to: temporarilyUnavailable)
                    throw InjectedFailure()
                }
            }
            fail("failed rollback did not surface a recovery-needed state")
        } catch LocalBackupRestore.Failure.recoveryNeeded {}
        do { _ = try LocalBackupRestore.preview(zip, at: target); fail("preview accepted data while rollback was pending") }
        catch LocalBackupRestore.Failure.recoveryNeeded {}
        try fm.moveItem(at: temporarilyUnavailable, to: originals)
        try LocalBackupRestore.recoverInterruptedRestore(at: target)
        try checkRollback(target, original: original, settings: oldPrefs)
        let stale = try LocalBackupRestore.preview(zip, at: target)
        try write(marker, videoFile, target.documents)
        do { try LocalBackupRestore.apply(stale, at: target); fail("stale preview applied after a new download") }
        catch LocalBackupRestore.Failure.changed {}
        print("PASS original bytes and settings restored after failure, process exit, and blocked rollback retry; stale plan refused")
    }

    private static func checkRollback(_ target: LocalBackupRestore.Locations, original: Data, settings: [String: Any]) throws {
        let current = try Data(contentsOf: target.documents.appendingPathComponent("transcript-library-v1.json"))
        require(current == original, "rollback lost original transcript bytes")
        let children = try fm.contentsOfDirectory(atPath: target.documents.path)
        require(children == ["transcript-library-v1.json"], "rollback left newly restored files")
        require(NSDictionary(dictionary: target.preferences).isEqual(to: settings), "rollback changed original settings")
    }

    private static func snapshotRace(_ source: LocalBackupRestore.Locations) throws {
        let draft = "TranscriptDrafts/\(sourceDraft.uuidString).json"
        do {
            _ = try LocalBackupRestore.createForTesting(at: source) {
                try fm.removeItem(at: source.documents.appendingPathComponent(draft))
                try write(marker, "DownloadedVideos/new-during-snapshot.mp4", source.documents)
            }
            fail("export accepted inconsistent snapshot after local records changed")
        } catch LocalBackupRestore.Failure.changed {}
        print("PASS detects app-data changes during export and stops")
    }

    private static func extendedMacOSMetadataAndEdgeCases(_ root: URL, resources: [URL]) throws {
        // 1. __MACOSX/._*, root .DS_Store, 0-byte Data(), legacy appearance.usesImage, soft-deleted .deleted-record.json
        let target = try locations(root.appendingPathComponent("mac-meta-target"))
        defer { target.defaults.removePersistentDomain(forName: target.domain) }

        let plist: [String: Any] = [
            "creator.deals.v1": Data(),
            "creator.shots.v1": Data(),
            "creator.metrics.v1": Data(),
            "creator.public.v1": Data(),
            "creator.period.v1": Data(),
            "appearance.background": "coast",
            "appearance.usesImage": true
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let videoData = try Data(contentsOf: resources[1])
        let deletedID = UUID()
        let deletedMeta = try JSONEncoder().encode(tool(deletedID, .video, "已软删记录", file: "result.mp4"))
        let zip = root.appendingPathComponent("macos-appledouble-root-ds.zip")
        try writeStoredZIP(to: zip, entries: [
            ("自媒体助手备份/", true, Data()),
            ("__MACOSX/", true, Data()),
            ("__MACOSX/._自媒体助手备份", false, Data([0x00, 0x05, 0x16, 0x07])),
            ("__MACOSX/自媒体助手备份/", true, Data()),
            ("__MACOSX/自媒体助手备份/._DownloadedVideos", false, Data([0x00, 0x05, 0x16, 0x07])),
            ("__MACOSX/自媒体助手备份/._ToolRecords", false, Data([0x00, 0x05, 0x16, 0x07])),
            ("__MACOSX/自媒体助手备份/ToolRecords/", true, Data()),
            ("__MACOSX/自媒体助手备份/ToolRecords/._\(deletedID.uuidString)", false, Data([0x00, 0x05, 0x16, 0x07])),
            ("自媒体助手备份/.DS_Store", false, Data("Bud1".utf8)),
            ("自媒体助手备份/DownloadedVideos/", true, Data()),
            ("自媒体助手备份/DownloadedVideos/.DS_Store", false, Data("Bud1".utf8)),
            ("自媒体助手备份/DownloadedVideos/\(UUID().uuidString).mp4", false, videoData),
            ("自媒体助手备份/ToolRecords/", true, Data()),
            ("自媒体助手备份/ToolRecords/\(deletedID.uuidString)/", true, Data()),
            ("自媒体助手备份/ToolRecords/\(deletedID.uuidString)/.deleted-record.json", false, deletedMeta),
            ("自媒体助手备份/ToolRecords/\(deletedID.uuidString)/result.mp4", false, videoData),
            ("自媒体助手备份/设置与业务记录.plist", false, plistData)
        ])
        let plan = try LocalBackupRestore.preview(zip, at: target)
        require(!plan.notes.contains(where: { $0.category == "背景选项" && $0.kind == .missing }),
                "appearance.usesImage=true wrongly blocked explicit coast background")
        require(!plan.summaries.contains(where: { $0.id == "本机处理记录" && $0.added > 0 }),
                "soft-deleted .deleted-record.json counted toward 本机处理记录 · 可新增")
        try LocalBackupRestore.apply(plan, at: target)
        require(target.defaults.string(forKey: "appearance.background") == "coast", "explicit coast background not restored")
        require(!fm.fileExists(atPath: target.documents.appendingPathComponent("ToolRecords/\(deletedID.uuidString)").path),
                "soft-deleted tool record folder was restored")

        // 2. Legacy appearance.background == nil + usesImage == true without image MUST skip with .missing note
        let legacyTarget = try locations(root.appendingPathComponent("legacy-uses-image"))
        defer { legacyTarget.defaults.removePersistentDomain(forName: legacyTarget.domain) }
        let legacyPlist = try PropertyListSerialization.data(fromPropertyList: ["appearance.usesImage": true], format: .xml, options: 0)
        let legacyZip = root.appendingPathComponent("legacy-uses-image.zip")
        try writeStoredZIP(to: legacyZip, entries: [
            ("自媒体助手备份/", true, Data()),
            ("自媒体助手备份/设置与业务记录.plist", false, legacyPlist)
        ])
        let legacyPlan = try LocalBackupRestore.preview(legacyZip, at: legacyTarget)
        require(legacyPlan.notes.contains(where: { $0.category == "背景选项" && $0.kind == .missing }),
                "legacy nil background with usesImage=true did not flag missing image")

        // 3. Unsafe __MACOSX path still rejected
        let unsafeAppleDouble = root.appendingPathComponent("unsafe-appledouble.zip")
        try writeStoredZIP(to: unsafeAppleDouble, entries: [
            ("自媒体助手备份/", true, Data()),
            ("__MACOSX/自媒体助手备份/._UnknownFolder", false, Data([0x00, 0x05, 0x16, 0x07])),
            ("自媒体助手备份/设置与业务记录.plist", false, legacyPlist)
        ])
        do {
            _ = try LocalBackupRestore.preview(unsafeAppleDouble, at: legacyTarget)
            fail("unsafe __MACOSX entry accepted")
        } catch BackupZIP.Failure.unsafe {}

        // 4. Renewal timestamp changing while backup page is open does not abort apply
        let renewalTarget = try locations(root.appendingPathComponent("renewal-while-open"))
        defer { renewalTarget.defaults.removePersistentDomain(forName: renewalTarget.domain) }
        renewalTarget.defaults.set(date.timeIntervalSince1970, forKey: "renewalReminderDate")
        let renewalPlan = try LocalBackupRestore.preview(zip, at: renewalTarget)
        renewalTarget.defaults.set(0.0, forKey: "renewalReminderDate")
        try LocalBackupRestore.apply(renewalPlan, at: renewalTarget)

        print("PASS skips __MACOSX/._*, root .DS_Store, empty Data(), soft-deleted records; handles legacy usesImage & renewal updates")
    }

    private static func extendedZIP64Checks(_ root: URL) throws {
        // 1. 0-entry empty ZIP returns .corrupt (not .tooLarge)
        let emptyZIP = root.appendingPathComponent("empty.zip")
        var eocd = Data(count: 22)
        eocd.writeU32(0x06054b50, at: 0)
        try eocd.write(to: emptyZIP)
        do {
            _ = try BackupZIP.Reader(url: emptyZIP)
            fail("0-entry ZIP did not fail")
        } catch BackupZIP.Failure.corrupt {}

        // 2. Standard ZIP64 with diskNumber/diskStart == 0xFFFF and ZIP64 EOCD Locator present even though counts < UInt16.max
        let payload = Data("hello-zip64-appnote-453".utf8)
        let crc = computeCRC32(payload)
        let zip64File = root.appendingPathComponent("zip64-locator-and-lfh.zip")
        var archive = Data()
        let entryName = Data("自媒体助手备份/设置与业务记录.plist".utf8)
        // LFH with size != max (payload.count) and compressed == UInt32.max, paired 16-byte 0x0001 (Original first, Compressed second)
        var lfhExtra = Data()
        lfhExtra.appendU16(0x0001)
        lfhExtra.appendU16(16)
        lfhExtra.appendU64(UInt64(payload.count))
        lfhExtra.appendU64(UInt64(payload.count))

        let localHeaderOffset = UInt64(archive.count)
        archive.appendU32(0x04034b50)
        archive.appendU16(45) // version needed 4.5 (ZIP64)
        archive.appendU16(0x0800) // UTF-8
        archive.appendU16(0) // method store
        archive.appendU16(0)
        archive.appendU16(0)
        archive.appendU32(crc)
        archive.appendU32(UInt32.max) // compressedSize sentinel in LFH
        archive.appendU32(UInt32(payload.count)) // originalSize fits in 32-bit!
        archive.appendU16(UInt16(entryName.count))
        archive.appendU16(UInt16(lfhExtra.count))
        archive.append(entryName)
        archive.append(lfhExtra)
        archive.append(payload)

        let cdOffset = UInt64(archive.count)
        var cdExtra = Data()
        cdExtra.appendU16(0x0001)
        cdExtra.appendU16(8)
        cdExtra.appendU64(UInt64(payload.count)) // only compressed is .max in CD!
        archive.appendU32(0x02014b50)
        archive.appendU16(45)
        archive.appendU16(45)
        archive.appendU16(0x0800)
        archive.appendU16(0)
        archive.appendU16(0)
        archive.appendU16(0)
        archive.appendU32(crc)
        archive.appendU32(UInt32.max)
        archive.appendU32(UInt32(payload.count))
        archive.appendU16(UInt16(entryName.count))
        archive.appendU16(UInt16(cdExtra.count))
        archive.appendU16(0) // comment
        archive.appendU16(0) // disk start
        archive.appendU16(0) // int attr
        archive.appendU32(0x81a4 << 16) // ext attr regular file
        archive.appendU32(UInt32(localHeaderOffset))
        archive.append(entryName)
        archive.append(cdExtra)
        let cdSize = UInt64(archive.count) - cdOffset

        let zip64EOCDOffset = UInt64(archive.count)
        archive.appendU32(0x06064b50)
        archive.appendU64(44)
        archive.appendU16(45)
        archive.appendU16(45)
        archive.appendU32(0) // disk number
        archive.appendU32(0) // cd disk start
        archive.appendU64(1) // entries on disk
        archive.appendU64(1) // total entries
        archive.appendU64(cdSize)
        archive.appendU64(cdOffset)

        // ZIP64 EOCD Locator
        archive.appendU32(0x07064b50)
        archive.appendU32(0)
        archive.appendU64(zip64EOCDOffset)
        archive.appendU32(1)

        // Standard EOCD with 0xFFFF disks and real 32-bit CD fields (< 0xFFFFFFFF)
        archive.appendU32(0x06054b50)
        archive.appendU16(UInt16.max)
        archive.appendU16(UInt16.max)
        archive.appendU16(1)
        archive.appendU16(1)
        archive.appendU32(UInt32(cdSize))
        archive.appendU32(UInt32(cdOffset))
        archive.appendU16(0)

        try archive.write(to: zip64File)
        let reader = try BackupZIP.Reader(url: zip64File)
        require(reader.entries.count == 1, "ZIP64 reader entry count mismatch")
        let extracted = root.appendingPathComponent("zip64-out.bin")
        let integrity = try reader.extract(reader.entries[0], to: extracted)
        let extractedData = try Data(contentsOf: extracted)
        require(integrity.bytes == UInt64(payload.count) && extractedData == payload,
                "ZIP64 paired LFH extract mismatch")

        // 3. cleanupTemporaryArchives cleans orphaned temp zip without touching non-backup files
        let staleZip = fm.temporaryDirectory.appendingPathComponent("自媒体助手备份-\(UUID().uuidString).zip")
        try Data("stale".utf8).write(to: staleZip)
        LocalBackupRestore.cleanupTemporaryArchives()
        require(!fm.fileExists(atPath: staleZip.path), "stale temporary backup zip was not cleaned")

        print("PASS rejects empty ZIP as .corrupt, reads ZIP64 Locator with 0xFFFF disks and APPNOTE 4.5.3 paired LFH sizes")
    }

    private static func writeStoredZIP(to url: URL, entries: [(name: String, isDirectory: Bool, data: Data)]) throws {
        var archive = Data()
        var central = Data()
        for entry in entries {
            let nameBytes = Data(entry.name.utf8)
            let crc = computeCRC32(entry.data)
            let offset = UInt32(archive.count)
            archive.appendU32(0x04034b50)
            archive.appendU16(20)
            archive.appendU16(0x0800)
            archive.appendU16(0)
            archive.appendU16(0)
            archive.appendU16(0)
            archive.appendU32(crc)
            archive.appendU32(UInt32(entry.data.count))
            archive.appendU32(UInt32(entry.data.count))
            archive.appendU16(UInt16(nameBytes.count))
            archive.appendU16(0)
            archive.append(nameBytes)
            archive.append(entry.data)

            central.appendU32(0x02014b50)
            central.appendU16(0x031e)
            central.appendU16(20)
            central.appendU16(0x0800)
            central.appendU16(0)
            central.appendU16(0)
            central.appendU16(0)
            central.appendU32(crc)
            central.appendU32(UInt32(entry.data.count))
            central.appendU32(UInt32(entry.data.count))
            central.appendU16(UInt16(nameBytes.count))
            central.appendU16(0)
            central.appendU16(0)
            central.appendU16(0)
            central.appendU16(0)
            central.appendU32(entry.isDirectory ? (0x41ed << 16) : (0x81a4 << 16))
            central.appendU32(offset)
            central.append(nameBytes)
        }
        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(central.count)
        archive.append(central)
        archive.appendU32(0x06054b50)
        archive.appendU16(0)
        archive.appendU16(0)
        archive.appendU16(UInt16(entries.count))
        archive.appendU16(UInt16(entries.count))
        archive.appendU32(cdSize)
        archive.appendU32(cdOffset)
        archive.appendU16(0)
        try archive.write(to: url)
    }

    private static func computeCRC32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xffffffff
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xedb88320 : (crc >> 1)
            }
        }
        return ~crc
    }

    @discardableResult
    private static func command(_ binary: String, _ arguments: [String], expected: Int32 = 0) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == expected else { fail("fixture subprocess exited \(process.terminationStatus)") }
        return process.terminationStatus
    }
}

private extension Data {
    mutating func appendU16(_ value: UInt16) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
    mutating func appendU32(_ value: UInt32) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
    mutating func appendU64(_ value: UInt64) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
    mutating func writeU32(_ value: UInt32, at offset: Int) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { replaceSubrange(offset..<(offset + 4), with: $0) }
    }
}

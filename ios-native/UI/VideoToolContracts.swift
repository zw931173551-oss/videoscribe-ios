import Foundation
import Combine
import OSLog

private let transcriptLibraryLog = Logger(subsystem: "com.videoscribe.private.local", category: "transcript-library")

/// Results must come from a real on-device recognition run.
struct TranscriptResult: Equatable, Codable {
    let transcript: String
    let keyPoints: [String]
    let warnings: [String]
    var segments: [TranscriptSegment] = []

    init(transcript: String, keyPoints: [String], warnings: [String] = []) {
        self.transcript = transcript
        self.keyPoints = keyPoints
        self.warnings = warnings
    }
}

/// The file is a local file URL owned or accessible by the application.
protocol OnDeviceTranscribing {
    func transcribe(fileURL: URL) async throws -> TranscriptResult
}

/// Return a local, readable video file. Never return a remote URL as a success.
protocol PlatformVideoDownloading {
    func download(shareText: String) async throws -> URL
}

/// Complete only after the video has been saved to the photo library.
protocol VideoSaving {
    func saveVideo(fileURL: URL) async throws
}

struct TranscriptSegment: Codable, Equatable, Identifiable {
    var id: UUID = UUID()
    let start: Double
    let end: Double
    var text: String
}
struct SavedTranscript: Codable, Identifiable {
    var id: UUID = UUID()
    var date = Date()
    var title: String
    var source: String
    var result: TranscriptResult
    var mediaPath: String?
}

struct SegmentRetryCandidate: Equatable {
    let original: TranscriptSegment
    let text: String
    let keyPoints: [String]
    let warnings: [String]
}

@MainActor
final class TranscriptLibrary: ObservableObject {
    @Published private(set) var records: [SavedTranscript] = []
    @Published private(set) var drafts: [UUID: SavedTranscript] = [:]
    @Published private(set) var draftWriteErrors: [UUID: String] = [:]
    @Published private(set) var draftMediaErrors: [UUID: String] = [:]
    @Published var storageError: String?
    @Published private(set) var draftReadError: String?
    @Published private(set) var deletionRecoveryWarning: String?
    private let file: URL
    private let root: URL
    private let draftDirectory: URL
    private let deletionFile: URL
    private var deletedIDs: Set<UUID> = []
    private var deletionIndexError: String?
    private var retained: [String: String] = [:]
    private var durableDraftMediaPaths: [UUID: String] = [:]
    private var needsReload = false

    var reviewRecords: [SavedTranscript] {
        (records.filter { drafts[$0.id] == nil } + Array(drafts.values)).sorted { $0.date > $1.date }
    }

    init(directory: URL? = nil) {
        let root = directory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        self.root = root
        file = root.appendingPathComponent("transcript-library-v1.json")
        draftDirectory = root.appendingPathComponent("TranscriptDrafts", isDirectory: true)
        deletionFile = root.appendingPathComponent("transcript-deletions-v1.json")
        reloadFromDisk()
    }

    func reloadFromDisk() {
        records = []
        drafts = [:]
        draftWriteErrors = [:]
        draftMediaErrors = [:]
        storageError = nil
        draftReadError = nil
        deletionRecoveryWarning = nil
        retained = [:]
        durableDraftMediaPaths = [:]
        needsReload = false
        deletedIDs = []
        deletionIndexError = nil
        if FileManager.default.fileExists(atPath: deletionFile.path) {
            do {
                let data = try Data(contentsOf: deletionFile)
                do {
                    deletedIDs = try JSONDecoder().decode(Set<UUID>.self, from: data)
                } catch {
                    quarantineCorruptFile(at: deletionFile, prefix: ".corrupt-transcript-deletions-")
                    deletedIDs = []
                    deletionIndexError = nil
                    deletionRecoveryWarning = "文稿删除队列记录已损坏并隔离，后续删除可正常继续。"
                    transcriptLibraryLog.error("Quarantined corrupt transcript-deletions-v1.json: \(error.localizedDescription, privacy: .public)")
                }
            } catch {
                deletionIndexError = "无法读取文稿删除记录，原文件已保留。"
            }
        }
        if FileManager.default.fileExists(atPath: file.path) {
            needsReload = true
            _ = loadExistingRecords()
        }
        loadDrafts()
        if !deletedIDs.isEmpty, !needsReload { finishDeletions() }
    }

    private func draftFile(_ id: UUID) -> URL { draftDirectory.appendingPathComponent(id.uuidString + ".json") }

    private func quarantineCorruptFile(at url: URL, prefix: String, suffix: String = ".json") {
        let fm = FileManager.default
        let target = url.deletingLastPathComponent()
            .appendingPathComponent(prefix + UUID().uuidString + suffix)
        do {
            try fm.moveItem(at: url, to: target)
        } catch {
            try? fm.removeItem(at: url)
        }
    }

    private func loadDrafts() {
        guard FileManager.default.fileExists(atPath: draftDirectory.path) else { return }
        do {
            let urls = try FileManager.default.contentsOfDirectory(
                at: draftDirectory,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
            for url in urls where url.pathExtension == "json" {
                guard let data = try? Data(contentsOf: url),
                      let entry = try? JSONDecoder().decode(SavedTranscript.self, from: data),
                      url.lastPathComponent == draftFile(entry.id).lastPathComponent else {
                    quarantineCorruptFile(at: url, prefix: ".corrupt-draft-", suffix: ".json.bak")
                    if deletionRecoveryWarning == nil {
                        deletionRecoveryWarning = "发现损坏的本机草稿文件，已隔离保留。"
                    }
                    continue
                }
                if deletedIDs.contains(entry.id) { continue }
                if let saved = records.first(where: { $0.id == entry.id }), saved.date >= entry.date { continue }
                drafts[entry.id] = entry
                if let mediaPath = entry.mediaPath {
                    durableDraftMediaPaths[entry.id] = mediaPath
                }
            }
        } catch { draftReadError = "本机草稿读取失败，原草稿文件已保留。" }
    }

    private func loadExistingRecords() -> Bool {
        guard needsReload else { return true }
        do {
            records = try JSONDecoder().decode([SavedTranscript].self, from: Data(contentsOf: file))
                .filter { !deletedIDs.contains($0.id) }
            needsReload = false
            storageError = nil
            return true
        } catch {
            storageError = "历史记录读取失败，原文件已保留。"
            return false
        }
    }
    func save(_ result: TranscriptResult, source: String, mediaURL: URL? = nil) {
        guard loadExistingRecords() else { return }
        do {
            let mediaPath = try mediaURL.map(retainMedia)
            let entry = SavedTranscript(title: String(result.transcript.prefix(32)), source: source, result: result, mediaPath: mediaPath)
            commit([entry] + records)
        } catch { storageError = "历史视频未保存：" + error.localizedDescription }
    }

    /// Keep text independently of the history index so it survives a failed archive write.
    func stage(_ result: TranscriptResult, id: UUID, source: String, mediaURL: URL?) -> String? {
        let previous = drafts[id] ?? records.first { $0.id == id }
        var entry = SavedTranscript(id: id, title: String(result.transcript.prefix(32)), source: source,
                                    result: result, mediaPath: previous?.mediaPath)
        var mediaError: String?
        if let mediaURL {
            do { entry.mediaPath = try retainMedia(mediaURL) }
            catch { mediaError = "草稿文字已保存，原素材未归档：\(error.localizedDescription)" }
        }
        if let previous, entry.date <= previous.date { entry.date = previous.date.addingTimeInterval(0.001) }
        drafts[id] = entry
        do {
            try FileManager.default.createDirectory(at: draftDirectory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(entry)
            try data.write(to: draftFile(id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            if let mediaPath = entry.mediaPath {
                durableDraftMediaPaths[id] = mediaPath
            } else {
                durableDraftMediaPaths.removeValue(forKey: id)
            }
            if let mediaError {
                draftMediaErrors[id] = mediaError
                draftWriteErrors[id] = mediaError
            } else {
                draftMediaErrors.removeValue(forKey: id)
                draftWriteErrors.removeValue(forKey: id)
            }
            return mediaError
        } catch {
            let message = "草稿暂未写入本机，请保留当前页面并重试保存：\(error.localizedDescription)"
            draftMediaErrors.removeValue(forKey: id)
            draftWriteErrors[id] = message
            return message
        }
    }

    func archiveDraft(_ id: UUID) -> String? {
        guard let entry = drafts[id] else { return "没有可保存的文稿。" }
        guard loadExistingRecords() else { return storageError }
        commit([entry] + records.filter { $0.id != id })
        if storageError == nil {
            // The archived date also lets a restart disregard a leftover draft after a successful commit.
            try? FileManager.default.removeItem(at: draftFile(id))
            drafts.removeValue(forKey: id)
            draftWriteErrors.removeValue(forKey: id)
            draftMediaErrors.removeValue(forKey: id)
            durableDraftMediaPaths.removeValue(forKey: id)
        }
        return storageError
    }

    /// Discard unsaved failed draft mutations and restore the last durable state on disk.
    func discardFailedDraft(_ id: UUID) -> SavedTranscript? {
        draftWriteErrors.removeValue(forKey: id)
        draftMediaErrors.removeValue(forKey: id)
        let url = draftFile(id)
        if let data = try? Data(contentsOf: url),
           let durable = try? JSONDecoder().decode(SavedTranscript.self, from: data),
           !deletedIDs.contains(durable.id) {
            let saved = records.first { $0.id == id }
            if saved == nil || durable.date > saved!.date {
                drafts[id] = durable
                if let path = durable.mediaPath { durableDraftMediaPaths[id] = path }
                else { durableDraftMediaPaths.removeValue(forKey: id) }
                return durable
            }
        }
        drafts.removeValue(forKey: id)
        durableDraftMediaPaths.removeValue(forKey: id)
        return records.first { $0.id == id }
    }

    private func retainMedia(_ mediaURL: URL) throws -> String {
        guard FileManager.default.isReadableFile(atPath: mediaURL.path) else { throw CocoaError(.fileReadNoSuchFile) }
        let base = root.standardizedFileURL.path + "/"
        let source = mediaURL.standardizedFileURL.path
        if source.hasPrefix(base) { return String(source.dropFirst(base.count)) }
        if let existing = retained[source], FileManager.default.fileExists(atPath: root.appendingPathComponent(existing).path) { return existing }
        let directory = root.appendingPathComponent("LibraryMedia", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = UUID().uuidString + "." + (mediaURL.pathExtension.isEmpty ? "mp4" : mediaURL.pathExtension)
        try FileManager.default.copyItem(at: mediaURL, to: directory.appendingPathComponent(name))
        let path = "LibraryMedia/" + name
        retained[source] = path
        return path
    }

    func mediaURL(for record: SavedTranscript) -> URL? {
        guard let path = record.mediaPath else { return nil }
        let url = root.appendingPathComponent(path).standardizedFileURL
        guard url.path.hasPrefix(root.standardizedFileURL.path + "/"), FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        return url
    }

    private static func normalizedPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    func retainsMedia(at url: URL) -> Bool {
        // An unreadable index may still contain a reference to this recording.
        if needsReload || draftReadError != nil || deletionIndexError != nil { return true }
        let path = Self.normalizedPath(url)
        if (records + Array(drafts.values)).contains(where: { entry in
            guard let relative = entry.mediaPath else { return false }
            return Self.normalizedPath(root.appendingPathComponent(relative)) == path
        }) {
            return true
        }
        for id in draftWriteErrors.keys {
            if let relative = durableDraftMediaPaths[id],
               Self.normalizedPath(root.appendingPathComponent(relative)) == path {
                return true
            }
            let draftURL = draftFile(id)
            if FileManager.default.fileExists(atPath: draftURL.path) {
                guard let data = try? Data(contentsOf: draftURL),
                      let durable = try? JSONDecoder().decode(SavedTranscript.self, from: data) else {
                    return true
                }
                if let relative = durable.mediaPath,
                   Self.normalizedPath(root.appendingPathComponent(relative)) == path {
                    return true
                }
            }
        }
        return false
    }

    func pruneOrphanMedia(keeping extraURLs: Set<URL> = []) {
        guard !needsReload,
              storageError == nil,
              draftReadError == nil,
              deletionIndexError == nil,
              draftWriteErrors.isEmpty,
              deletedIDs.isEmpty else { return }

        let fm = FileManager.default
        var keptPaths = Set(extraURLs.map(Self.normalizedPath))
        for entry in records + Array(drafts.values) {
            if let relative = entry.mediaPath {
                keptPaths.insert(Self.normalizedPath(root.appendingPathComponent(relative)))
            }
        }
        for relative in durableDraftMediaPaths.values {
            keptPaths.insert(Self.normalizedPath(root.appendingPathComponent(relative)))
        }

        for folderName in ["LibraryMedia", "DownloadedVideos"] {
            let directory = root.appendingPathComponent(folderName, isDirectory: true)
            guard fm.fileExists(atPath: directory.path),
                  let contents = try? fm.contentsOfDirectory(
                      at: directory,
                      includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                      options: [.skipsHiddenFiles]
                  ) else { continue }
            for item in contents {
                let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values?.isSymbolicLink != true, values?.isRegularFile == true else { continue }
                if !keptPaths.contains(Self.normalizedPath(item)) {
                    try? fm.removeItem(at: item)
                }
            }
        }
        retained = retained.filter { _, relative in
            fm.fileExists(atPath: root.appendingPathComponent(relative).path)
        }
    }

    func containsPendingDeletion(_ ids: Set<UUID>) -> Bool {
        guard !ids.isEmpty else { return false }
        if needsReload || deletionIndexError != nil { return true }
        if reviewRecords.contains(where: { ids.contains($0.id) }) { return true }
        return draftReadError != nil && ids.subtracting(deletedIDs).contains {
            FileManager.default.fileExists(atPath: draftFile($0).path)
        }
    }

    func delete(_ id: UUID) { delete([id]) }

    @discardableResult func delete(_ ids: Set<UUID>, keeping extraURLs: Set<URL> = []) -> Set<UUID> {
        guard !ids.isEmpty, loadExistingRecords() else { return [] }
        if let deletionIndexError {
            storageError = deletionIndexError
            return []
        }
        let removing = ids.intersection(reviewRecords.map(\.id))
        guard !removing.isEmpty else { return [] }
        let pending = deletedIDs.union(removing)
        do {
            // Commit before touching the index or drafts so a restart can finish cleanup.
            try JSONEncoder().encode(pending).write(to: deletionFile,
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            storageError = "文稿未删除：\(error.localizedDescription)"
            return []
        }
        deletedIDs = pending
        records.removeAll { removing.contains($0.id) }
        for id in removing {
            drafts.removeValue(forKey: id)
            draftWriteErrors.removeValue(forKey: id)
            draftMediaErrors.removeValue(forKey: id)
            durableDraftMediaPaths.removeValue(forKey: id)
        }
        finishDeletions(keeping: extraURLs)
        return removing
    }

    private func finishDeletions(keeping extraURLs: Set<URL> = []) {
        commit(records)
        guard storageError == nil else { return }
        do {
            for id in deletedIDs {
                try removeIfPresent(draftFile(id))
            }
            try removeIfPresent(deletionFile)
            deletedIDs.removeAll()
        } catch {
            storageError = "部分文稿文件尚未清理，重新打开应用后会重试。"
            return
        }
        pruneOrphanMedia(keeping: extraURLs)
    }

    private func removeIfPresent(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url) }
        catch let error as CocoaError where error.code == .fileNoSuchFile {}
    }

    private func commit(_ updated: [SavedTranscript]) {
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(updated)
            try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            records = updated
            storageError = nil
        } catch { storageError = "历史记录未保存：\(error.localizedDescription)" }
    }
}

extension TranscriptResult {
    func subtitleText() -> String {
        segments.compactMap { segment -> (start: Double, end: Double, text: String)? in
            let cleaned = segment.text
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            guard !cleaned.isEmpty else { return nil }
            let start = segment.start.isFinite ? max(0, segment.start) : 0
            let end = segment.end.isFinite ? max(start, segment.end) : start
            return (start, end, cleaned)
        }.enumerated().map { index, item in
            "\(index + 1)\n\(Self.clock(item.start)) --> \(Self.clock(item.end))\n\(item.text)"
        }.joined(separator: "\n\n")
    }
    private static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "00:00:00,000" }
        let clamped = min(max(0, seconds), 359_999.999)
        let ms = max(0, Int((clamped * 1000).rounded()))
        return String(format: "%02d:%02d:%02d,%03d", ms / 3600000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000)
    }
}

protocol ProgressTranscribing: OnDeviceTranscribing {
    func transcribe(fileURL: URL, progress: @escaping @Sendable (Double, String) -> Void) async throws -> TranscriptResult
}

protocol ProgressDownloading: PlatformVideoDownloading {
    func download(shareText: String, progress: @escaping @Sendable (Double?, String) -> Void) async throws -> URL
}

/// Selection uses the latest starting segment at overlapping boundaries.
enum ReviewTimeline {
    static func activeID(at time: Double, segments: [TranscriptSegment]) -> UUID? {
        guard time.isFinite, time >= 0 else { return nil }
        return segments.filter { time >= $0.start && time < $0.end }.max { $0.start < $1.start }?.id
            ?? segments.last.flatMap { abs(time - $0.end) < 0.1 ? $0.id : nil }
    }
}
extension TranscriptResult {
    func replacingSegment(_ id: UUID, text: String, keyPoints build: (String) -> [String]) -> TranscriptResult? {
        guard let index = segments.firstIndex(where: { $0.id == id }) else { return nil }
        var changed = segments
        changed[index].text = text
        let full = changed.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n")
        var result = TranscriptResult(transcript: full, keyPoints: build(full), warnings: warnings)
        result.segments = changed
        return result
    }
}

import Foundation
import Combine
import OSLog

private let toolArchiveLog = Logger(subsystem: "com.videoscribe.private.local", category: "tool-archive")

struct ToolRecord: Identifiable, Codable {
    enum Kind: String, Codable { case recording, textImage, audio, video, image }
    let id: UUID
    let date: Date
    let title: String
    let kind: Kind
    let filename: String
    var sourceName: String?
    var recordingReference: Bool?
}

struct OCRCorrection: Codable {
    static let filename = ".ocr-correction.plist"
    let base: String
    let text: String

    private static func url(for original: URL) -> URL {
        original.deletingLastPathComponent().appendingPathComponent(filename)
    }

    func data() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }

    func write(beside original: URL) throws {
        try data().write(to: Self.url(for: original), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func recover(beside original: URL, base: String) throws -> String? {
        do {
            let bytes = try Data(contentsOf: url(for: original))
            let draft = try PropertyListDecoder().decode(Self.self, from: bytes)
            return draft.base == base && draft.text != base ? draft.text : nil
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }

    static func removeAfterSaving(beside original: URL) {
        // A leftover copy is harmless because recovery only applies to the base it edited.
        try? FileManager.default.removeItem(at: url(for: original))
    }

    static func exists(beside original: URL) -> Bool {
        FileManager.default.fileExists(atPath: url(for: original).path)
    }
}

struct HistoryDeletionRequest: Codable {
    var transcripts: Set<UUID>
    var tools: Set<UUID>
}

@MainActor final class ToolArchive: ObservableObject {
    @Published private(set) var items: [ToolRecord] = []
    @Published private(set) var loadError: String?
    @Published private(set) var deletionError: String?
    @Published private(set) var deletionWarning: String?
    @Published private var imageTexts: [UUID: String] = [:]
    private let root: URL
    private let recordings: URL
    private let deletionRequestFile: URL
    private let deletedMetadata = ".deleted-record.json"
    private let fm = FileManager.default
    init(directory: URL? = nil) {
        let documents = directory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        root = documents.appendingPathComponent("ToolRecords", isDirectory: true)
        recordings = documents.appendingPathComponent("CaptureRecordings", isDirectory: true)
        deletionRequestFile = documents.appendingPathComponent("pending-history-deletion-v1.json")
        reloadFromDisk()
    }

    func reloadFromDisk() {
        items.removeAll()
        imageTexts.removeAll()
        loadError = nil
        deletionError = nil
        deletionWarning = nil
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            for dir in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
                let name = dir.lastPathComponent
                if name.hasPrefix(".staging-"), UUID(uuidString: String(name.dropFirst(".staging-".count))) != nil {
                    try? fm.removeItem(at: dir)
                    continue
                }
                if name.hasPrefix(".") { continue }
                do {
                    let metadata = dir.appendingPathComponent("record.json")
                    if !fm.fileExists(atPath: metadata.path), fm.fileExists(atPath: dir.appendingPathComponent(deletedMetadata).path) {
                        continue
                    }
                    let record = try readRecord(metadata, directory: dir)
                    items.append(record)
                } catch { loadError = "部分记录无法读取，原文件已保留。" }
            }
            items.sort { $0.date > $1.date }
        } catch { loadError = error.localizedDescription }
    }

    func file(_ record: ToolRecord) -> URL {
        let parent = record.recordingReference == true ? recordings : root.appendingPathComponent(record.id.uuidString)
        return parent.appendingPathComponent(record.filename)
    }

    func matches(_ record: ToolRecord, query: String) -> Bool {
        query.isEmpty || record.title.localizedStandardContains(query)
            || record.sourceName?.localizedStandardContains(query) == true
            || imageTexts[record.id]?.localizedStandardContains(query) == true
    }

    func updateOCRText(_ text: String, for id: UUID) { imageTexts[id] = text }

    func loadOCRSearchText() async {
        struct SearchFields: Decodable { let text: String }
        let missing = items.filter { $0.kind == .textImage && imageTexts[$0.id] == nil }
        for item in missing {
            guard !Task.isCancelled else { return }
            let path = file(item)
            let text: String? = await Task.detached(priority: .utility) {
                guard let bytes = try? Data(contentsOf: path, options: .mappedIfSafe),
                      let original = try? PropertyListDecoder().decode(SearchFields.self, from: bytes) else {
                    return nil
                }
                do {
                    return try OCRCorrection.recover(beside: path, base: original.text) ?? original.text
                } catch {
                    return nil
                }
            }.value
            if let text, items.contains(where: { $0.id == item.id }), imageTexts[item.id] == nil {
                imageTexts[item.id] = text
            }
        }
    }

    func queuedDeletion() throws -> HistoryDeletionRequest? {
        let data: Data
        do {
            data = try Data(contentsOf: deletionRequestFile)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
        do {
            return try JSONDecoder().decode(HistoryDeletionRequest.self, from: data)
        } catch {
            let quarantined = deletionRequestFile.deletingLastPathComponent()
                .appendingPathComponent(".corrupt-pending-history-deletion-\(UUID().uuidString).json")
            do {
                try fm.moveItem(at: deletionRequestFile, to: quarantined)
            } catch {
                try? fm.removeItem(at: deletionRequestFile)
            }
            deletionWarning = "历史删除队列文件已损坏并已安全隔离，后续删除可正常继续。"
            toolArchiveLog.error("Quarantined corrupt pending-history-deletion-v1.json: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func queueDeletion(_ request: HistoryDeletionRequest) throws -> HistoryDeletionRequest {
        let previous = try queuedDeletion()
        let confirmed = HistoryDeletionRequest(transcripts: request.transcripts.union(previous?.transcripts ?? []),
                                               tools: request.tools.union(previous?.tools ?? []))
        try JSONEncoder().encode(confirmed).write(to: deletionRequestFile,
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return confirmed
    }

    func finishQueuedDeletion(_ request: HistoryDeletionRequest, library: TranscriptLibrary) throws {
        guard !library.containsPendingDeletion(request.transcripts) else { return }
        for id in request.tools {
            let directory = root.appendingPathComponent(id.uuidString)
            let metadata = directory.appendingPathComponent("record.json")
            if fm.fileExists(atPath: metadata.path) {
                do {
                    _ = try readRecord(metadata, directory: directory)
                    return
                } catch is DecodingError {
                    toolArchiveLog.error("Skipping corrupt tool record \(id.uuidString, privacy: .public) in queued deletion")
                    continue
                } catch let error as CocoaError where error.code == .fileReadCorruptFile {
                    toolArchiveLog.error("Skipping invalid tool record \(id.uuidString, privacy: .public) in queued deletion")
                    continue
                }
            }
        }
        try removeIfPresent(deletionRequestFile)
    }

    @discardableResult func delete(_ ids: Set<UUID>, keepRecording: (URL) -> Bool) -> Set<UUID> {
        var removed: Set<UUID> = []
        for item in items where ids.contains(item.id) {
            let directory = root.appendingPathComponent(item.id.uuidString)
            do {
                // Move just the index entry. A document can still use this directory's media.
                try fm.moveItem(at: directory.appendingPathComponent("record.json"),
                                to: directory.appendingPathComponent(deletedMetadata))
                removed.insert(item.id)
                imageTexts.removeValue(forKey: item.id)
            } catch { continue }
        }
        items.removeAll { removed.contains($0.id) }
        finishDeletions(keepRecording: keepRecording)
        if removed.count < ids.count { deletionError = "有记录暂未删除，重新打开应用后会重试。" }
        return removed
    }

    func finishDeletions(keepRecording: (URL) -> Bool) {
        deletionError = nil
        do {
            let directories = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            for directory in directories {
                let name = directory.lastPathComponent
                do {
                    if name.hasPrefix(".purge-"), UUID(uuidString: String(name.dropFirst(".purge-".count))) != nil {
                        try fm.removeItem(at: directory)
                        continue
                    }
                    guard UUID(uuidString: name) != nil else { continue }
                    let metadata = directory.appendingPathComponent(deletedMetadata)
                    guard fm.fileExists(atPath: metadata.path),
                          !fm.fileExists(atPath: directory.appendingPathComponent("record.json").path) else { continue }
                    let item = try readRecord(metadata, directory: directory)
                    let source = file(item)
                    if item.recordingReference == true {
                        // Clear the recovery marker only after the deletion is committed.
                        try removeIfPresent(source.deletingPathExtension().appendingPathExtension("pending"))
                        if loadError != nil || items.contains(where: { file($0) == source }) { continue }
                    }
                    if keepRecording(source) { continue }
                    if item.recordingReference == true { try removeIfPresent(source) }
                    // Any interruption during recursive removal can be retried by directory name alone.
                    let purging = root.appendingPathComponent(".purge-" + item.id.uuidString)
                    try fm.moveItem(at: directory, to: purging)
                    try fm.removeItem(at: purging)
                } catch { deletionError = "有已删除记录的文件尚未清理，重新打开应用后会重试。" }
            }
        } catch { deletionError = "暂时无法检查已删除的本机记录。" }
    }

    private func readRecord(_ metadata: URL, directory: URL) throws -> ToolRecord {
        let record = try JSONDecoder().decode(ToolRecord.self, from: Data(contentsOf: metadata))
        guard record.id.uuidString == directory.lastPathComponent,
              record.filename == URL(fileURLWithPath: record.filename).lastPathComponent,
              !["", ".", ".."].contains(record.filename),
              record.recordingReference != true || record.kind == .recording else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return record
    }

    private func removeIfPresent(_ url: URL) throws {
        do { try fm.removeItem(at: url) }
        catch let error as CocoaError where error.code == .fileNoSuchFile {}
    }

    @discardableResult func save(_ source: URL, title: String, kind: ToolRecord.Kind,
                                 sourceName: String? = nil, correction: OCRCorrection? = nil) throws -> ToolRecord {
        guard source.isFileURL, fm.isReadableFile(atPath: source.path) else { throw CocoaError(.fileReadNoSuchFile) }
        let referenced = kind == .recording && source.deletingLastPathComponent().standardizedFileURL.path == recordings.standardizedFileURL.path
        if referenced, let existing = items.first(where: { $0.recordingReference == true && $0.filename == source.lastPathComponent }) { return existing }
        let id = UUID()
        let ext = source.pathExtension
        let name = referenced ? source.lastPathComponent : (ext.isEmpty ? "result" : "result." + ext)
        let record = ToolRecord(id: id, date: Date(), title: title, kind: kind, filename: name, sourceName: sourceName, recordingReference: referenced)
        let staging = root.appendingPathComponent(".staging-" + id.uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { if fm.fileExists(atPath: staging.path) { try? fm.removeItem(at: staging) } }
        let archivedSource = staging.appendingPathComponent(name)
        if !referenced { try fm.copyItem(at: source, to: archivedSource) }
        if kind == .textImage, let correction { try correction.write(beside: archivedSource) }
        try JSONEncoder().encode(record).write(to: staging.appendingPathComponent("record.json"),
                                              options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try fm.moveItem(at: staging, to: root.appendingPathComponent(id.uuidString))
        items.insert(record, at: 0)
        return record
    }
}

#if !os(iOS)
// Legacy export writer for compatibility fixtures and local tests.
enum LocalBackup {
    static func create(documents: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0],
                       support: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0],
                       preferences: [String: Any] = UserDefaults.standard.dictionaryRepresentation()) throws -> URL {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let contents = scratch.appendingPathComponent("自媒体助手备份")
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        for (root, names) in [(documents, ["transcript-library-v1.json", "transcript-deletions-v1.json", "pending-history-deletion-v1.json", "TranscriptDrafts", "LibraryMedia", "DownloadedVideos", "ToolRecords", "CaptureRecordings"]), (support, ["OfflineBriefs", "brief-text-v1.json", "appearance-background.jpg"])] {
            for name in names {
                let file = root.appendingPathComponent(name)
                guard fm.fileExists(atPath: file.path) else { continue }
                let destination = contents.appendingPathComponent(name)
                if name == "ToolRecords" {
                    try fm.createDirectory(at: destination, withIntermediateDirectories: true)
                    for record in try fm.contentsOfDirectory(at: file, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) {
                        try fm.copyItem(at: record, to: destination.appendingPathComponent(record.lastPathComponent))
                    }
                } else {
                    try fm.copyItem(at: file, to: destination)
                }
            }
        }
        let keys = ["creator.deals.v1", "creator.shots.v1", "creator.metrics.v1", "creator.public.v1", "creator.period.v1", "creator.myProfile.link", "creator.myProfile.uid", "bf.rules.terms", "renewalReminderDate"]
        let prefs = preferences.filter { keys.contains($0.key) || $0.key.hasPrefix("appearance.") || $0.key.hasPrefix("brief-checklist.v1.") }
        try PropertyListSerialization.data(fromPropertyList: prefs, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("设置与业务记录.plist"))
        let exported = fm.temporaryDirectory.appendingPathComponent("自媒体助手备份-" + UUID().uuidString + ".zip")
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: contents, options: .forUploading, error: &coordinationError) { zipped in
            do { try fm.copyItem(at: zipped, to: exported) } catch { copyError = error }
        }
        if let err = coordinationError ?? copyError as NSError? { try? fm.removeItem(at: exported); throw err }
        return exported
    }
}
#endif

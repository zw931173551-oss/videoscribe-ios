import Foundation
import Darwin
import CoreFoundation
import ImageIO
#if os(iOS)
import UIKit
#endif

enum LocalBackupRestore {
    struct Locations {
        let documents: URL
        let support: URL
        let defaults: UserDefaults
        let domain: String

        static var current: Self {
            let fm = FileManager.default
            return Self(documents: fm.urls(for: .documentDirectory, in: .userDomainMask)[0],
                        support: fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0],
                        defaults: .standard,
                        domain: Bundle.main.bundleIdentifier ?? "VideoScribe")
        }

        var preferences: [String: Any] { defaults.persistentDomain(forName: domain) ?? [:] }
    }

    enum Failure: LocalizedError {
        case unknown, invalid(String), changed, recoveryNeeded, space
        var errorDescription: String? {
            switch self {
            case .unknown: return "没有找到自媒体助手备份中的数据。"
            case .invalid(let name): return "无法核对“\(name)”的数据，已停止导入。"
            case .changed: return "检测到本机数据已变化，请重新生成备份或恢复预览。"
            case .recoveryNeeded: return "恢复未能完成回滚。请先重开应用以继续恢复原数据。"
            case .space: return "可用空间不足。清理空间后可重新尝试。"
            }
        }
    }

    struct Summary: Identifiable {
        let id: String
        var added = 0
        var identical = 0
        var conflicts = 0
    }

    struct Note: Identifiable {
        enum Kind: String {
            case conflict = "保留本机", metrics = "已保留多个样本", missing = "素材未恢复", skipped = "跳过"
        }
        let id: Int
        let kind: Kind
        let category: String
        let name: String
    }

    struct Plan {
        let legacy: Bool
        let summaries: [Summary]
        let notes: [Note]
        fileprivate let stage: Stage
        fileprivate let operations: [Operation]
        fileprivate let preferenceChanges: Data
        fileprivate let preferenceBaseline: Data
        fileprivate let fingerprint: [String: Stamp]

        var hasChanges: Bool {
            !operations.isEmpty || !LocalBackupRestore.readPlist(preferenceChanges).isEmpty
        }
    }

    private enum Bucket: String, CaseIterable {
        case transcripts = "transcript-library-v1.json"
        case drafts = "TranscriptDrafts"
        case deletedIDs = "transcript-deletions-v1.json"
        case pendingDeletion = "pending-history-deletion-v1.json"
        case libraryMedia = "LibraryMedia"
        case downloads = "DownloadedVideos"
        case tools = "ToolRecords"
        case recordings = "CaptureRecordings"
        case offlineBriefs = "OfflineBriefs"
        case writtenBriefs = "brief-text-v1.json"
        case background = "appearance-background.jpg"

        var inSupport: Bool {
            self == .offlineBriefs || self == .writtenBriefs || self == .background
        }

        var file: Bool {
            switch self {
            case .transcripts, .deletedIDs, .pendingDeletion, .writtenBriefs, .background: return true
            default: return false
            }
        }

        var label: String {
            switch self {
            case .transcripts: return "已保存文稿"
            case .drafts: return "待保存文稿"
            case .deletedIDs, .pendingDeletion: return "历史删除状态"
            case .libraryMedia: return "文稿关联素材"
            case .downloads: return "已下载视频"
            case .tools: return "本机处理记录"
            case .recordings: return "现场录音"
            case .offlineBriefs: return "离线商单资料"
            case .writtenBriefs: return "商单文字记录"
            case .background: return "自选背景照片"
            }
        }

        func root(_ locations: Locations) -> URL { inSupport ? locations.support : locations.documents }

        func allows(_ parts: [String], directory: Bool) -> Bool {
            if file { return parts.count == 1 && !directory }
            if parts.count == 1 { return directory }
            let item = parts[1]
            guard !item.hasPrefix(".") else { return false }
            switch self {
            case .tools:
                guard Self.uuidName(item) else { return false }
                if parts.count == 2 { return directory }
                guard parts.count == 3, !directory else { return false }
                return [".deleted-record.json", ".ocr-correction.plist"].contains(parts[2]) || !parts[2].hasPrefix(".")
            case .drafts, .recordings:
                let filename = URL(fileURLWithPath: item)
                let ext = filename.pathExtension
                let allowed = self == .drafts ? ["json"] : ["caf", "pending"]
                return parts.count == 2 && !directory && allowed.contains(ext) && Self.uuidName(filename.deletingPathExtension().lastPathComponent)
            case .offlineBriefs:
                guard item.count == 64, item.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return false }
                if parts.count == 2 { return directory }
                guard parts.count == 3, !directory else { return false }
                let asset = parts[2]
                return ["manifest.json", "index.html"].contains(asset)
                    || asset.range(of: #"^[0-9]+\.(png|mp4)$"#, options: .regularExpression) != nil
            case .libraryMedia, .downloads:
                return parts.count == 2 && !directory
            default:
                return false
            }
        }

        static func uuidName(_ name: String) -> Bool {
            UUID(uuidString: name)?.uuidString == name
        }
    }

    fileprivate struct Stamp: Equatable {
        let size: UInt64
        let modified: Date
        let inode: UInt64

        init(_ url: URL) throws {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attrs[.type] as? FileAttributeType != .typeSymbolicLink,
                  let size = attrs[.size] as? NSNumber,
                  let date = attrs[.modificationDate] as? Date,
                  let number = attrs[.systemFileNumber] as? NSNumber else { throw BackupZIP.Failure.unsafe }
            self.size = size.uint64Value
            modified = date
            inode = number.uint64Value
        }
    }

    fileprivate final class Stage {
        let directory: URL

        init(_ parent: URL) throws {
            directory = parent.appendingPathComponent("preview-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }

        deinit { try? FileManager.default.removeItem(at: directory) }
    }

    fileprivate struct Operation {
        let path: String
        let source: URL
        var replacing = false
    }

    private struct Manifest: Codable {
        let format: String
        let version: Int
        let files: [String: BackupZIP.Integrity]
    }

    private static let fm = FileManager.default
    private static let archiveRoot = "自媒体助手备份"
    private static let preferencesFile = "设置与业务记录.plist"
    private static let manifestFile = "备份清单-v1.json"
    private static let format = "com.videoscribe.local-backup"
    private static let transaction = ".backup-restore-v1"
    private static let workspace = ".backup-staging"
    private static let maxMetadata = 64 * 1024 * 1024
    private static let maxPlistMetadata = 4 * 1024 * 1024
    private static let maxBackgroundImage = 25 * 1024 * 1024
    private static let maxBriefChecklists = 500
    private static let lock = NSLock()

    static func create(at locations: Locations = .current) throws -> URL {
        try createSnapshot(at: locations) {}
    }

    #if BACKUP_RESTORE_TESTS
    static func createForTesting(at locations: Locations, afterCopy: () throws -> Void) throws -> URL {
        try createSnapshot(at: locations, afterCopy: afterCopy)
    }
    #endif

    private static func createSnapshot(at locations: Locations, afterCopy: () throws -> Void) throws -> URL {
        lock.lock()
        defer { lock.unlock() }
        let baseline = try inventory(locations)
        let totalSize = baseline.values.reduce(UInt64(0)) { partial, stamp in
            guard stamp.size <= BackupZIP.maxBytes - partial else { return BackupZIP.maxBytes + 1 }
            return partial + stamp.size
        }
        guard totalSize <= BackupZIP.maxBytes else { throw BackupZIP.Failure.tooLarge }
        try requireFreeSpace(at: fm.temporaryDirectory, needed: totalSize * 2 + 24 * 1024 * 1024)

        let prefs = filteredPreferences(locations.preferences)
        let stage = try Stage(fm.temporaryDirectory)
        let directory = stage.directory.appendingPathComponent(archiveRoot, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var manifest: [String: BackupZIP.Integrity] = [:]
        var total: UInt64 = 0
        for relative in baseline.keys.sorted() {
            guard let stamp = baseline[relative], stamp.size <= BackupZIP.maxBytes - total
            else { throw BackupZIP.Failure.tooLarge }
            let integrity = try BackupZIP.copyAndHash(liveURL(relative, locations), to: directory.appendingPathComponent(relative))
            guard integrity.bytes == stamp.size else { throw Failure.changed }
            total += integrity.bytes
            manifest[relative] = integrity
        }
        try afterCopy()
        let plist = directory.appendingPathComponent(preferencesFile)
        try encodePlist(prefs).write(to: plist)
        manifest[preferencesFile] = try BackupZIP.copyAndHash(plist)
        guard manifest.count + 1 <= BackupZIP.maxCount else { throw BackupZIP.Failure.tooLarge }
        guard try inventory(locations) == baseline,
              dictionariesEqualIgnoringRenewal(prefs, filteredPreferences(locations.preferences)) else {
            throw Failure.changed
        }
        let index = Manifest(format: format, version: 1, files: manifest)
        try JSONEncoder.sorted.encode(index).write(to: directory.appendingPathComponent(manifestFile))
        let output = fm.temporaryDirectory.appendingPathComponent(archiveRoot + "-" + UUID().uuidString + ".zip")
        var coordinationError: NSError?
        var moveError: Error?
        NSFileCoordinator().coordinate(readingItemAt: directory, options: .forUploading, error: &coordinationError) { zipped in
            do {
                do { try fm.moveItem(at: zipped, to: output) }
                catch { try fm.copyItem(at: zipped, to: output) }
            } catch {
                moveError = error
            }
        }
        try? fm.removeItem(at: stage.directory)
        do {
            if let error = coordinationError as Error? ?? moveError { throw error }
            let reader = try BackupZIP.Reader(url: output)
            var verified = [String: BackupZIP.Integrity]()
            for entry in reader.entries {
                guard let path = try relativePath(for: entry), !entry.isDirectory else { continue }
                let integrity = try reader.extract(entry, to: nil)
                if path != manifestFile { verified[path] = integrity }
            }
            guard verified == manifest else { throw BackupZIP.Failure.corrupt }
            return output
        } catch {
            try? fm.removeItem(at: output)
            throw error
        }
    }

    static func preview(_ archive: URL, at locations: Locations = .current) throws -> Plan {
        lock.lock()
        defer { lock.unlock() }
        guard !fm.fileExists(atPath: transactionURL(locations).path) else { throw Failure.recoveryNeeded }
        let accessed = archive.startAccessingSecurityScopedResource()
        defer { if accessed { archive.stopAccessingSecurityScopedResource() } }
        let stage = try Stage(locations.support.appendingPathComponent(workspace))
        let extracted = stage.directory.appendingPathComponent("source", isDirectory: true)
        let file = try BackupZIP.Reader(url: archive)
        let bytes = file.entries.reduce(UInt64(0)) { $0 + $1.size }
        let reserve = min(bytes / 4, 64 * 1024 * 1024) + 24 * 1024 * 1024
        try requireFreeSpace(at: stage.directory, needed: bytes + reserve)
        let legacy = !file.entries.contains { !$0.isDirectory && $0.name == archiveRoot + "/" + manifestFile }
        var imported = [String: BackupZIP.Integrity]()
        var recognized = false
        for entry in file.entries {
            let relative = try relativePath(for: entry, allowLegacyStaging: legacy)
            let path = relative.flatMap { entry.isDirectory ? nil : $0 }
            if let path {
                recognized = true
                try guardMetadataSize(path, bytes: entry.size)
            }
            let checked = try file.extract(entry, to: path.map { extracted.appendingPathComponent($0) })
            if let path { imported[path] = checked }
        }
        guard recognized, imported[preferencesFile] != nil else { throw Failure.unknown }
        imported.removeValue(forKey: manifestFile)
        if !legacy {
            let index: Manifest = try decode(Manifest.self, from: extracted.appendingPathComponent(manifestFile), label: "备份清单")
            guard index.format == format, index.version == 1, index.files == imported else { throw BackupZIP.Failure.corrupt }
        }

        let baseline = try inventory(locations)
        let prefs = filteredPreferences(locations.preferences)
        var merge = Merger(stage: stage, extracted: extracted, locations: locations, source: imported, local: baseline)
        try merge.build(prefs: prefs)
        guard try inventory(locations) == baseline,
              dictionariesEqualIgnoringRenewal(prefs, filteredPreferences(locations.preferences)) else {
            throw Failure.changed
        }
        return Plan(legacy: legacy, summaries: merge.summaries.values.sorted { $0.id < $1.id },
                    notes: merge.notes, stage: stage, operations: merge.operations,
                    preferenceChanges: try encodePlist(merge.preferences), preferenceBaseline: try encodePlist(prefs),
                    fingerprint: baseline)
    }

    private static func relativePath(for entry: BackupZIP.Entry, allowLegacyStaging: Bool = false) throws -> String? {
        var parts = entry.name.split(separator: "/").map(String.init)
        var appleDouble = false
        if parts.first == "__MACOSX" {
            appleDouble = true
            parts.removeFirst()
            if parts.isEmpty {
                if entry.isDirectory { return nil }
                throw BackupZIP.Failure.unsafe
            }
            if !entry.isDirectory {
                guard let last = parts.last, last.hasPrefix("._"), entry.size <= 1024 * 1024
                else { throw BackupZIP.Failure.unsafe }
                parts[parts.count - 1] = String(last.dropFirst(2))
            }
        } else if !entry.isDirectory, let last = parts.last, last.hasPrefix("._"), entry.size <= 1024 * 1024 {
            appleDouble = true
            parts[parts.count - 1] = String(last.dropFirst(2))
        }
        guard parts.first == archiveRoot else { throw BackupZIP.Failure.unsafe }
        parts.removeFirst()
        if parts.isEmpty {
            if entry.isDirectory || appleDouble { return nil }
            throw BackupZIP.Failure.unsafe
        }
        if parts.count == 1 && [preferencesFile, manifestFile].contains(parts[0]), !entry.isDirectory {
            return appleDouble ? nil : parts[0]
        }
        if parts.last == ".DS_Store", !entry.isDirectory, entry.size <= 1024 * 1024 {
            parts.removeLast()
            if parts.isEmpty { return nil }
            if allowLegacyStaging, parts.count >= 2, parts[0] == Bucket.offlineBriefs.rawValue,
               parts[1].hasPrefix("."), Bucket.uuidName(String(parts[1].dropFirst())) {
                var comparable = parts
                comparable[1] = String(repeating: "0", count: 64)
                guard Bucket.offlineBriefs.allows(comparable, directory: true) else { throw BackupZIP.Failure.unsafe }
                return nil
            }
            guard let bucket = parts.first.flatMap(Bucket.init(rawValue:)), bucket.allows(parts, directory: true)
            else { throw BackupZIP.Failure.unsafe }
            return nil
        }
        if allowLegacyStaging, parts.count >= 2, parts[0] == Bucket.offlineBriefs.rawValue,
           parts[1].hasPrefix("."), Bucket.uuidName(String(parts[1].dropFirst())) {
            var comparable = parts
            comparable[1] = String(repeating: "0", count: 64)
            let allowed = appleDouble
                ? (Bucket.offlineBriefs.allows(comparable, directory: false) || Bucket.offlineBriefs.allows(comparable, directory: true))
                : Bucket.offlineBriefs.allows(comparable, directory: entry.isDirectory)
            guard allowed else { throw BackupZIP.Failure.unsafe }
            return nil
        }
        guard let bucket = parts.first.flatMap(Bucket.init(rawValue:)) else { throw BackupZIP.Failure.unsafe }
        if appleDouble {
            let allowed = entry.isDirectory
                ? bucket.allows(parts, directory: true)
                : (bucket.allows(parts, directory: false) || bucket.allows(parts, directory: true))
            guard allowed else { throw BackupZIP.Failure.unsafe }
            return nil
        }
        guard bucket.allows(parts, directory: entry.isDirectory) else { throw BackupZIP.Failure.unsafe }
        return parts.joined(separator: "/")
    }

    private static func requireFreeSpace(at directory: URL, needed: UInt64) throws {
        let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        let available = values?.volumeAvailableCapacityForImportantUsage ?? values?.volumeAvailableCapacity.map(Int64.init)
        if let available, available >= 0, UInt64(available) < needed {
            throw Failure.space
        }
    }

    private static func guardMetadataSize(_ path: String, bytes: UInt64) throws {
        let parts = path.split(separator: "/")
        let last = parts.last ?? ""
        if last.hasSuffix(".plist") {
            guard bytes <= UInt64(maxPlistMetadata) else { throw BackupZIP.Failure.tooLarge }
        } else if path == Bucket.background.rawValue {
            guard bytes <= UInt64(maxBackgroundImage) else { throw BackupZIP.Failure.tooLarge }
        } else if last.hasSuffix(".json") {
            guard bytes <= UInt64(maxMetadata) else { throw BackupZIP.Failure.tooLarge }
        } else if last.hasSuffix(".vocr") {
            guard bytes <= UInt64(maxMetadata + 4 * 1024 * 1024) else { throw BackupZIP.Failure.tooLarge }
        }
    }

    private static func inventory(_ locations: Locations) throws -> [String: Stamp] {
        var found: [String: Stamp] = [:]
        var names = Set<String>()
        func visit(_ url: URL, _ parts: [String], _ bucket: Bucket) throws {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
            let isDirectory = values.isDirectory == true
            if values.isSymbolicLink == true {
                if bucket.allows(parts, directory: true) || bucket.allows(parts, directory: false) {
                    throw BackupZIP.Failure.unsafe
                }
                return
            }
            guard bucket.allows(parts, directory: isDirectory) else { return }
            let relative = parts.joined(separator: "/")
            guard names.insert(BackupZIP.normalized(relative)).inserted else { throw BackupZIP.Failure.unsafe }
            if isDirectory {
                for child in try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                    try visit(child, parts + [child.lastPathComponent], bucket)
                }
            } else {
                guard values.isRegularFile == true else { throw BackupZIP.Failure.unsafe }
                let stamp = try Stamp(url)
                try guardMetadataSize(relative, bytes: stamp.size)
                found[relative] = stamp
            }
        }
        for bucket in Bucket.allCases {
            let url = bucket.root(locations).appendingPathComponent(bucket.rawValue, isDirectory: !bucket.file)
            if try present(url) { try visit(url, [bucket.rawValue], bucket) }
        }
        return found
    }

    private static func present(_ url: URL) throws -> Bool {
        do {
            _ = try url.resourceValues(forKeys: [.isRegularFileKey])
            return true
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return false
        }
    }

    private static func liveURL(_ path: String, _ locations: Locations) throws -> URL {
        guard BackupZIP.isSafePath(path),
              let bucket = path.split(separator: "/").first.flatMap({ Bucket(rawValue: String($0)) })
        else { throw BackupZIP.Failure.unsafe }
        return bucket.root(locations).appendingPathComponent(path)
    }

    private static func bytes(_ url: URL, limit: Int = maxMetadata) throws -> Data {
        guard try Stamp(url).size <= limit else { throw BackupZIP.Failure.tooLarge }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    private static func decode<T: Decodable>(_ type: T.Type, from url: URL, label: String) throws -> T {
        do { return try JSONDecoder().decode(type, from: bytes(url)) }
        catch { throw Failure.invalid(label) }
    }

    private static func encodePlist(_ values: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
    }

    private static func requirePlist(_ bytes: Data) throws -> [String: Any] {
        guard let values = try PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any]
        else { throw Failure.invalid("设置与业务记录") }
        return values
    }

    private static func readPlist(_ bytes: Data) -> [String: Any] { (try? requirePlist(bytes)) ?? [:] }

    private static func dictionariesEqual(_ first: [String: Any], _ second: [String: Any]) -> Bool {
        NSDictionary(dictionary: first).isEqual(to: second)
    }

    private static func dictionariesEqualIgnoringRenewal(_ first: [String: Any], _ second: [String: Any]) -> Bool {
        let f = first.filter { $0.key != "renewalReminderDate" }
        let s = second.filter { $0.key != "renewalReminderDate" }
        return NSDictionary(dictionary: f).isEqual(to: s)
    }

    private static let preferenceLabels: [String: String] = [
        "creator.deals.v1": "财务记录", "creator.shots.v1": "拍摄分镜",
        "creator.metrics.v1": "作品数据", "creator.public.v1": "公开账号数据",
        "creator.period.v1": "涨粉周期记录", "creator.myProfile.link": "我的账号链接",
        "creator.myProfile.uid": "我的账号标识", "bf.rules.terms": "拍摄规则",
        "renewalReminderDate": "续签提醒日期", "appearance.background": "背景选项",
        "appearance.usesImage": "背景选项", "appearance.palette": "背景选项",
        "appearance.fade": "照片淡化", "appearance.presetFade": "预设淡化"
    ]

    private static func filteredPreferences(_ values: [String: Any]) -> [String: Any] {
        values.filter { preferenceLabels[$0.key] != nil || $0.key.hasPrefix("brief-checklist.v1.") }
    }
}

private extension JSONEncoder {
    static var sorted: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

private extension LocalBackupRestore {
    struct Merger {
        let stage: Stage
        let extracted: URL
        let locations: Locations
        let source: [String: BackupZIP.Integrity]
        let local: [String: Stamp]
        var summaries: [String: Summary] = [:]
        var notes: [Note] = []
        var operations: [Operation] = []
        var preferences: [String: Any] = [:]
        private var media: Set<String> = []
        private var backgroundAvailable = false
        private var localHashes: [String: BackupZIP.Integrity] = [:]

        init(stage: Stage, extracted: URL, locations: Locations, source: [String: BackupZIP.Integrity],
             local: [String: Stamp]) {
            self.stage = stage
            self.extracted = extracted
            self.locations = locations
            self.source = source
            self.local = local
        }

        mutating func build(prefs: [String: Any]) throws {
            let pending = try optional(.pendingDeletion, using: source, imported: true, as: HistoryDeletionRequest.self)
            let currentPending = try optional(.pendingDeletion, using: local, imported: false, as: HistoryDeletionRequest.self)
            let currentDeleted = try optional(.deletedIDs, using: local, imported: false, as: Set<UUID>.self) ?? []
            let sourceDeleted = try optional(.deletedIDs, using: source, imported: true, as: Set<UUID>.self) ?? []
            let deleted = sourceDeleted.union(pending?.transcripts ?? [])
            let localBlocked = currentDeleted.union(currentPending?.transcripts ?? [])
            for bucket in [Bucket.libraryMedia, .downloads] {
                for path in paths(bucket).sorted() {
                    let file = filename(path)
                    if try planFile(path, bucket.label, file) { media.insert(path) }
                }
            }
            try planRecordings()
            try planTools(blocked: pending?.tools ?? [], localBlocked: currentPending?.tools ?? [])
            try planTranscripts(sourceDeleted: deleted, localDeleted: localBlocked)
            try planBriefs()
            let background = Bucket.background.rawValue
            if source[background] != nil {
                guard isJPEG(sourceURL(background)) else { throw Failure.invalid(Bucket.background.label) }
                backgroundAvailable = try planFile(background, Bucket.background.label, "自选照片")
            }
            if pending != nil || !sourceDeleted.isEmpty {
                note(.skipped, Bucket.deletedIDs.label, "备份中的删除状态仅用于识别备份里已删除的记录。")
            }
            try planPreferences(prefs)
        }

        private func sourceURL(_ path: String) -> URL { extracted.appendingPathComponent(path) }

        private func paths(_ bucket: Bucket) -> [String] {
            source.keys.filter { $0.hasPrefix(bucket.rawValue + "/") }
        }

        private func filename(_ path: String) -> String { String(path.split(separator: "/").last ?? "") }

        private func group(_ paths: [String]) -> [String: [String]] {
            Dictionary(grouping: paths, by: { String($0.split(separator: "/")[1]) })
        }

        private func optional<T, V>(_ bucket: Bucket, using files: [String: V], imported: Bool, as type: T.Type)
        throws -> T? where T: Decodable {
            let path = bucket.rawValue
            let file = try imported ? sourceURL(path) : liveURL(path, locations)
            guard files[path] != nil else {
                if !imported, try present(file) { throw Failure.invalid(bucket.label) }
                return nil
            }
            return try decode(type, from: file, label: bucket.label)
        }

        private mutating func record(_ category: String, added: Int = 0, identical: Int = 0,
                                     conflict name: String? = nil) {
            summaries[category, default: Summary(id: category)].added += added
            summaries[category, default: Summary(id: category)].identical += identical
            if let name {
                summaries[category, default: Summary(id: category)].conflicts += 1
                note(.conflict, category, name)
            }
        }

        private mutating func note(_ kind: Note.Kind, _ category: String, _ name: String) {
            let display = String(name.prefix(160)).split(whereSeparator: \.isNewline).joined(separator: " ")
            notes.append(Note(id: notes.count, kind: kind, category: category, name: display))
        }

        private mutating func sameFile(_ path: String) throws -> Bool {
            guard let incoming = source[path], local[path] != nil else { return false }
            if let hash = localHashes[path] { return incoming == hash }
            let hash = try BackupZIP.copyAndHash(liveURL(path, locations))
            localHashes[path] = hash
            return incoming == hash
        }

        private mutating func planFile(_ path: String, _ category: String, _ name: String) throws -> Bool {
            if try present(liveURL(path, locations)) {
                let same = try sameFile(path)
                if same { record(category, identical: 1) }
                else { record(category, conflict: name) }
                return same
            }
            operations.append(Operation(path: path, source: sourceURL(path)))
            record(category, added: 1)
            return true
        }

        private mutating func planGroup(_ folder: String, _ files: [String], _ category: String, _ name: String) throws -> Bool {
            if try present(liveURL(folder, locations)) {
                let outgoing = local.keys.filter { $0.hasPrefix(folder + "/") }
                let same = try Set(outgoing) == Set(files) && files.allSatisfy { try sameFile($0) }
                if same { record(category, identical: 1) }
                else { record(category, conflict: name) }
                return same
            }
            operations.append(Operation(path: folder, source: sourceURL(folder)))
            record(category, added: 1)
            return true
        }

        private mutating func planRecordings() throws {
            let label = Bucket.recordings.label
            let prefix = Bucket.recordings.rawValue + "/"
            let groups = Dictionary(grouping: paths(.recordings), by: { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent })
            for id in groups.keys.sorted() {
                let recording = prefix + id + ".caf"
                let marker = prefix + id + ".pending"
                if let sourceMarker = source[marker], sourceMarker.bytes != 0 { throw Failure.invalid(label) }
                guard source[recording] != nil else {
                    note(.skipped, label, id + " 的待恢复标记没有录音。")
                    continue
                }
                let existing = try present(liveURL(recording, locations))
                if try planFile(recording, label, id) {
                    media.insert(recording)
                    if !existing, source[marker] != nil {
                        // An existing recording which has already been indexed must not become pending again.
                        if try !present(liveURL(marker, locations)) {
                            operations.append(Operation(path: marker, source: sourceURL(marker)))
                        }
                    }
                }
            }
        }

        private mutating func planTools(blocked: Set<UUID>, localBlocked: Set<UUID>) throws {
            let label = Bucket.tools.label
            let grouped = group(paths(.tools))
            for id in grouped.keys.sorted() {
                let folder = Bucket.tools.rawValue + "/" + id
                let recordPath = folder + "/record.json"
                let deletedPath = folder + "/.deleted-record.json"
                let metadata = source[recordPath] == nil ? deletedPath : recordPath
                let record = try decode(ToolRecord.self, from: sourceURL(metadata), label: label)
                guard source[metadata] != nil, !(source[recordPath] != nil && source[deletedPath] != nil),
                      record.id.uuidString == id, BackupZIP.isSafePath(record.filename),
                      !record.filename.contains("/"), !record.filename.hasPrefix("."),
                      !["record.json", "manifest.json"].contains(record.filename),
                      record.recordingReference != true || record.kind == .recording else { throw Failure.invalid(label) }

                let draft = folder + "/.ocr-correction.plist"
                let file: String
                if record.recordingReference == true {
                    file = Bucket.recordings.rawValue + "/" + record.filename
                    guard Set(grouped[id]!) == [metadata],
                          URL(fileURLWithPath: file).pathExtension == "caf" else { throw Failure.invalid(label) }
                } else {
                    file = folder + "/" + record.filename
                    let expected = source[draft] == nil ? Set([metadata, file]) : Set([metadata, file, draft])
                    guard Set(grouped[id]!) == expected else { throw Failure.invalid(label) }
                    if record.kind == .textImage {
                        let fields: OCRFields
                        do {
                            fields = try PropertyListDecoder().decode(OCRFields.self, from: bytes(sourceURL(file), limit: maxMetadata + 4 * 1024 * 1024))
                            if source[draft] != nil {
                                _ = try PropertyListDecoder().decode(OCRCorrection.self, from: bytes(sourceURL(draft)))
                            }
                        } catch { throw Failure.invalid("识字记录") }
                        guard !fields.image.isEmpty, fields.image.count <= maxMetadata else { throw Failure.invalid("识字记录") }
                    } else if source[draft] != nil { throw Failure.invalid(label) }
                }
                if source[recordPath] == nil {
                    continue
                }
                if blocked.contains(record.id) {
                    note(.skipped, Bucket.deletedIDs.label, record.title)
                    continue
                }
                if localBlocked.contains(record.id) {
                    self.record(label, conflict: record.title)
                    continue
                }
                if record.recordingReference == true, !media.contains(file) {
                    note(.missing, label, record.title + " 的原录音未恢复，已跳过这条处理记录。")
                    continue
                }
                if try planGroup(folder, grouped[id]!, label, record.title), record.recordingReference != true {
                    media.insert(file)
                }
            }
        }

        private mutating func planTranscripts(sourceDeleted: Set<UUID>, localDeleted: Set<UUID>) throws {
            let label = Bucket.transcripts.label
            let existing = try optional(.transcripts, using: local, imported: false, as: [SavedTranscript].self) ?? []
            let incoming = try optional(.transcripts, using: source, imported: true, as: [SavedTranscript].self) ?? []
            let localRecords = try byID(existing, label)
            let incomingRecords = try byID(incoming, label)
            let draftPrefix = Bucket.drafts.rawValue + "/"

            func readDrafts(_ archives: [String], imported: Bool) throws -> [UUID: SavedTranscript] {
                var drafts: [UUID: SavedTranscript] = [:]
                for path in archives {
                    let url = try imported ? sourceURL(path) : liveURL(path, locations)
                    let draft = try decode(SavedTranscript.self, from: url, label: Bucket.drafts.label)
                    guard path == draftPrefix + draft.id.uuidString + ".json" else { throw Failure.invalid(Bucket.drafts.label) }
                    drafts[draft.id] = draft
                }
                return drafts
            }

            let localDrafts = try readDrafts(local.keys.filter { $0.hasPrefix(draftPrefix) }, imported: false)
            let incomingDrafts = try readDrafts(paths(.drafts), imported: true)
            var newRecords = [SavedTranscript]()
            let ids = Set(incomingRecords.keys).union(incomingDrafts.keys).sorted { $0.uuidString < $1.uuidString }
            for id in ids {
                if sourceDeleted.contains(id) {
                    note(.skipped, Bucket.deletedIDs.label, incomingDrafts[id]?.title ?? incomingRecords[id]?.title ?? id.uuidString)
                    continue
                }
                let live = localDeleted.contains(id) || localRecords[id] != nil || localDrafts[id] != nil
                if let saved = incomingRecords[id] {
                    if live {
                        if let current = localRecords[id], try JSONEncoder.sorted.encode(current) == JSONEncoder.sorted.encode(saved) {
                            record(label, identical: 1)
                        } else { record(label, conflict: saved.title) }
                    } else {
                        newRecords.append(remap(saved, label))
                        record(label, added: 1)
                    }
                }
                if let draft = incomingDrafts[id] {
                    let category = Bucket.drafts.label
                    if live {
                        if let current = localDrafts[id], try JSONEncoder.sorted.encode(current) == JSONEncoder.sorted.encode(draft) {
                            record(category, identical: 1)
                        } else { record(category, conflict: draft.title) }
                    } else {
                        let staged = try prepared(remap(draft, category))
                        let path = draftPrefix + id.uuidString + ".json"
                        operations.append(Operation(path: path, source: staged))
                        record(category, added: 1)
                    }
                }
            }
            if !newRecords.isEmpty {
                let combined = (existing + newRecords).sorted { $0.date > $1.date }
                operations.append(Operation(path: Bucket.transcripts.rawValue, source: try prepared(combined),
                                            replacing: local[Bucket.transcripts.rawValue] != nil))
            }
        }

        private func byID(_ records: [SavedTranscript], _ label: String) throws -> [UUID: SavedTranscript] {
            var values: [UUID: SavedTranscript] = [:]
            for item in records {
                guard values.updateValue(item, forKey: item.id) == nil else { throw Failure.invalid(label) }
            }
            return values
        }

        private mutating func remap(_ record: SavedTranscript, _ label: String) -> SavedTranscript {
            guard let path = record.mediaPath, !media.contains(path) else { return record }
            var textOnly = record
            textOnly.mediaPath = nil
            note(.missing, label, record.title + " 已保留文字，原素材缺失或与本机不同。")
            return textOnly
        }

        private func prepared<T: Encodable>(_ value: T) throws -> URL {
            let target = stage.directory.appendingPathComponent(UUID().uuidString)
            try JSONEncoder.sorted.encode(value).write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return target
        }

        private mutating func planBriefs() throws {
            let bucket = Bucket.offlineBriefs
            let grouped = group(paths(bucket))
            for id in grouped.keys.sorted() {
                let folder = bucket.rawValue + "/" + id
                let metadata = folder + "/manifest.json"
                let manifest = try decode(BriefManifest.self, from: sourceURL(metadata), label: bucket.label)
                let assetNames = manifest.files.map(\.name)
                guard source[metadata]?.sha256 == id, !manifest.title.isEmpty,
                      assetNames.contains("index.html"), !assetNames.contains("manifest.json"),
                      Set(assetNames).count == assetNames.count,
                      Set(grouped[id]!) == Set([metadata] + assetNames.map { folder + "/" + $0 }) else {
                    throw Failure.invalid(bucket.label)
                }
                for file in manifest.files {
                    let integrity = source[folder + "/" + file.name]
                    guard integrity?.sha256 == file.sha256,
                          file.bytes == nil || integrity?.bytes == file.bytes else { throw Failure.invalid(bucket.label) }
                }
                _ = try planGroup(folder, grouped[id]!, bucket.label, manifest.title)
            }

            let written = Bucket.writtenBriefs
            let incoming = try optional(written, using: source, imported: true, as: [WrittenBrief].self) ?? []
            guard !incoming.isEmpty else { return }
            let existing = try optional(written, using: local, imported: false, as: [WrittenBrief].self) ?? []
            var tracked = [String: WrittenBrief]()
            for item in existing { tracked[item.id] = item }
            var additions = [WrittenBrief]()
            for item in incoming {
                guard ["http", "https"].contains(item.url.scheme?.lowercased() ?? ""), item.url.host != nil
                else { throw Failure.invalid(written.label) }
                if let match = tracked[item.id] {
                    if match == item { record(written.label, identical: 1) }
                    else { record(written.label, conflict: item.lines.first ?? "商单记录") }
                } else {
                    tracked[item.id] = item
                    additions.append(item)
                    record(written.label, added: 1)
                }
            }
            if !additions.isEmpty {
                operations.append(Operation(path: written.rawValue, source: try prepared((existing + additions).sorted { $0.date > $1.date }),
                                            replacing: local[written.rawValue] != nil))
            }
        }
    }

    struct BriefManifest: Decodable {
        struct Asset: Decodable { let name: String; let sha256: String; let bytes: UInt64? }
        let title: String
        let files: [Asset]
    }

    struct WrittenBrief: Codable, Equatable {
        let url: URL
        let lines: [String]
        let summary: String
        let date: Date
        var id: String { url.absoluteString + String(date.timeIntervalSinceReferenceDate) }
    }

    struct OCRFields: Decodable {
        let image: Data
        let originalText: String
        let text: String
        let sourceName: String
        let frameTime: Double?
    }

}

private extension LocalBackupRestore {
    static func isJPEG(_ url: URL) -> Bool {
        guard let image = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              (CGImageSourceGetType(image) as String?) == "public.jpeg",
              CGImageSourceGetCount(image) == 1,
              let props = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0,
              width <= 6000, height <= 6000,
              Double(width) * Double(height) <= 24_000_000.0 else {
            return false
        }
        return CGImageSourceCreateThumbnailAtIndex(image, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 64,
            kCGImageSourceShouldCache: false
        ] as CFDictionary) != nil
    }
}

private extension LocalBackupRestore.Merger {
    mutating func planPreferences(_ current: [String: Any]) throws {
        let protected: Set<String> = [
            "creator.service.url", "creator.ledger.etag", "bf.rules.url", "renewalReminderRequestID",
            "renewal.lastObservedExpirationDate", "renewal.acknowledgedExpirationDate", "renewal.automaticEnabled"
        ]
        guard source[LocalBackupRestore.preferencesFile] != nil else { return }
        let values = try LocalBackupRestore.requirePlist(
            LocalBackupRestore.bytes(sourceURL(LocalBackupRestore.preferencesFile), limit: LocalBackupRestore.maxPlistMetadata)
        )
        let incoming = LocalBackupRestore.filteredPreferences(values)
        guard incoming.keys.filter({ $0.hasPrefix("brief-checklist.v1.") }).count <= LocalBackupRestore.maxBriefChecklists else {
            throw LocalBackupRestore.Failure.invalid("拍摄清单勾选")
        }
        if values.keys.contains(where: { !incoming.keys.contains($0) && !protected.contains($0) }) {
            note(.skipped, "设置", "备份包含此版本无法恢复的设置。")
        }
        let accountKeys: Set<String> = ["creator.myProfile.link", "creator.myProfile.uid"]
        let selectionKeys: Set<String> = ["appearance.background", "appearance.palette", "appearance.usesImage"]
        try mergeGroup(accountKeys, incoming, current, label: "我的账号")
        try mergeGroup(selectionKeys, incoming, current, label: "背景选项")
        for key in incoming.keys.sorted() where !accountKeys.contains(key) && !selectionKeys.contains(key) {
            guard let value = incoming[key] else { continue }
            let label = LocalBackupRestore.preferenceLabels[key] ?? "拍摄清单勾选"
            switch key {
            case "creator.deals.v1":
                let rows = try business(value, current[key], as: [BackupDeal].self, label: label)
                if let source = rows.0 {
                    try mergeBusiness((source, rows.1), key: key, label: label, identity: { $0.id.uuidString }, title: { $0.name })
                }
            case "creator.shots.v1":
                let rows = try business(value, current[key], as: [BackupShotPlan].self, label: label)
                if let source = rows.0 {
                    try mergeBusiness((source, rows.1), key: key, label: label, identity: { $0.id.uuidString }, title: { $0.title })
                }
            case "creator.metrics.v1":
                let observations = try business(value, current[key], as: BackupMetrics.self, label: label)
                if let source = observations.0,
                   let merged = mergeMetrics(source.rows, observations.1?.rows ?? [], label: label) {
                    preferences[key] = try JSONEncoder.sorted.encode(BackupMetrics(rows: merged))
                }
            case "creator.public.v1":
                let rows = try business(value, current[key], as: BackupPublic.self, label: label)
                if let source = rows.0 {
                    let merged = try mergeRows(source.accounts, rows.1?.accounts ?? [], label: label, identity: { $0.sec_uid }, title: { $0.nickname })
                    if merged.changed { preferences[key] = try JSONEncoder.sorted.encode(BackupPublic(accounts: merged.rows)) }
                }
            case "creator.period.v1":
                let row = try business(value, current[key], as: BackupPeriod.self, label: label)
                if let source = row.0 {
                    if let prior = row.1 {
                        if prior == source { record(label, identical: 1) }
                        else { record(label, conflict: label) }
                    } else {
                        preferences[key] = value
                        record(label, added: 1)
                    }
                }
            default:
                try validatePreference(key, value, label)
                if let prior = current[key] {
                    if LocalBackupRestore.dictionariesEqual([key: prior], [key: value]) { record(label, identical: 1) }
                    else { record(label, conflict: key.hasPrefix("brief-checklist.v1.") ? String(key.dropFirst("brief-checklist.v1.".count)) : label) }
                } else {
                    preferences[key] = value
                    record(label, added: 1)
                }
            }
        }
    }

    private mutating func mergeGroup(_ keys: Set<String>, _ incoming: [String: Any], _ current: [String: Any], label: String) throws {
        let new = incoming.filter { keys.contains($0.key) }
        let old = current.filter { keys.contains($0.key) }
        guard !new.isEmpty else { return }
        for (key, value) in new { try validatePreference(key, value, label) }
        if old.isEmpty {
            let background = new["appearance.background"] as? String
            let usesCustomImage = background == "custom" || (background == nil && (new["appearance.usesImage"] as? Bool) == true)
            if label == "背景选项", usesCustomImage {
                let image = LocalBackupRestore.Bucket.background.rawValue
                guard source[image] != nil else {
                    note(.missing, label, "原自选照片缺失，已跳过自选背景。")
                    return
                }
                if !backgroundAvailable {
                    record(label, conflict: "本机已有不同的自选照片，已保留本机背景。")
                    return
                }
            }
            for (key, value) in new { preferences[key] = value }
            record(label, added: 1)
        } else if LocalBackupRestore.dictionariesEqual(old, new) {
            record(label, identical: 1)
        } else {
            record(label, conflict: label)
        }
    }

    private func validatePreference(_ key: String, _ value: Any, _ label: String) throws {
        let valid: Bool
        switch key {
        case "creator.myProfile.link":
            if let text = value as? String, text.utf8.count <= 8192 {
                let url = URL(string: text)
                valid = text.isEmpty || (["https", "http"].contains(url?.scheme?.lowercased() ?? "") && url?.host != nil)
            } else { valid = false }
        case "creator.myProfile.uid", "appearance.palette":
            valid = (value as? String).map { $0.utf8.count <= 1024 } ?? false
        case "appearance.background":
            valid = (value as? String).map { ["", "coast", "portrait", "desk", "paper", "silk", "linen", "custom"].contains($0) } ?? false
        case "appearance.usesImage":
            valid = (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
        case "appearance.fade", "appearance.presetFade", "renewalReminderDate":
            valid = (value as? NSNumber).map { CFGetTypeID($0) != CFBooleanGetTypeID() && $0.doubleValue.isFinite && $0.doubleValue >= 0 } ?? false
        case "bf.rules.terms":
            valid = (value as? [String: [String]]).map { rules in
                rules.count <= 8 && rules.values.allSatisfy { $0.count <= 200 && $0.allSatisfy { item in item.count <= 80 } }
            } ?? false
        default:
            valid = key.hasPrefix("brief-checklist.v1.") && key.utf8.count <= 16_384
                && (value as? [String]).map { $0.count <= 20_000 && $0.allSatisfy { item in item.count <= 1024 } } == true
        }
        if !valid { throw LocalBackupRestore.Failure.invalid(label) }
    }

    private func business<T: Decodable>(_ incoming: Any, _ local: Any?, as type: T.Type, label: String) throws -> (T?, T?) {
        do {
            guard let bytes = incoming as? Data else { throw LocalBackupRestore.Failure.invalid(label) }
            let source = bytes.isEmpty ? nil : try JSONDecoder().decode(type, from: bytes)
            guard let local else { return (source, nil) }
            guard let localBytes = local as? Data else { throw LocalBackupRestore.Failure.invalid(label) }
            return (source, localBytes.isEmpty ? nil : try JSONDecoder().decode(type, from: localBytes))
        } catch { throw LocalBackupRestore.Failure.invalid(label) }
    }

    private mutating func mergeBusiness<T: Encodable>(_ incoming: ([T], [T]?), key: String, label: String,
                                                        identity: (T) -> String, title: (T) -> String) throws {
        let merge = try mergeRows(incoming.0, incoming.1 ?? [], label: label, identity: identity, title: title)
        if merge.changed { preferences[key] = try JSONEncoder.sorted.encode(merge.rows) }
    }

    private mutating func mergeMetrics(_ incoming: [BackupMetrics.Work], _ current: [BackupMetrics.Work],
                                       label: String) -> [BackupMetrics.Work]? {
        var seenInArchive = Set<BackupMetrics.Work>()
        var distinct = Set(current)
        var observations = Set(current.map(\.observation))
        var rows = current
        for row in incoming where seenInArchive.insert(row).inserted {
            guard distinct.insert(row).inserted else {
                record(label, identical: 1)
                continue
            }
            if !observations.insert(row.observation).inserted {
                summaries[label, default: LocalBackupRestore.Summary(id: label)].conflicts += 1
                note(.metrics, label, row.title + " 的同一来源和采集时间有不同指标，保留多个样本。")
            }
            rows.append(row)
            record(label, added: 1)
        }
        return rows.count > current.count ? rows : nil
    }

    private mutating func mergeRows<T: Encodable>(_ incoming: [T], _ current: [T], label: String,
                                                    identity: (T) -> String, title: (T) -> String) throws
    -> (rows: [T], changed: Bool) {
        let currentIDs = current.map(identity)
        let incomingIDs = incoming.map(identity)
        guard Set(currentIDs).count == currentIDs.count, Set(incomingIDs).count == incomingIDs.count,
              !incomingIDs.contains("") else { throw LocalBackupRestore.Failure.invalid(label) }
        let index = Dictionary(uniqueKeysWithValues: zip(currentIDs, current))
        var rows = current
        let encoder = JSONEncoder.sorted
        for item in incoming {
            if let other = index[identity(item)] {
                if try encoder.encode(other) == encoder.encode(item) { record(label, identical: 1) }
                else { record(label, conflict: title(item)) }
            } else {
                record(label, added: 1)
                rows.append(item)
            }
        }
        return (rows, rows.count > current.count)
    }

    private struct BackupDeal: Codable {
        let id: UUID
        let name: String
        let date: Date
        let fee, main, backup, received: String
        let useBackup: Bool
    }

    private struct BackupShotPlan: Codable {
        struct Shot: Codable {
            let id: UUID
            let frame, speech, scale: String
            let done: Bool
        }
        let id: UUID
        let title: String
        let shots: [Shot]
        let guide: String
        let verification: String?
    }

    private struct BackupMetrics: Codable {
        struct Work: Codable, Hashable {
            struct Observation: Hashable {
                let videoID: String
                let source: String
                let capturedAt: String
            }

            let video_id, title, captured_at, source: String
            let publish_time: Double?
            let play_count, like_count, collect_count, comment_count, share_count, follower_gain: Int?
            let like_rate, completion_rate, five_second_completion_rate: Double?
            let average_watch_duration_seconds, play_rate: Double?
            let exposure_count: Int?

            var observation: Observation {
                Observation(videoID: video_id, source: source, capturedAt: captured_at)
            }
        }
        let rows: [Work]
    }

    private struct BackupPublic: Codable {
        struct Account: Codable {
            struct Post: Codable {
                let aweme_id: String
                let desc: String?
                let digg, comment, collect, share: Int?
            }
            struct Comment: Codable { let text: String?; let digg: Int? }
            struct Snapshot: Codable { let ts: Double; let follower: Int? }
            let postsDate, commentsDate: Double?
            let sampleNote: String?
            let sharedPost: Post?
            let collection_warning: String?
            let sec_uid, nickname: String
            let follower, total_fav: Int?
            let last_seen: Double
            let watch: Int?
            let posts: [Post]
            let hot: [Comment]
            let terms: [String]
            let history: [Snapshot]
        }
        let accounts: [Account]
    }

    private struct BackupPeriod: Codable, Equatable {
        let start, end: Date
        let opening, added, lost, closing, likes: Int?
    }
}

extension LocalBackupRestore {
    static func apply(_ plan: Plan, at locations: Locations = .current) throws {
        try perform(plan, at: locations) { _ in }
    }

    #if BACKUP_RESTORE_TESTS
    static func applyForTesting(_ plan: Plan, at locations: Locations, checkpoint: (Int) throws -> Void) throws {
        try perform(plan, at: locations, checkpoint: checkpoint)
    }
    #endif

    static func cleanupTemporaryArchives(excluding kept: URL? = nil) {
        let keptPath = kept?.standardizedFileURL.path
        let items = (try? fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: nil)) ?? []
        for url in items {
            let name = url.lastPathComponent
            guard name.hasPrefix(archiveRoot + "-"), name.hasSuffix(".zip") else { continue }
            if url.standardizedFileURL.path == keptPath { continue }
            try? fm.removeItem(at: url)
        }
    }

    static func recoverInterruptedRestore(at locations: Locations = .current) throws {
        lock.lock()
        defer { lock.unlock() }
        do {
            try recover(locations)
            let staging = locations.support.appendingPathComponent(workspace)
            if try present(staging) { try? fm.removeItem(at: staging) }
            for url in (try? fm.contentsOfDirectory(at: locations.support, includingPropertiesForKeys: nil)) ?? []
            where url.lastPathComponent.hasPrefix(".backup-complete-") {
                try? fm.removeItem(at: url)
            }
            if locations.documents.standardizedFileURL == Locations.current.documents.standardizedFileURL {
                cleanupTemporaryArchives()
            }
        } catch { throw Failure.recoveryNeeded }
    }

    private struct Journal: Codable {
        struct Item: Codable {
            let path: String
            let replacing: Bool
        }
        let items: [Item]
        let folders: [String]
        let absentPreferences: [String]
        let oldPreferences: Data
    }

    private static func transactionURL(_ locations: Locations) -> URL {
        locations.support.appendingPathComponent(transaction, isDirectory: true)
    }

    private static func perform(_ plan: Plan, at locations: Locations, checkpoint: (Int) throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        let location = transactionURL(locations)
        guard try !present(location) else { throw Failure.recoveryNeeded }
        let currentPreferences = filteredPreferences(locations.preferences)
        guard try inventory(locations) == plan.fingerprint,
              dictionariesEqualIgnoringRenewal(currentPreferences, readPlist(plan.preferenceBaseline)) else { throw Failure.changed }
        guard plan.hasChanges else { return }
        let preferenceChanges = try requirePlist(plan.preferenceChanges)
        let parentFolders = try missingParents(plan.operations, at: locations)
        let journal = Journal(items: plan.operations.map { Journal.Item(path: $0.path, replacing: $0.replacing) },
                              folders: parentFolders,
                              absentPreferences: preferenceChanges.keys.filter { currentPreferences[$0] == nil },
                              oldPreferences: try encodePlist(currentPreferences.filter { preferenceChanges[$0.key] != nil }))
        let incoming = location.appendingPathComponent("incoming")
        let originals = location.appendingPathComponent("originals")
        let journalURL = location.appendingPathComponent("journal.json")
        do {
            try fm.createDirectory(at: incoming, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.createDirectory(at: originals, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            for (index, operation) in plan.operations.enumerated() {
                let target = try liveURL(operation.path, locations)
                guard try present(target) == operation.replacing else { throw Failure.changed }
                let id = String(index)
                if operation.replacing { try fm.copyItem(at: target, to: originals.appendingPathComponent(id)) }
                try move(operation.source, incoming.appendingPathComponent(id), replace: false)
            }
            try durableWrite(JSONEncoder.sorted.encode(journal), to: journalURL)
            for folder in journal.folders {
                try fm.createDirectory(at: liveURL(folder, locations), withIntermediateDirectories: false)
            }
            for (index, operation) in plan.operations.enumerated() {
                try move(incoming.appendingPathComponent(String(index)), liveURL(operation.path, locations),
                         replace: operation.replacing)
                try checkpoint(index + 1)
            }
            for (key, value) in preferenceChanges { locations.defaults.set(value, forKey: key) }
            if !preferenceChanges.isEmpty, !locations.defaults.synchronize() { throw CocoaError(.fileWriteUnknown) }
            try checkpoint(0)
            try durableWrite(Data(), to: location.appendingPathComponent("committed"))
        } catch {
            let failure = error
            do { try recover(locations) }
            catch { throw Failure.recoveryNeeded }
            throw failure
        }
        // The commit marker wins even if process termination interrupts cleanup.
        try? retire(location)
    }

    private static func missingParents(_ operations: [Operation], at locations: Locations) throws -> [String] {
        var folders = Set<String>()
        for operation in operations {
            let parts = operation.path.split(separator: "/").map(String.init)
            let root = try liveURL(parts[0], locations).deletingLastPathComponent()
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            for depth in 1..<parts.count {
                let path = parts.prefix(depth).joined(separator: "/")
                let url = try liveURL(path, locations)
                if try present(url) {
                    let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    guard values.isDirectory == true, values.isSymbolicLink != true else { throw BackupZIP.Failure.unsafe }
                } else {
                    folders.insert(path)
                }
            }
        }
        return folders.sorted {
            let first = $0.split(separator: "/").count, second = $1.split(separator: "/").count
            return first == second ? $0 < $1 : first < second
        }
    }

    private static func recover(_ locations: Locations) throws {
        let location = transactionURL(locations)
        guard try present(location) else { return }
        guard try !present(location.appendingPathComponent("committed")) else {
            try retire(location)
            return
        }
        let journalFile = location.appendingPathComponent("journal.json")
        if try present(journalFile) {
            let journal = try decode(Journal.self, from: journalFile, label: "恢复日志")
            guard journal.items.count <= BackupZIP.maxCount,
                  (journal.absentPreferences + Array(try requirePlist(journal.oldPreferences).keys)).allSatisfy({
                      preferenceLabels[$0] != nil || $0.hasPrefix("brief-checklist.v1.")
                  }) else { throw Failure.recoveryNeeded }

            let incomingDir = location.appendingPathComponent("incoming")
            let originalsDir = location.appendingPathComponent("originals")
            var movedIndices: [Int] = []
            for index in journal.items.indices {
                let incoming = incomingDir.appendingPathComponent(String(index))
                if try !present(incoming) {
                    movedIndices.append(index)
                }
            }
            // Remove newly added non-replacing targets first to free disk blocks before restoring originals.
            for index in movedIndices.reversed() {
                let item = journal.items[index]
                guard !item.replacing else { continue }
                let target = try liveURL(item.path, locations)
                if try present(target) {
                    try fm.removeItem(at: target)
                }
            }
            if movedIndices.contains(where: { journal.items[$0].replacing }) {
                guard try present(originalsDir) else { throw Failure.recoveryNeeded }
                for index in movedIndices.reversed() {
                    let item = journal.items[index]
                    guard item.replacing else { continue }
                    let source = originalsDir.appendingPathComponent(String(index))
                    let target = try liveURL(item.path, locations)
                    if try present(source) {
                        do {
                            // Prefer same-volume atomic rename so rollback needs zero extra disk blocks on ENOSPC.
                            try move(source, target, replace: true)
                        } catch let error as POSIXError where error.code == .EXDEV {
                            _ = try BackupZIP.copyAndHash(source, to: target)
                        }
                    }
                }
            }
            for path in journal.folders.reversed() {
                let directory = try liveURL(path, locations)
                if try present(directory), try fm.contentsOfDirectory(atPath: directory.path).isEmpty {
                    try fm.removeItem(at: directory)
                }
            }
            let preferences = try requirePlist(journal.oldPreferences)
            for key in journal.absentPreferences { locations.defaults.removeObject(forKey: key) }
            for (key, value) in preferences { locations.defaults.set(value, forKey: key) }
            if (!journal.absentPreferences.isEmpty || !preferences.isEmpty), !locations.defaults.synchronize() {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        try retire(location)
    }

    private static func durableWrite(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.synchronize()
    }

    private static func retire(_ location: URL) throws {
        guard try present(location) else { return }
        let finished = location.deletingLastPathComponent().appendingPathComponent(".backup-complete-" + UUID().uuidString)
        try move(location, finished, replace: false)
        try? fm.removeItem(at: finished)
    }

    private static func move(_ from: URL, _ to: URL, replace: Bool) throws {
        let result = from.withUnsafeFileSystemRepresentation { source in
            to.withUnsafeFileSystemRepresentation { target in
                replace ? rename(source, target) : renamex_np(source, target, UInt32(RENAME_EXCL))
            }
        }
        guard result == 0 else {
            if errno == EEXIST { throw Failure.changed }
            if errno == ENOSPC { throw Failure.space }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers

@MainActor
private final class BackupKeepAlive {
    private static var activeCount = 0
    private final class ExpirationToken: @unchecked Sendable {
        private let lock = NSLock()
        private var taskID: UIBackgroundTaskIdentifier = .invalid
        private var expired = false
        private var activeReleased = false

        func store(_ id: UIBackgroundTaskIdentifier) {
            var toEnd: UIBackgroundTaskIdentifier = .invalid
            lock.lock()
            if expired {
                toEnd = id
            } else {
                taskID = id
            }
            lock.unlock()
            if toEnd != .invalid {
                UIApplication.shared.endBackgroundTask(toEnd)
            }
        }

        func takeTaskID() -> UIBackgroundTaskIdentifier {
            lock.lock()
            expired = true
            let id = taskID
            taskID = .invalid
            lock.unlock()
            return id
        }

        func markReleased() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !activeReleased else { return false }
            activeReleased = true
            return true
        }
    }

    private let token = ExpirationToken()

    static func begin(name: String) -> BackupKeepAlive {
        BackupKeepAlive(name: name)
    }

    private init(name: String) {
        let token = self.token
        Self.activeCount += 1
        UIApplication.shared.isIdleTimerDisabled = true
        let id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            let expiredID = token.takeTaskID()
            if expiredID != .invalid {
                UIApplication.shared.endBackgroundTask(expiredID)
            }
            Task { @MainActor [weak self] in
                self?.releaseIdleAndCounter(using: token)
            }
        }
        token.store(id)
    }

    func end() {
        let id = token.takeTaskID()
        if id != .invalid {
            UIApplication.shared.endBackgroundTask(id)
        }
        releaseIdleAndCounter(using: token)
    }

    private func releaseIdleAndCounter(using token: ExpirationToken) {
        guard token.markReleased() else { return }
        if Self.activeCount > 0 {
            Self.activeCount -= 1
            if Self.activeCount == 0 {
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
    }
}

struct BackupRecoveryView: View {
    var onRestored: @MainActor () -> Void = {}
    @Environment(\.isPresented) private var isPresented
    @State private var output: URL?
    @State private var choosing = false
    @State private var busy: String?
    @State private var result = ""
    @State private var plan: LocalBackupRestore.Plan?
    @State private var confirm = false
    @State private var recoveryNeeded = false

    var body: some View {
        List {
            Section {
                Button("生成备份 ZIP", action: create)
                    .accessibilityIdentifier("backup-create")
                if let output {
                    ShareLink("导出备份 ZIP", item: output)
                        .accessibilityIdentifier("backup-export")
                }
            } header: {
                Text("备份")
            } footer: {
                Text("ZIP 含本机记录、对应素材及可恢复设置。请将 ZIP 存到「文件」或其他可信位置。")
            }.disabled(recoveryNeeded)
            Section {
                Button("从文件选择备份 ZIP") { choosing = true }
                    .accessibilityIdentifier("backup-import")
                if let plan {
                    Button("合并恢复") { confirm = true }
                        .disabled(!plan.hasChanges)
                        .accessibilityIdentifier("backup-confirm")
                    Button("清除预览") { self.plan = nil }
                }
            } header: {
                Text("恢复")
            } footer: {
                Text("先核对备份并预览。遇到不同版本的同一条记录时，会保留本机版本。换手机后需要重新开启系统续签提醒。")
            }.disabled(recoveryNeeded)
            if recoveryNeeded {
                Section {
                    Text("上次恢复需要继续回滚。请在本页重试，完成后再使用其他功能。")
                    Button("重试恢复原数据", action: retryRollback)
                        .accessibilityIdentifier("backup-retry-rollback")
                }
            }
            if let busy { ProgressView(busy).accessibilityIdentifier("backup-progress") }
            if !result.isEmpty {
                Text(result).accessibilityIdentifier("backup-result")
            }
            if let plan {
                Section {
                    Text(plan.legacy ? "旧版备份已通过 ZIP 校验" : "备份清单和文件指纹已核对")
                        .accessibilityIdentifier("backup-preview")
                    if plan.summaries.isEmpty { Text("没有需要恢复的记录。") }
                    ForEach(plan.summaries) { row in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(row.id).font(.headline)
                            Text("可新增 \(row.added) · 已相同 \(row.identical) · 有冲突 \(row.conflicts)")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    if !plan.notes.isEmpty {
                        NavigationLink("查看冲突与跳过项（\(plan.notes.count)）") {
                            List(plan.notes) { note in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(note.name)
                                    Text("\(note.category) · \(note.kind.rawValue)").font(.caption).foregroundStyle(.secondary)
                                }
                            }.navigationTitle("冲突与跳过项")
                        }
                        .accessibilityIdentifier("backup-conflicts")
                    }
                } header: { Text("恢复预览") }
            }
            if !recoveryNeeded {
                Section {
                    NavigationLink("财务账款导出与恢复") { LedgerView() }
                }
            }
        }
        .navigationTitle("本机备份与恢复")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(busy != nil || recoveryNeeded)
        .interactiveDismissDisabled(busy != nil || recoveryNeeded)
        .disabled(busy != nil)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.zip]) { selection in
            switch selection {
            case .success(let url): inspect(url)
            case .failure(let error):
                guard (error as NSError).code != NSUserCancelledError else { return }
                result = "无法访问备份文件。\(error.localizedDescription)"
            }
        }
        .confirmationDialog("合并恢复到本机？", isPresented: $confirm, titleVisibility: .visible) {
            Button("确认恢复") { restore() }.accessibilityIdentifier("backup-apply")
            Button("取消", role: .cancel) {}
        } message: {
            Text("只写入预览中的新增内容。同一条记录有冲突时保留本机版本。")
        }
        .onChange(of: isPresented) { presented in
            if !presented {
                output = nil
                LocalBackupRestore.cleanupTemporaryArchives()
            }
        }
        .onDisappear {
            if !isPresented {
                output = nil
                LocalBackupRestore.cleanupTemporaryArchives()
            } else {
                LocalBackupRestore.cleanupTemporaryArchives(excluding: output)
            }
        }
    }

    private func create() {
        guard busy == nil else { return }
        busy = "正在生成并核对备份…"
        result = ""
        if let output { try? FileManager.default.removeItem(at: output) }
        output = nil
        LocalBackupRestore.cleanupTemporaryArchives()
        Task {
            let keepAlive = BackupKeepAlive.begin(name: "VideoScribeBackupCreate")
            defer {
                keepAlive.end()
                busy = nil
            }
            do {
                output = try await Task.detached(priority: .utility) { try LocalBackupRestore.create() }.value
                result = "备份已生成。请用「导出备份 ZIP」存到需要的位置。"
            } catch { result = "生成失败。\(error.localizedDescription)" }
        }
    }

    private func inspect(_ url: URL) {
        guard busy == nil else { return }
        busy = "正在检查备份和本机记录…"
        result = ""
        plan = nil
        Task {
            let keepAlive = BackupKeepAlive.begin(name: "VideoScribeBackupPreview")
            defer {
                keepAlive.end()
                busy = nil
            }
            do {
                plan = try await Task.detached(priority: .utility) { try LocalBackupRestore.preview(url) }.value
                if plan?.hasChanges == false { result = "没有需要写入的新增内容。" }
            } catch LocalBackupRestore.Failure.recoveryNeeded {
                recoveryNeeded = true
            } catch { result = "无法生成恢复预览。\(error.localizedDescription)" }
        }
    }

    private func restore() {
        guard busy == nil, let plan else { return }
        busy = "正在合并恢复…"
        result = ""
        Task {
            let keepAlive = BackupKeepAlive.begin(name: "VideoScribeBackupRestore")
            defer {
                keepAlive.end()
                busy = nil
            }
            do {
                try await Task.detached(priority: .utility) { try LocalBackupRestore.apply(plan) }.value
                self.plan = nil
                onRestored()
                result = "恢复完成。"
            } catch LocalBackupRestore.Failure.recoveryNeeded {
                self.plan = nil
                recoveryNeeded = true
            } catch {
                self.plan = nil
                result = "恢复失败。\(error.localizedDescription)"
            }
        }
    }

    private func retryRollback() {
        guard busy == nil else { return }
        busy = "正在恢复原数据…"
        result = ""
        Task {
            let keepAlive = BackupKeepAlive.begin(name: "VideoScribeBackupRollback")
            defer {
                keepAlive.end()
                busy = nil
            }
            do {
                try await Task.detached(priority: .utility) { try LocalBackupRestore.recoverInterruptedRestore() }.value
                recoveryNeeded = false
                onRestored()
                result = "已恢复到合并前的状态。"
            } catch { result = "回滚暂未完成。请检查可用空间后重试。" }
        }
    }
}
#endif

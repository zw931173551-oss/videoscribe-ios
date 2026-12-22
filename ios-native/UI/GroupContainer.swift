import Darwin
import Foundation

enum GroupContainer {
    static let identifier = "group.com.videoscribe.private.local"
    private static let maximumProfileBytes = 2 * 1024 * 1024

    static func groupIdentifiers(in profileData: Data?) -> [String] {
        // SideStore can re-sign and rename App Groups. Read only the group
        // entitlement in our own embedded profile; never read account secrets.
        guard let profileData, profileData.count < maximumProfileBytes,
              let start = profileData.range(of: Data("<?xml".utf8)),
              let end = profileData.range(of: Data("</plist>".utf8), in: start.lowerBound..<profileData.endIndex),
              let object = try? PropertyListSerialization.propertyList(
                  from: profileData[start.lowerBound..<end.upperBound],
                  format: nil
              ) as? [String: Any],
              let entitlements = object["Entitlements"] as? [String: Any],
              let groups = entitlements["com.apple.security.application-groups"] as? [String]
        else { return [identifier] }

        let provisioned = groups.filter {
            let lower = $0.lowercased()
            return lower.hasPrefix("group.") && lower.contains("videoscribe")
        }
        let fallbackGroups = provisioned.isEmpty
            ? groups.filter { $0.lowercased().hasPrefix("group.") }
            : provisioned
        var ordered: [String] = []
        var seen = Set<String>()
        for candidate in fallbackGroups + [identifier] where seen.insert(candidate).inserted {
            ordered.append(candidate)
        }
        return ordered
    }

    private static let cachedMainGroups = profileGroupIdentifiers(in: .main)

    static func profileGroupIdentifiers(in bundle: Bundle = .main) -> [String] {
        guard let profile = bundle.url(forResource: "embedded", withExtension: "mobileprovision") else {
            return [identifier]
        }
        if let size = (try? profile.resourceValues(forKeys: [.fileSizeKey]).fileSize), size >= maximumProfileBytes {
            return [identifier]
        }
        guard let handle = try? FileHandle(forReadingFrom: profile) else { return [identifier] }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: maximumProfileBytes), data.count < maximumProfileBytes else {
            return [identifier]
        }
        return groupIdentifiers(in: data)
    }

    static func url() -> URL? {
        for candidate in cachedMainGroups {
            if let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: candidate) { return root }
        }
        return nil
    }
}

struct ShareInbox: Sendable {
    enum Payload: Equatable, Sendable {
        case text(String)
        case file(URL)
    }

    struct Entry: Sendable {
        let payload: Payload
        fileprivate let record: URL
        fileprivate let fileID: UInt64?
        fileprivate let data: Data
    }

    struct Snapshot {
        fileprivate(set) var ready: [Entry] = []
        fileprivate(set) var retryable: [Entry] = []
        fileprivate(set) var unavailableCount = 0
        fileprivate(set) var quarantinedCount = 0
    }

    private enum Inspection {
        case ready(Entry)
        case invalid
        case missing
        case missingAttachment
    }

    private final class InFlightClaims: @unchecked Sendable {
        private let lock = NSLock()
        private var keys = Set<String>()

        func acquire(_ key: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return keys.insert(key).inserted
        }

        func release(_ key: String) {
            lock.lock()
            keys.remove(key)
            lock.unlock()
        }
    }

    private static let inFlightClaims = InFlightClaims()
    private static let maxTextBytes = 8_192
    // JSON can expand a single byte to a six-character Unicode escape.
    private static let maxRecordBytes = maxTextBytes * 6 + 64
    private static let defaultOrphanMovieAge: TimeInterval = 3_600
    private static let defaultExpiredRecordAge: TimeInterval = 7 * 86_400
    private let root: URL
    private var files: FileManager { .default }
    private var retryDirectory: URL { root.appendingPathComponent("inbox-retry", isDirectory: true) }
    private var quarantineDirectory: URL { root.appendingPathComponent("inbox-quarantine", isDirectory: true) }
    private var missingAttachments: URL { quarantineDirectory.appendingPathComponent("missing-attachments", isDirectory: true) }

    init(root: URL) { self.root = root }

    func enqueueText(_ text: String) throws {
        guard Self.validText(text) else { throw CocoaError(.fileWriteInapplicableStringEncoding) }
        try withReaderLock {
            try publish(["text": text])
        }
    }

    func enqueueMovie(from source: URL, isCancelled: () -> Bool = { false }) throws {
        try enqueueMedia(from: source, defaultExtension: "mov", maxBytes: 500 * 1024 * 1024, isCancelled: isCancelled)
    }

    func enqueueImage(from source: URL, isCancelled: () -> Bool = { false }) throws {
        try enqueueMedia(from: source, defaultExtension: "jpg", maxBytes: 64 * 1024 * 1024, isCancelled: isCancelled)
    }

    private func enqueueMedia(from source: URL, defaultExtension: String, maxBytes: Int64, isCancelled: () -> Bool) throws {
        guard !isCancelled() else { throw CancellationError() }
        let details = try source.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard details.isRegularFile == true, let size = details.fileSize, size > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        guard Int64(size) <= maxBytes else { throw CocoaError(.fileReadTooLarge) }

        let ext = source.pathExtension.isEmpty ? defaultExtension : source.pathExtension
        let name = UUID().uuidString + "." + ext
        let staging = root.appendingPathComponent(".staging-\(UUID().uuidString).\(ext)")
        var movedToFinal = false
        defer {
            if !movedToFinal { try? files.removeItem(at: staging) }
        }

        // Perform slow I/O outside flock so ShareExtension suspension never triggers 0xdead10cc,
        // and stream in 1 MB chunks so cancellation aborts before publishing any inbox record.
        let reader = try FileHandle(forReadingFrom: source)
        defer { try? reader.close() }
        guard files.createFile(atPath: staging.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let writer = try FileHandle(forWritingTo: staging)
        var writtenBytes: Int64 = 0
        do {
            while true {
                if isCancelled() { throw CancellationError() }
                let chunk = try autoreleasepool {
                    try reader.read(upToCount: 1_048_576)
                }
                guard let chunk, !chunk.isEmpty else { break }
                writtenBytes += Int64(chunk.count)
                if writtenBytes > maxBytes { throw CocoaError(.fileReadTooLarge) }
                try writer.write(contentsOf: chunk)
            }
            try writer.close()
        } catch {
            try? writer.close()
            throw error
        }

        // Preserve-less fresh mtime prevents concurrent sweepOrphans from deleting older Camera Roll videos.
        try files.setAttributes([.modificationDate: Date()], ofItemAtPath: staging.path)
        guard !isCancelled() else { throw CancellationError() }

        let copy = root.appendingPathComponent(name)
        try withReaderLock {
            guard !isCancelled() else { throw CancellationError() }
            try files.moveItem(at: staging, to: copy)
            movedToFinal = true
            do {
                try publish(["file": name])
            } catch {
                try? files.removeItem(at: copy)
                throw error
            }
        }
    }

    func scan() throws -> Snapshot {
        try withReaderLock {
            var snapshot = Snapshot()
            recoverMissingAttachments(unavailable: &snapshot.unavailableCount)
            _ = sweepOrphansLocked(orphanMovieAge: Self.defaultOrphanMovieAge,
                                   expiredRecordAge: Self.defaultExpiredRecordAge,
                                   now: Date())
            for record in try records(in: root) {
                if let entry = scanRecord(record, unavailable: &snapshot.unavailableCount) { snapshot.ready.append(entry) }
            }
            for record in optionalRecords(in: retryDirectory, unavailable: &snapshot.unavailableCount) {
                if let entry = scanRecord(record, unavailable: &snapshot.unavailableCount) { snapshot.retryable.append(entry) }
            }
            let corruptCount = optionalRecords(in: quarantineDirectory, unavailable: &snapshot.unavailableCount).count
            let missingCount = optionalRecords(in: missingAttachments, unavailable: &snapshot.unavailableCount).count
            snapshot.quarantinedCount = corruptCount + missingCount
            return snapshot
        }
    }

    /// The importer runs after releasing the App Group flock lock so a slow
    /// file copy cannot trigger 0xdead10cc if the app suspends mid-transfer.
    func receive(_ entry: Entry, importing: (Payload) -> Bool) throws -> Bool {
        let staged: (isReadyRecord: Bool, claimKey: String)? = try withReaderLock {
            let parent = entry.record.deletingLastPathComponent().standardizedFileURL
            let isReadyRecord = parent == root.standardizedFileURL
            guard isReadyRecord || parent == retryDirectory.standardizedFileURL,
                  case .ready(let current) = try inspect(entry.record),
                  current.fileID == entry.fileID, current.data == entry.data,
                  current.payload == entry.payload else { return nil }
            let claimKey = entry.record.standardizedFileURL.path + "#" + String(current.fileID ?? 0)
            guard Self.inFlightClaims.acquire(claimKey) else { return nil }
            return (isReadyRecord, claimKey)
        }
        guard let staged else { return false }
        defer { Self.inFlightClaims.release(staged.claimKey) }

        let imported = importing(entry.payload)

        return try withReaderLock {
            guard case .ready(let current) = try inspect(entry.record),
                  current.fileID == entry.fileID, current.data == entry.data,
                  current.payload == entry.payload else { return false }
            guard imported else {
                if staged.isReadyRecord { try moveRecord(entry.record, to: retryDirectory) }
                return false
            }
            try files.removeItem(at: entry.record)
            if case .file(let source) = current.payload {
                removeMovieIfUnreferenced(source)
            }
            return true
        }
    }

    @discardableResult
    func sweepOrphans(orphanMovieAge: TimeInterval = Self.defaultOrphanMovieAge,
                      expiredRecordAge: TimeInterval = Self.defaultExpiredRecordAge,
                      now: Date = Date()) throws -> Int {
        try withReaderLock {
            sweepOrphansLocked(orphanMovieAge: orphanMovieAge, expiredRecordAge: expiredRecordAge, now: now)
        }
    }

    private func sweepOrphansLocked(orphanMovieAge: TimeInterval,
                                    expiredRecordAge: TimeInterval,
                                    now: Date) -> Int {
        var removedCount = 0
        var unreferencedCandidates: [URL] = []

        for directory in [retryDirectory, quarantineDirectory, missingAttachments] {
            guard let staleRecords = try? records(in: directory, allowMissing: true) else { continue }
            for record in staleRecords {
                guard let attributes = try? files.attributesOfItem(atPath: record.path),
                      attributes[.type] as? FileAttributeType == .typeRegular,
                      let modified = attributes[.modificationDate] as? Date,
                      now.timeIntervalSince(modified) >= expiredRecordAge else { continue }
                let referencedName = (try? recordData(at: record)).flatMap(Self.decode)?["file"]
                if (try? files.removeItem(at: record)) != nil {
                    removedCount += 1
                    if let referencedName, !referencedName.isEmpty, !referencedName.contains("/") {
                        unreferencedCandidates.append(root.appendingPathComponent(referencedName))
                    }
                }
            }
        }

        for candidate in unreferencedCandidates {
            removeMovieIfUnreferenced(candidate)
        }

        // Collect all surviving references. Abort orphan movie deletion if any
        // record cannot be read so a transiently locked record never loses its file.
        var referencedFiles = Set<String>()
        for (directory, allowMissing) in [(root, false), (retryDirectory, true), (quarantineDirectory, true), (missingAttachments, true)] {
            guard let dirRecords = try? records(in: directory, allowMissing: allowMissing) else { return removedCount }
            for record in dirRecords {
                guard let attributes = try? files.attributesOfItem(atPath: record.path) else { return removedCount }
                guard attributes[.type] as? FileAttributeType == .typeRegular else { continue }
                guard let data = try? recordData(at: record) else { return removedCount }
                if let file = Self.decode(data)?["file"] {
                    referencedFiles.insert(file)
                }
            }
        }

        guard let items = try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else {
            return removedCount
        }
        for item in items {
            let name = item.lastPathComponent
            if name.hasPrefix(".staging-") {
                if let attributes = try? files.attributesOfItem(atPath: item.path),
                   attributes[.type] as? FileAttributeType == .typeRegular,
                   let modified = attributes[.modificationDate] as? Date,
                   now.timeIntervalSince(modified) >= orphanMovieAge,
                   (try? files.removeItem(at: item)) != nil {
                    removedCount += 1
                }
                continue
            }
            if Self.isRecord(name) || name.hasPrefix(".") || name == "inbox-retry" || name == "inbox-quarantine" {
                continue
            }
            guard let attributes = try? files.attributesOfItem(atPath: item.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  !referencedFiles.contains(name),
                  let modified = attributes[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) >= orphanMovieAge else { continue }
            if (try? files.removeItem(at: item)) != nil {
                removedCount += 1
            }
        }
        return removedCount
    }

    private func publish(_ payload: [String: String]) throws {
        let timestamp = Int64(Date().timeIntervalSince1970 * 1_000)
        let record = root.appendingPathComponent("inbox-\(timestamp)-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: payload).write(to: record, options: .atomic)
    }

    private func scanRecord(_ record: URL, unavailable: inout Int) -> Entry? {
        do {
            switch try inspect(record) {
            case .ready(let entry): return entry
            case .invalid: try moveRecord(record, to: quarantineDirectory)
            case .missingAttachment: try moveRecord(record, to: missingAttachments)
            case .missing: break
            }
        } catch {
            unavailable += 1
        }
        return nil
    }

    private func recoverMissingAttachments(unavailable: inout Int) {
        for record in optionalRecords(in: missingAttachments, unavailable: &unavailable) {
            do {
                switch try inspect(record) {
                case .ready: try moveRecord(record, to: retryDirectory)
                case .invalid: try moveRecord(record, to: quarantineDirectory)
                case .missing, .missingAttachment: break
                }
            } catch {
                unavailable += 1
            }
        }
    }

    private func inspect(_ record: URL) throws -> Inspection {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try files.attributesOfItem(atPath: record.path)
        } catch where Self.isMissing(error) { return .missing }
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              ((attributes[.size] as? NSNumber)?.int64Value ?? 0) <= Self.maxRecordBytes else { return .invalid }
        let data = try recordData(at: record)
        guard let values = Self.decode(data) else { return .invalid }

        let payload: Payload
        if let text = values["text"], Self.validText(text) {
            payload = .text(text)
        } else if let name = values["file"], !name.isEmpty, !name.hasPrefix("."),
                  !name.contains("/"), !name.contains("\0"), !Self.isRecord(name) {
            let source = root.appendingPathComponent(name)
            do {
                let sourceAttributes = try files.attributesOfItem(atPath: source.path)
                guard sourceAttributes[.type] as? FileAttributeType == .typeRegular,
                      ((sourceAttributes[.size] as? NSNumber)?.int64Value ?? 0) > 0 else { return .invalid }
                try FileHandle(forReadingFrom: source).close()
            } catch where Self.isMissing(error) { return .missingAttachment }
            payload = .file(source)
        } else {
            return .invalid
        }
        return .ready(Entry(payload: payload, record: record, fileID: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value, data: data))
    }

    private func records(in directory: URL, allowMissing: Bool = false) throws -> [URL] {
        do {
            return try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { Self.isRecord($0.lastPathComponent) }
                .sorted { lhs, rhs in
                    let left = lhs.lastPathComponent
                    let right = rhs.lastPathComponent
                    if left == "inbox.json" { return right != left }
                    if right == "inbox.json" { return false }
                    return left < right
                }
        } catch where allowMissing && Self.isMissing(error) { return [] }
    }

    private func optionalRecords(in directory: URL, unavailable: inout Int) -> [URL] {
        do { return try records(in: directory, allowMissing: true) }
        catch {
            unavailable += 1
            return []
        }
    }

    private func moveRecord(_ record: URL, to directory: URL) throws {
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        var target = directory.appendingPathComponent(record.lastPathComponent)
        if files.fileExists(atPath: target.path) {
            target = directory.appendingPathComponent("inbox-\(UUID().uuidString).json")
        }
        try files.moveItem(at: record, to: target)
    }

    private func removeMovieIfUnreferenced(_ source: URL) {
        do {
            let remaining = try records(in: root) + records(in: retryDirectory, allowMissing: true)
                + records(in: quarantineDirectory, allowMissing: true) + records(in: missingAttachments, allowMissing: true)
            for record in remaining {
                let attributes = try files.attributesOfItem(atPath: record.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular else { continue }
                if Self.decode(try recordData(at: record))?["file"] == source.lastPathComponent { return }
            }
            try files.removeItem(at: source)
        } catch {
            // Keep the source if another record could not be checked or cleanup fails.
        }
    }

    private func recordData(at record: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: record)
        defer { try? handle.close() }
        return try handle.read(upToCount: Self.maxRecordBytes + 1) ?? Data()
    }

    private func withReaderLock<T>(_ action: () throws -> T) throws -> T {
        let path = root.appendingPathComponent(".share-inbox.lock").path
        let descriptor = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor != -1 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { _ = Darwin.close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0 {
            let code = errno
            if code != EINTR { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        }
        return try action()
    }

    private static func isRecord(_ name: String) -> Bool {
        name == "inbox.json" || (name.hasPrefix("inbox-") && name.hasSuffix(".json"))
    }

    private static func validText(_ text: String) -> Bool {
        text.utf8.count <= maxTextBytes && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func decode(_ data: Data) -> [String: String]? {
        guard data.count <= maxRecordBytes else { return nil }
        return try? JSONDecoder().decode([String: String].self, from: data)
    }

    private static func isMissing(_ error: Error) -> Bool {
        let failure = error as NSError
        if failure.domain == NSPOSIXErrorDomain { return failure.code == Int(ENOENT) }
        return failure.domain == NSCocoaErrorDomain && [CocoaError.fileNoSuchFile.rawValue, CocoaError.fileReadNoSuchFile.rawValue].contains(failure.code)
    }
}

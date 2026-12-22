import Foundation

@main struct ShareInboxChecks {
    static func main() throws {
        try withInbox(checkMalformedAndMissingEntries)
        try withInbox(checkMissingAttachmentRecovery)
        try withInbox(checkTransientReadRecovery)
        try withInbox(checkRetryDoesNotBlockReady)
        try withInbox(checkStaleClaims)
        try withInbox(checkCommitFailure)
        try withInbox(checkSharedMovieReferences)
        try withInbox(checkConcurrentClaim)
        try withInbox(checkExtensionWriter)
        try withInbox(checkEscapedTextWriter)
        try withInbox(checkGroupContainerProfileParsing)
        try withInbox(checkReceiveReleasesLockDuringImport)
        try withInbox(checkSweepOrphans)
    }

    private static func withInbox(_ check: (URL, ShareInbox) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try check(root, ShareInbox(root: root))
    }

    private static func checkMalformedAndMissingEntries(root: URL, queue: ShareInbox) throws {
        let corrupt = Data("{truncated".utf8)
        try corrupt.write(to: root.appendingPathComponent("inbox.json"))
        try record(["file": "missing.mov"], "inbox-010.json", root)
        var oversized = Data(#"{"text":"valid-looking oversized record"}"#.utf8)
        oversized.append(Data(repeating: 0x20, count: 50_000))
        try oversized.write(to: root.appendingPathComponent("inbox-011.json"))
        try record(["text": "\n  "], "inbox-012.json", root)
        try record(["text": "ready links stay in order"], "inbox-013.json", root)
        try record(["text": "next remains on disk"], "inbox-014.json", root)
        let state = try queue.scan()
        require(state.ready.map(\.payload) == [.text("ready links stay in order"), .text("next remains on disk")], "bad records block ready shares")
        require(state.retryable.isEmpty && state.unavailableCount == 0, "definite failures are not transient")
        require(state.quarantinedCount == 4, "quarantine did not report its preserved records")
        let directory = root.appendingPathComponent("inbox-quarantine")
        let files = FileManager.default
        let archived = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let missing = try files.contentsOfDirectory(at: directory.appendingPathComponent("missing-attachments"), includingPropertiesForKeys: nil)
        require(archived.filter { $0.pathExtension == "json" }.count == 3 && missing.count == 1, "not all definite failures were preserved")
        require(archived.contains { (try? Data(contentsOf: $0)) == corrupt }, "corrupt record bytes were not preserved")
        let imported = try queue.receive(state.ready[0]) { $0 == .text("ready links stay in order") }
        require(imported, "first ready link was not accepted")
        let remaining = try queue.scan()
        require(remaining.ready.map(\.payload) == [.text("next remains on disk")], "accepting one entry removed the next")
        require(remaining.quarantinedCount == 4, "the quarantine count vanished after the next scan")
        print("PASS malformed and missing records are preserved and bypassed")
    }

    private static func checkMissingAttachmentRecovery(root: URL, queue: ShareInbox) throws {
        try record(["file": "temporarily-absent.mov"], "inbox-001.json", root)
        let before = try queue.scan()
        require(before.quarantinedCount == 1 && before.ready.isEmpty, "missing attachment should leave the ready queue")
        let attachment = root.appendingPathComponent("temporarily-absent.mov")
        try Data("restored attachment".utf8).write(to: attachment)
        try record(["text": "ready text"], "inbox-002.json", root)
        let restored = try ShareInbox(root: root).scan()
        require(restored.ready.map(\.payload) == [.text("ready text")] && restored.retryable.map(\.payload) == [.file(attachment)], "restored attachment should be available after ready items")
        require(restored.quarantinedCount == 0, "restored attachment is still counted as quarantined")
        print("PASS a restored attachment rejoins the retry queue")
    }

    private static func checkTransientReadRecovery(root: URL, queue: ShareInbox) throws {
        let name = "inbox-001.json"
        let unreadable = root.appendingPathComponent(name)
        try record(["text": "temporarily unreadable"], name, root)
        try record(["text": "readable share"], "inbox-002.json", root)
        let files = FileManager.default
        try files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadable.path)
        defer { try? files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadable.path) }
        let state = try queue.scan()
        require(state.ready.map(\.payload) == [.text("readable share")] && state.unavailableCount == 1, "an unreadable record blocked the next one")
        require(state.quarantinedCount == 0 && files.fileExists(atPath: unreadable.path), "a transient read error misclassified an intact record")
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: unreadable.path)
        let restored = try queue.scan()
        require(restored.ready.map(\.payload) == [.text("temporarily unreadable"), .text("readable share")] && restored.unavailableCount == 0, "unreadable entry is not retried when access returns")
        print("PASS a transient read error leaves the intact record retryable")
    }

    private static func checkRetryDoesNotBlockReady(root: URL, queue: ShareInbox) throws {
        let source = root.appendingPathComponent("retry.mov")
        let bytes = Data("retry movie fixture".utf8)
        try bytes.write(to: source)
        try record(["file": "retry.mov"], "inbox.json", root)
        try record(["text": "later"], "inbox-001.json", root)
        let initial = try queue.scan()
        require(initial.ready.first?.payload == .file(source), "legacy record must remain readable")
        let failed = try queue.receive(initial.ready[0]) { _ in false }
        require(!failed, "failed import was reported as accepted")
        let remainingBytes = try Data(contentsOf: source)
        require(remainingBytes == bytes, "failed import altered the movie")
        let reopened = ShareInbox(root: root)
        let state = try reopened.scan()
        require(state.ready.map(\.payload) == [.text("later")], "failed import blocks a ready entry after reopening")
        require(state.retryable.map(\.payload) == [.file(source)], "failed import is not available for retry after reopening")
        _ = try reopened.receive(state.ready[0]) { _ in true }
        _ = try reopened.receive(state.retryable[0]) { _ in false }
        let retry = try reopened.scan()
        require(retry.retryable.count == 1 && retry.ready.isEmpty, "repeated failure lost or duplicated the retry item")
        let imported = try reopened.receive(retry.retryable[0]) { $0 == .file(source) }
        require(imported && !FileManager.default.fileExists(atPath: source.path), "successful retry did not consume the movie")
        print("PASS a failed import remains retryable across reopen while ready items proceed")
    }

    private static func checkStaleClaims(root: URL, queue: ShareInbox) throws {
        let name = "inbox.json"
        try record(["text": "old entry"], name, root)
        let stale = try queue.scan().ready[0]
        try record(["text": "replacement entry"], name, root)
        var called = false
        let accepted = try queue.receive(stale) { _ in called = true; return true }
        require(!accepted && !called, "stale claim consumed a replacement record")
        let fresh = try queue.scan().ready[0]
        let first = try queue.receive(fresh) { $0 == .text("replacement entry") }
        let duplicate = try queue.receive(fresh) { _ in called = true; return true }
        require(first && !duplicate && !called, "same claim imported twice")
        print("PASS stale claim never consumes a replacement or reimports a record")
    }

    private static func checkCommitFailure(root: URL, queue: ShareInbox) throws {
        let files = FileManager.default
        let name = "inbox-040.json"
        let manifest = root.appendingPathComponent(name)
        try record(["text": "preserve on commit failure"], name, root)
        let entry = try queue.scan().ready[0]
        try files.setAttributes([.immutable: true], ofItemAtPath: manifest.path)
        defer { try? files.setAttributes([.immutable: false], ofItemAtPath: manifest.path) }
        var importCompleted = false
        do {
            _ = try queue.receive(entry) { _ in importCompleted = true; return true }
            fatalError("immutable manifest was reported as consumed")
        } catch {
            require(importCompleted && files.fileExists(atPath: manifest.path), "commit failure lost the staged record")
        }
        try files.setAttributes([.immutable: false], ofItemAtPath: manifest.path)
        let reopened = ShareInbox(root: root)
        let retry = try reopened.scan().ready[0]
        let accepted = try reopened.receive(retry) { _ in true }
        require(accepted && !files.fileExists(atPath: manifest.path), "commit could not be retried when access returned")
        print("PASS the manifest survives a commit failure and can be accepted later")
    }

    private static func checkSharedMovieReferences(root: URL, queue: ShareInbox) throws {
        let source = root.appendingPathComponent("shared.mov")
        try Data("shared movie fixture".utf8).write(to: source)
        try record(["file": "shared.mov"], "inbox-020.json", root)
        try record(["file": "shared.mov"], "inbox-021.json", root)
        let entries = try queue.scan().ready
        _ = try queue.receive(entries[1]) { _ in false }
        _ = try queue.receive(entries[0]) { _ in true }
        let state = try queue.scan()
        require(FileManager.default.fileExists(atPath: source.path) && state.retryable.count == 1, "movie still needed by another entry was removed")
        _ = try queue.receive(state.retryable[0]) { _ in true }
        require(!FileManager.default.fileExists(atPath: source.path), "movie remains after the last reference is consumed")
        print("PASS consuming one record preserves media referenced by another")
    }

    private static func checkConcurrentClaim(root: URL, queue: ShareInbox) throws {
        try record(["text": "claim once"], "inbox-030.json", root)
        let entry = try queue.scan().ready[0]
        let outcomes = ClaimOutcomes()
        DispatchQueue.concurrentPerform(iterations: 12) { _ in
            do {
                if try ShareInbox(root: root).receive(entry, importing: { _ in
                    outcomes.called()
                    Thread.sleep(forTimeInterval: 0.02)
                    return true
                }) { outcomes.accepted() }
            } catch { outcomes.failed() }
        }
        require(outcomes.callbacks == 1 && outcomes.acceptances == 1 && outcomes.errors == 0, "competing readers imported the same record more than once")
        print("PASS concurrent claims import the exact record once")
    }

    private static func checkExtensionWriter(root: URL, queue: ShareInbox) throws {
        let source = root.appendingPathComponent("input.mov")
        let bytes = Data("movie attachment".utf8)
        try bytes.write(to: source)
        try queue.enqueueMovie(from: source)
        try queue.enqueueText("分享链接")
        let entries = try queue.scan().ready
        require(entries.count == 2 && entries.contains { $0.payload == .text("分享链接") }, "published shares cannot be read")
        guard case .file(let copy)? = entries.map(\.payload).first(where: {
            if case .file = $0 { return true }
            return false
        }) else { fatalError("published movie not found") }
        let copied = try Data(contentsOf: copy)
        require(copy != source && copied == bytes, "writer does not retain the original movie bytes")
        let unavailableRoot = root.appendingPathComponent("absent", isDirectory: true)
        do {
            try ShareInbox(root: unavailableRoot).enqueueMovie(from: source)
            fatalError("writer reported success with an unavailable container")
        } catch {
            require(FileManager.default.fileExists(atPath: source.path), "writer failure removed the original")
        }
        print("PASS share-extension writer publishes text and a complete movie copy")
    }

    private static func checkEscapedTextWriter(root: URL, queue: ShareInbox) throws {
        let text = "x" + String(repeating: "\u{0001}", count: 8_191)
        try queue.enqueueText(text)
        let state = try queue.scan()
        require(state.ready.map(\.payload) == [.text(text)] && state.quarantinedCount == 0, "valid UTF-8 text was quarantined after JSON escaping")
        print("PASS writer and reader agree on the largest escaped text payload")
    }

    private static func checkGroupContainerProfileParsing(root: URL, queue: ShareInbox) throws {
        let fields: [String: Any] = [
            "Entitlements": [
                "com.apple.security.application-groups": [
                    "group.com.unrelated.other",
                    "group.TEAM123.com.videoscribe.private.local"
                ]
            ]
        ]
        let plist = try PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
        // Place a decoy </plist> before <?xml to exercise the start.lowerBound search range fix.
        let profile = Data("</plist>decoy".utf8) + plist + Data([0xFD, 0x00])
        let parsed = GroupContainer.groupIdentifiers(in: profile)
        require(parsed == ["group.TEAM123.com.videoscribe.private.local", GroupContainer.identifier],
                "provisioned SideStore group was not prioritized over fallback")
        let oversized = profile + Data(count: 2 * 1024 * 1024)
        require(GroupContainer.groupIdentifiers(in: oversized) == [GroupContainer.identifier],
                "oversized provisioning profile was not rejected")
        let bundleURL = root.appendingPathComponent("Test.bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        let infoPlist: [String: Any] = [
            "CFBundleIdentifier": "com.test.bundle",
            "CFBundleName": "Test",
            "CFBundlePackageType": "BNDL"
        ]
        try PropertyListSerialization.data(fromPropertyList: infoPlist, format: .xml, options: 0)
            .write(to: bundleURL.appendingPathComponent("Info.plist"))
        try oversized.write(to: bundleURL.appendingPathComponent("embedded.mobileprovision"))
        if let bundle = Bundle(url: bundleURL) {
            require(GroupContainer.profileGroupIdentifiers(in: bundle) == [GroupContainer.identifier],
                    "oversized profile on disk was not skipped before reading")
        }
        print("PASS GroupContainer prioritizes SideStore mobileprovision groups and guards plist bounds/size")
    }

    private static func checkReceiveReleasesLockDuringImport(root: URL, queue: ShareInbox) throws {
        try queue.enqueueText("https://v.douyin.com/lock-release-check/")
        let entry = try queue.scan().ready[0]
        let lockPath = root.appendingPathComponent(".share-inbox.lock").path
        var lockReleasedDuringImport = false
        let accepted = try queue.receive(entry) { _ in
            let fd = Darwin.open(lockPath, O_RDONLY | O_CLOEXEC)
            if fd != -1 {
                defer { _ = Darwin.close(fd) }
                if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                    lockReleasedDuringImport = true
                    _ = flock(fd, LOCK_UN)
                }
            }
            return true
        }
        require(accepted && lockReleasedDuringImport, "flock remained held while importing closure executed (0xdead10cc risk)")
        print("PASS ShareInbox.receive releases flock before running importing copy")
    }

    private static func checkSweepOrphans(root: URL, queue: ShareInbox) throws {
        let fm = FileManager.default
        let now = Date()
        let oldMovieTime = now.addingTimeInterval(-7_200)
        let expiredRecordTime = now.addingTimeInterval(-8 * 86_400)

        let orphanMovie = root.appendingPathComponent("orphan.mov")
        let freshMovie = root.appendingPathComponent("fresh.mov")
        let keptMovie = root.appendingPathComponent("kept.mov")
        let expiredMovie = root.appendingPathComponent("expired.mov")
        for url in [orphanMovie, freshMovie, keptMovie, expiredMovie] {
            try Data("movie".utf8).write(to: url)
        }
        try fm.setAttributes([.modificationDate: oldMovieTime], ofItemAtPath: orphanMovie.path)
        try fm.setAttributes([.modificationDate: expiredRecordTime], ofItemAtPath: expiredMovie.path)

        let retryDir = root.appendingPathComponent("inbox-retry", isDirectory: true)
        let quarantineDir = root.appendingPathComponent("inbox-quarantine", isDirectory: true)
        let missingDir = quarantineDir.appendingPathComponent("missing-attachments", isDirectory: true)
        for dir in [retryDir, quarantineDir, missingDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let keptRecord = retryDir.appendingPathComponent("inbox-keep.json")
        let expiredRetryRecord = retryDir.appendingPathComponent("inbox-expired.json")
        let expiredQuarantineRecord = quarantineDir.appendingPathComponent("inbox-old-bad.json")
        let expiredMissingRecord = missingDir.appendingPathComponent("inbox-old-miss.json")

        try record(["file": "kept.mov"], "inbox-keep.json", retryDir)
        try record(["file": "expired.mov"], "inbox-expired.json", retryDir)
        try Data("{bad".utf8).write(to: expiredQuarantineRecord)
        try record(["file": "absent.mov"], "inbox-old-miss.json", missingDir)
        for stale in [expiredRetryRecord, expiredQuarantineRecord, expiredMissingRecord] {
            try fm.setAttributes([.modificationDate: expiredRecordTime], ofItemAtPath: stale.path)
        }

        let snapshot = try queue.scan()
        require(snapshot.retryable.count == 1 && snapshot.quarantinedCount == 0, "expired records were not swept by scan")
        require(!fm.fileExists(atPath: orphanMovie.path), "aged orphan movie was not removed")
        require(fm.fileExists(atPath: freshMovie.path), "fresh in-flight movie was prematurely deleted")
        require(fm.fileExists(atPath: keptMovie.path) && fm.fileExists(atPath: keptRecord.path), "referenced retry entry was deleted")
        require(!fm.fileExists(atPath: expiredMovie.path) && !fm.fileExists(atPath: expiredRetryRecord.path), "expired retry record and movie remained")
        require(!fm.fileExists(atPath: expiredQuarantineRecord.path) && !fm.fileExists(atPath: expiredMissingRecord.path), "expired quarantine records remained")

        let removed = try queue.sweepOrphans(orphanMovieAge: 60, expiredRecordAge: 120, now: now.addingTimeInterval(3_600))
        require(removed >= 1 && !fm.fileExists(atPath: freshMovie.path), "explicit sweepOrphans did not remove newly aged orphan")
        print("PASS sweepOrphans removes stale orphans and expired records while sparing fresh/referenced files")
    }

    private static func record(_ payload: [String: String], _ name: String, _ root: URL) throws {
        try JSONSerialization.data(withJSONObject: payload).write(to: root.appendingPathComponent(name), options: .atomic)
    }

    private static func require(_ condition: Bool, _ message: String) {
        guard condition else {
            FileHandle.standardError.write(Data("FAIL \(message)\n".utf8))
            exit(1)
        }
    }

    private final class ClaimOutcomes: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var callbacks = 0
        private(set) var acceptances = 0
        private(set) var errors = 0

        func called() { lock.lock(); callbacks += 1; lock.unlock() }
        func accepted() { lock.lock(); acceptances += 1; lock.unlock() }
        func failed() { lock.lock(); errors += 1; lock.unlock() }
    }
}

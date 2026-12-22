import Foundation

@main
struct SelectionChecks {
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func file(_ name: String) throws -> URL {
            let u = directory.appendingPathComponent(name)
            try Data(name.utf8).write(to: u)
            return u
        }
        let original = try file("source-A.mov")
        var state = SubtitleFiles()
        precondition(state.source(fallback: original) == original)
        precondition(state.displayName(fallback: original, name: "上次分享.mp4") == "上次分享.mp4")
        precondition(state.displayName(fallback: original, name: "") == "source-A.mov")
        let output = try file("output-A.mov")
        let preview = try file("preview-A.mov")
        state.preview = preview
        state.result = output
        // A picker cancellation never invokes beginReplacement; A stays usable.
        precondition(state.result == output && state.source(fallback: original) == original)

        // Clean reference lifecycle checks
        let cleanRef = try file("clean-ref.mov")
        state.selectCleanReference(cleanRef, name: "clean-ref.mov")
        precondition(state.cleanReference == cleanRef)
        precondition(state.cleanReferenceName == "clean-ref.mov")
        precondition(state.preview == nil && state.result == nil)
        precondition(!FileManager.default.fileExists(atPath: output.path) && !FileManager.default.fileExists(atPath: preview.path))
        state.discardCleanReference()
        precondition(state.cleanReference == nil && !FileManager.default.fileExists(atPath: cleanRef.path))

        state.beginReplacement()
        // The B copy failed before selectOwned. Both publishing actions and fallback A must be unavailable.
        precondition(state.source(fallback: original) == nil, "old source resurrected after failed replacement")
        precondition(state.preview == nil && state.result == nil, "old output remained publishable")
        precondition(FileManager.default.fileExists(atPath: original.path))
        let local = try file("imported-C.mov")
        precondition(state.displayName(fallback: original, name: "上次分享.mp4") == nil)
        state.selectOwned(local, originalName: "门店实拍.mov")
        precondition(state.displayName(fallback: original, name: "上次分享.mp4") == "门店实拍.mov")
        precondition(state.source(fallback: original) == local)
        state.beginReplacement()
        precondition(!FileManager.default.fileExists(atPath: local.path))
        print("PASS unchanged picker cancellation, clean reference lifecycle, failed B invalidates A and stale files, C import and cleanup")
    }
}

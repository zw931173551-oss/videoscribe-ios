import Foundation
@main struct ReviewTimelineChecks {
    @MainActor static func main() throws {
        let a = TranscriptSegment(start: 0, end: 10, text: "第一段")
        let b = TranscriptSegment(start: 9.5, end: 20, text: "第二段")
        var result = TranscriptResult(transcript: "第一段\n第二段", keyPoints: [])
        result.segments = [a,b]
        precondition(ReviewTimeline.activeID(at: 0, segments: result.segments) == a.id)
        precondition(ReviewTimeline.activeID(at: 9.7, segments: result.segments) == b.id)
        precondition(ReviewTimeline.activeID(at: 20, segments: result.segments) == b.id)
        precondition(ReviewTimeline.activeID(at: -1, segments: result.segments) == nil)
        let edited = result.replacingSegment(a.id, text: "修改后的第一段", keyPoints: { [$0] })!
        precondition(edited.segments[0].id == a.id && edited.segments[0].start == a.start && edited.segments[0].end == a.end)
        precondition(edited.transcript == "修改后的第一段\n第二段")
        precondition(edited.subtitleText().contains("00:00:00,000 --> 00:00:10,000\n修改后的第一段"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("isolated media fixture".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: source) }
        let library = TranscriptLibrary(directory: root)
        library.save(edited, source: "test-source", mediaURL: source)
        precondition(library.storageError == nil)
        let reloaded = TranscriptLibrary(directory: root)
        precondition(reloaded.records[0].result.segments == edited.segments)
        precondition(try! Data(contentsOf: reloaded.mediaURL(for: reloaded.records[0])!) == Data("isolated media fixture".utf8))

        // Verify SRT sanitization strips blank lines and guards non-finite or inverted timestamps.
        var malformed = TranscriptResult(transcript: "首句", keyPoints: [])
        malformed.segments = [
            TranscriptSegment(start: .nan, end: .infinity, text: "首句\n\n  \n次句"),
            TranscriptSegment(start: 10, end: 5, text: "   ")
        ]
        precondition(malformed.subtitleText() == "1\n00:00:00,000 --> 00:00:00,000\n首句\n次句")
        precondition(ReviewTimeline.activeID(at: .nan, segments: result.segments) == nil)
        precondition(ReviewTimeline.activeID(at: 5, segments: []) == nil)
        print("PASS: overlap selection, scrub boundaries, segment edit keeps IDs/time/SRT, history retains local media and timeline")
    }
}

import Foundation
@main struct OffsetChecks {
    static func main() async throws {
        let a = CommandLine.arguments
        let out = try await SherpaSenseVoiceTranscriber(modelDirectory: URL(fileURLWithPath:a[2])).transcribe(fileURL:URL(fileURLWithPath:a[1]))
        guard let first = out.segments.first, let last = out.segments.last else { throw CocoaError(.fileReadCorruptFile) }
        print("segments=\(out.segments.count) start=\(first.start) end=\(last.end)")
        guard abs(first.start-7) <= 0.1, last.end > 17 && last.end < 18 else { exit(1) }
    }
}

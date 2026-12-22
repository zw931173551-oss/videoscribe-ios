import Foundation
import AVFoundation
@main struct LongMediaChecks {
    static func main() async throws {
        let media = URL(fileURLWithPath:CommandLine.arguments[1])
        let models = URL(fileURLWithPath:CommandLine.arguments[2])
        let reference = try String(contentsOfFile: CommandLine.arguments[3], encoding:.utf8)
        let result = try await SherpaSenseVoiceTranscriber(modelDirectory: models).transcribe(fileURL: media)
        let segments = result.segments
        let duration = try await AVURLAsset(url: media).load(.duration).seconds
        guard duration > 340, duration < 343, let first = segments.first, let last = segments.last,
              first.start < 3, last.end > duration - 3 else { throw CocoaError(.fileReadCorruptFile) }
        let actual = Array(result.transcript.lowercased().filter { $0.isLetter || $0.isNumber })
        let expected = Array(reference.lowercased().filter { $0.isLetter || $0.isNumber })
        guard expected.count >= 80 else { throw CocoaError(.fileReadCorruptFile) }
        for fraction in [0.0, 0.5, 0.95] {
            let start = Int(Double(expected.count - 20) * fraction)
            let probe = expected[start..<start+20]
            let windows = (0...12).map { String(probe.dropFirst($0).prefix(8)) }
            guard windows.contains(where: String(actual).contains) else { throw CocoaError(.fileReadCorruptFile) }
        }
        print("PASS 5:42 real sample: duration=\(duration) first=\(first.start) last=\(last.end) segments=\(segments.count) chars=\(actual.count) reference windows matched head/middle/tail")
    }
}

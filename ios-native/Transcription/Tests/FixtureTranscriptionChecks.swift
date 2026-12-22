import Foundation
import AVFoundation

// Only the redistributable public FLEURS fixture is processed; no user video,
// link, transcript or account information is read or logged.
struct SystemSpeechTranscriber {
    static func extractSentences(_ text: String) -> [String] { [] }
}

@main
struct FixtureTranscriptionChecks {
    static func main() async throws {
        guard CommandLine.arguments.count == 3 else {
            throw NSError(domain: "TestArguments", code: 1)
        }
        let fixture = URL(fileURLWithPath: CommandLine.arguments[1])
        let models = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("videoscribe-fixture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repeated = directory.appendingPathComponent("repeated.wav")
        try createRepeatedFixture(from: fixture, to: repeated, repeats: 6)

        let speech = SherpaSenseVoiceTranscriber(modelDirectory: models)
        let first = try await speech.transcribe(fileURL: fixture)
        guard first.transcript.contains("告别"), first.transcript.contains("篇章") else {
            throw NSError(domain: "ShortFixtureMissingExpectedTerms", code: 1)
        }
        let second = try await speech.transcribe(fileURL: repeated)
        let count = second.transcript.components(separatedBy: "告别").count - 1
        guard count >= 6 else { throw NSError(domain: "RepeatedFixtureMissingTerms", code: count) }
        guard !second.warnings.isEmpty else { throw NSError(domain: "MissingOverlapWarning", code: 1) }
        print("PASS: short public Chinese fixture matched expected terms")
        print("PASS: six-repeat fixture contained expected keyword \(count) times; overlap warning present")
        print("NOTE: this is a Mac test, not iPhone hardware or full accuracy validation")
    }

    private static func createRepeatedFixture(from inputURL: URL, to outputURL: URL, repeats: Int) throws {
        let input = try AVAudioFile(forReading: inputURL)
        guard input.length > 0, input.length <= AVAudioFramePosition(UInt32.max),
              let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat,
                                            frameCapacity: AVAudioFrameCount(input.length)) else {
            throw NSError(domain: "BadFixture", code: 1)
        }
        try input.read(into: buffer)
        let output = try AVAudioFile(forWriting: outputURL, settings: input.fileFormat.settings,
                                     commonFormat: input.processingFormat.commonFormat,
                                     interleaved: input.processingFormat.isInterleaved)
        for _ in 0..<repeats { try output.write(from: buffer) }
    }
}

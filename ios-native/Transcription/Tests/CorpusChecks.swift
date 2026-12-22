import Foundation
@main struct CorpusChecks {
    struct Case: Decodable { let filename: String }
    static func main() async throws {
        let args = CommandLine.arguments
        let cases = try JSONDecoder().decode([Case].self, from: Data(contentsOf: URL(fileURLWithPath: args[1])))
        let root = URL(fileURLWithPath: args[2]), output = URL(fileURLWithPath: args[4])
        let model = SherpaSenseVoiceTranscriber(modelDirectory: URL(fileURLWithPath: args[3]))
        var responses = [String:String]()
        for sample in cases {
            do { responses[sample.filename] = try await model.transcribe(fileURL: root.appendingPathComponent(sample.filename)).transcript }
            catch { responses[sample.filename] = "" }
        }
        try JSONEncoder().encode(responses).write(to: output, options: .atomic)
        print("Processed \(responses.count) audio files, empty \(responses.values.filter(\.isEmpty).count)")
    }
}

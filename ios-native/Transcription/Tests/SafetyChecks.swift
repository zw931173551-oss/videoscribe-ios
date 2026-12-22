// This file is appended to the production source by run.sh, so its tests can
// exercise private implementation details without changing app visibility.

struct SystemSpeechTranscriber {
    static func extractSentences(_ text: String) -> [String] { [] }
}

extension SherpaSenseVoiceTranscriber {
    static func checkBoundaryAndLowVolume() {
        precondition(!containsNonzeroAudio([0, 0, 0]))
        precondition(containsNonzeroAudio([0, 0.000000001, 0]))
        precondition(!containsNonzeroAudio([0.5, 0.5, 0, 0], from: 2))
        precondition(containsNonzeroAudio([0.5, 0.5, 0, 0.001], from: 2))
        releaseCachedRecognizer()
        let input = (0..<235).map(Float.init)
        var pending = input
        var offset = 0
        var coverage = [Int](repeating: 0, count: input.count)
        while pending.count >= 100 {
            let boundary = quietBoundary(in: pending, sampleRate: 10, maxChunk: 100)
            precondition(boundary.samples > 5 && boundary.samples <= 100)
            for index in offset..<(offset + boundary.samples) { coverage[index] += 1 }
            let removed = boundary.samples - 5
            pending.removeFirst(removed)
            offset += removed
        }
        for index in offset..<input.count { coverage[index] += 1 }
        precondition(coverage.allSatisfy { $0 >= 1 })
        precondition(coverage.contains { $0 == 2 })
    }
}

@main
struct SafetyChecks {
    static func main() throws {
        SherpaSenseVoiceTranscriber.checkBoundaryAndLowVolume()
        precondition(SherpaSenseVoiceTranscriber.normalizeDecodedText("<|zh|>洗车29.9元角，另付8元角费。") == "洗车29.9元，另付8元角费。")
        precondition(SherpaSenseVoiceTranscriber.normalizeDecodedText("洗车29元9角，1.2元角度量表。") == "洗车29元9角，1.2元角度量表。")
        precondition(SherpaSenseVoiceTranscriber.normalizeDecodedText("共2.50元角") == "共2.50元")
        print("PASS: normalize a redundant currency unit without changing amounts or adjacent words")
        let sentinel = OpaquePointer(bitPattern: 1)!
        var streamDestroyed = 0
        var recognizerDestroyed = 0
        var resultDestroyed = 0
        var savedModel: UnsafePointer<CChar>?
        var savedTokens: UnsafePointer<CChar>?
        var stub = NativeSpeechAPI(
            createRecognizer: { config in
                savedModel = config.pointee.model_config.sense_voice.model
                savedTokens = config.pointee.model_config.tokens
                return sentinel
            },
            destroyRecognizer: { _ in recognizerDestroyed += 1 },
            createStream: { _ in nil },
            destroyStream: { _ in streamDestroyed += 1 },
            accept: { _, _, _, _ in }, decode: { _, _ in }, result: { _ in nil },
            destroyResult: { _ in resultDestroyed += 1 }
        )
        let expectedModel = "model-" + String(repeating: "a", count: 800)
        let expectedTokens = "tokens-" + String(repeating: "b", count: 800)
        var recognizer: SafeSenseVoiceRecognizer? = try SafeSenseVoiceRecognizer(
            modelPath: expectedModel, tokensPath: expectedTokens, api: stub)
        for index in 0..<10_000 { _ = String(repeating: "temporary-\(index)", count: 30) }
        precondition(savedModel.map { String(cString: $0) } == expectedModel)
        precondition(savedTokens.map { String(cString: $0) } == expectedTokens)
        do {
            _ = try recognizer!.decode(samples: [0.1], sampleRate: 16_000)
            fatalError("missing stream was accepted")
        } catch SherpaSpeechError.streamFailed {}
        recognizer = nil
        precondition(recognizerDestroyed == 1 && streamDestroyed == 0)

        stub.createRecognizer = { _ in nil }
        do {
            _ = try SafeSenseVoiceRecognizer(modelPath: "m", tokensPath: "t", api: stub)
            fatalError("missing recognizer was accepted")
        } catch SherpaSpeechError.initializationFailed {}
        stub.createRecognizer = { _ in sentinel }
        stub.createStream = { _ in sentinel }
        do {
            let other = try SafeSenseVoiceRecognizer(modelPath: "m", tokensPath: "t", api: stub)
            do {
                _ = try other.decode(samples: [0.1], sampleRate: 16_000)
                fatalError("missing result was accepted")
            } catch SherpaSpeechError.resultFailed {}
        }
        precondition(streamDestroyed == 1 && resultDestroyed == 0 && recognizerDestroyed == 2)
        print("PASS: configuration pointer lifetime, nil handles/results and cleanup")
        print("PASS: quiet nonzero audio and overlapping boundary sample coverage")
    }
}

import Foundation
@main struct DurationLimitChecks {
    static func main() async throws {
        let args = CommandLine.arguments
        let engine = SherpaSenseVoiceTranscriber(modelDirectory: URL(fileURLWithPath: args[3]))
        let result = try await engine.transcribe(fileURL: URL(fileURLWithPath: args[1]))
        for (start, end, keyword) in [(0.0,25.0,"森林"),(1790.0,1820.0,"联合国"),(3570.0,3600.0,"金字塔")] {
            guard result.segments.filter({$0.end >= start && $0.start <= end}).map(\.text).joined().contains(keyword)
            else { throw CocoaError(.fileReadCorruptFile) }
        }
        do {
            _ = try await engine.transcribe(fileURL: URL(fileURLWithPath: args[2]))
        } catch {
            guard error.localizedDescription.contains("60") || error.localizedDescription.contains("小时") else { throw error }
            print("PASS 3600 seconds with speech at beginning/middle/end; 3601 seconds rejected")
            return
        }
        throw CocoaError(.fileReadCorruptFile)
    }
}

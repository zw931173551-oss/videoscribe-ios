import Foundation

@main struct ActualUpgradeChecks {
    @MainActor static func main() throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let originalFile = directory.appendingPathComponent("transcript-library-v1.json")
        let before = try Data(contentsOf: originalFile)
        let raw = try JSONSerialization.jsonObject(with: before) as? [[String: Any]]
        let library = TranscriptLibrary(directory: directory)
        guard library.storageError == nil, let raw, !raw.isEmpty, library.records.count == raw.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let expected = Set(raw.compactMap { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) })
        guard expected == Set(library.records.map(\.id)) else { throw CocoaError(.fileReadCorruptFile) }
        let attached = library.records.filter { $0.mediaPath != nil }
        let found = attached.filter { library.mediaURL(for: $0) != nil }.count
        print("V0.7 reopened all \(raw.count) V0.6 record IDs, \(found)/\(attached.count) references resolve, private titles and text omitted")
        guard found == attached.count, try Data(contentsOf: originalFile) == before else { throw CocoaError(.fileReadCorruptFile) }
        print("PASS: local copy of device data remains byte-identical")
    }
}

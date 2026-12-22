import Foundation
import CryptoKit
@main enum RealOCRChecks {
    struct Sample: Codable { let group: String; let path: String; let sha256: String; let fields: [String] }
    static func main() throws {
        setbuf(stdout,nil)
        let manifest = URL(fileURLWithPath: CommandLine.arguments[1])
        let samples = try JSONDecoder().decode([Sample].self, from: Data(contentsOf: manifest))
        var matched = 0, total = 0
        for (i,sample) in samples.enumerated() {
            let base = URL(fileURLWithPath: CommandLine.arguments[sample.group == "brief" ? 2 : 3])
            let data = try Data(contentsOf: base.appendingPathComponent(sample.path))
            precondition(SHA256.hash(data: data).map { String(format:"%02x",$0) }.joined() == sample.sha256)
            let text = (try? CaptureOCR.recognize(data)) ?? ""
            let normalized = text.components(separatedBy: .whitespacesAndNewlines).joined()
            let missing = sample.fields.filter { !normalized.contains($0) }
            matched += sample.fields.count - missing.count; total += sample.fields.count
            print("sample=\(i+1) fields=\(sample.fields.count-missing.count)/\(sample.fields.count) missing=\(missing)")
        }
        print("images=\(samples.count) matched=\(matched) total=\(total)")
    }
}

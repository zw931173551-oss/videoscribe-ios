// Compile after CaptureTools.swift in one source file to exercise the private
// recorder controller. This executable is for a dedicated simulator only.
#if os(iOS) && targetEnvironment(simulator)
import SwiftUI
import CryptoKit

@main struct CaptureSimulatorProbe: App {
    var body: some Scene { WindowGroup { Text("Capture regression").task { await run() } } }
    @MainActor func run() async {
        let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let run = ProcessInfo.processInfo.environment["CAPTURE_PROBE_RUN"].flatMap(UUID.init(uuidString:))
        let report = root.appendingPathComponent("capture-" + (run?.uuidString ?? "check") + ".txt")
        var results = [String]()
        func note(_ text: String) { results.append(text); try? results.joined(separator: "\n").write(to: report, atomically:true,encoding:.utf8) }
        let mode = ProcessInfo.processInfo.environment["CAPTURE_PROBE"] ?? "denied"
        do {
            if mode == "ocr" {
                let picture = Bundle.main.url(forResource:"screen",withExtension:"png")!
                let input = try Data(contentsOf:picture)
                let text = try await Task.detached { try CaptureOCR.recognize(input) }.value
                for field in ["新媒体助手", "现场录音", "图片提文案"] {
                    guard text.contains(field) else { throw ProbeFailure("OCR expected field missing") }
                }
                var result = OCRDocument(image: input, originalText: text, text: text, sourceName: "screen.png", frameTime: 4.2)
                result.text = "iOS 校对结果"
                let url = root.appendingPathComponent("saved.vocr")
                try result.write(to:url)
                let read = try OCRDocument.read(url)
                guard read.text == result.text && read.frameTime == 4.2 && SHA256.hash(data: read.image) == SHA256.hash(data: input) else { throw ProbeFailure("reopen OCR") }
                note("iOS Vision: 3/3 fields, original bytes/metadata/edited text roundtrip")
            } else if mode == "denied" {
                guard AVAudioSession.sharedInstance().recordPermission == .denied else { throw ProbeFailure("microphone denial must be configured first") }
                let recorder = FieldRecorder()
                var saved = false
                await recorder.start { _,_ in saved = true }
                guard recorder.recordingSince == nil, !saved, recorder.message == CaptureFailure.microphone.localizedDescription else { throw ProbeFailure("microphone permission error path") }
                note("iOS permission denied: no recording started, no empty result saved, actionable message")
                let inbox = CaptureInbox()
                let url = try inbox.begin()
                try FileManager.default.copyItem(at:Bundle.main.url(forResource:"sample",withExtension:"caf")!,to:url)
                recorder.reload()
                guard recorder.recovery.contains(url) else { throw ProbeFailure("recover from disk") }
                let failed = recorder.archive(url, save: { _,_ in throw CocoaError(.fileWriteOutOfSpace) }, reason:"")
                guard !failed, recorder.recovery.contains(url), CaptureInbox.hasAudio(url) else { throw ProbeFailure("save failure discarded raw file") }
                let ok = recorder.archive(url,save: { original,title in
                    guard original == url, title == "现场录音" else { throw ProbeFailure("save wrong media") }
                },reason:"已恢复")
                guard ok, !recorder.recovery.contains(url), CaptureInbox.hasAudio(url) else { throw ProbeFailure("retry archive") }
                note("iOS PCM CAF: simulated index out-of-space, reopen, retry, readable original retained")
            }
            note("PASS " + mode)
        } catch { note("FAIL " + error.localizedDescription) }
    }
}
private struct ProbeFailure: LocalizedError {
    let message:String
    init(_ message:String) { self.message=message }
    var errorDescription: String? { message }
}
#endif

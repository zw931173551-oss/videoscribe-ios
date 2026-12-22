import Foundation
import AppKit
import AVFoundation
import CoreImage
import UniformTypeIdentifiers

private enum Failure: Error { case check(String) }
private func check(_ test: Bool, _ label: String) throws {
    if !test { throw Failure.check(label) }
}
private func fixture(_ index: Int, mode: Int) throws -> Data {
    let height: CGFloat = mode == 1 ? 2900 : 640
    let image = NSImage(size: .init(width: 840, height: height))
    image.lockFocus()
    NSColor.white.setFill()
    NSRect(x: 0, y: 0, width: 840, height: height).fill()
    let transform = NSAffineTransform()
    transform.translateX(by: 65, yBy: height / 2)
    if mode == 2 { transform.rotate(byDegrees: -8) }
    transform.concat()
    let font = NSFont.systemFont(ofSize: mode == 3 ? 18 : 47)
    let color = mode == 4 ? NSColor(white: 0.5, alpha: 1) : .black
    let style: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
    ("今日菜单" as NSString).draw(at: .init(x: 0, y: 65), withAttributes: style)
    ("柠檬茶 \(20 + index) 元" as NSString).draw(at: .zero, withAttributes: style)
    if mode == 4 { NSColor.white.withAlphaComponent(0.20).setFill(); NSRect(x: 55, y: 0, width: 90, height: 140).fill() }
    image.unlockFocus()
    guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) else { throw Failure.check("fixture") }
    return png
}
@main
enum CaptureChecks {
    static func main() async throws {
        setbuf(stdout,nil)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("capture-check-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var matched = 0, fieldTotal = 0
        let names = ["菜单", "长截图", "斜拍", "小字", "反光"]
        for index in 0..<20 {
            let mode = index % 5
            let bytes = try fixture(index, mode: mode)
            let output = try CaptureOCR.recognize(bytes)
            let fields = ["柠檬茶", "\(20 + index)"]
            let found = fields.filter { output.contains($0) }.count
            matched += found; fieldTotal += fields.count
            print("rendered_image=\(index) condition=\(names[mode]) fields=\(found)/2")
            if mode == 0 { try check(found == fields.count, "menu field recognition") }
            if index == 0 {
                let upright = try CaptureOCR.preview(bytes)
                let rotated = CIImage(cgImage: upright).oriented(.left)
                guard let pixels = CIContext().createCGImage(rotated, from: rotated.extent) else { throw Failure.check("orientation fixture") }
                let encoded = NSMutableData()
                guard let writer = CGImageDestinationCreateWithData(encoded, UTType.jpeg.identifier as CFString, 1, nil) else { throw Failure.check("JPEG fixture") }
                CGImageDestinationAddImage(writer, pixels, [kCGImagePropertyOrientation: 6] as CFDictionary)
                try check(CGImageDestinationFinalize(writer),"EXIF fixture write")
                let oriented = try CaptureOCR.preview(encoded as Data)
                try check(oriented.width == upright.width && oriented.height == upright.height,"EXIF display dimensions")
                try check(try CaptureOCR.recognize(encoded as Data).contains("柠檬茶"),"EXIF camera orientation OCR")
                print("EXIF camera orientation: correct dimensions and Chinese field")
                var record = OCRDocument(image: bytes, originalText: output, text: "已校对", sourceName: "菜单.png", frameTime: nil)
                let file = root.appendingPathComponent("menu.vocr")
                try record.write(to: file)
                let reopened = try OCRDocument.read(file)
                try check(reopened.image == bytes && reopened.text == "已校对" && reopened.originalText == output && reopened.frameTime == nil, "OCR reopen retains full original")
                record.text = "二次校对"
                try record.write(to: file)
                try check(try OCRDocument.read(file).text == "二次校对", "persist edit")
                for frame in 0..<3 { try fixture(frame, mode: 0).write(to: root.appendingPathComponent("frame-\(frame).png")) }
            }
        }
        let trueImage = URL(fileURLWithPath: CommandLine.arguments[1])
        let realOutput = try CaptureOCR.recognize(Data(contentsOf: trueImage))
        let realFields = ["新媒体助手","现场录音","图片提文案"]
        let realMatched = realFields.filter { realOutput.contains($0) }.count
        print("real_screenshot_fields=\(realMatched)/\(realFields.count)")
        try check(realMatched >= 2, "real screenshot")
        print("controlled_fields=\(matched)/\(fieldTotal)")
        do { _ = try CaptureOCR.recognize(Data([1,2,3])); throw Failure.check("damaged file accepted") } catch is CaptureFailure {}

        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[2])
        process.standardInput = FileHandle.nullDevice
        let movie = root.appendingPathComponent("fixture.mov")
        process.arguments = ["-hide_banner","-loglevel","error","-framerate","1","-i",root.appendingPathComponent("frame-%d.png").path,"-vf","fps=10","-c:v","libx264","-pix_fmt","yuv420p",movie.path]
        try process.run()
        process.waitUntilExit()
        try check(process.terminationStatus == 0,"fixture clip")
        for time in [0.0, 0.9, 1.8, 2.0, 3.0] {
            let frame = try await CaptureOCR.frame(movie, at: time)
            let text = try CaptureOCR.recognize(frame.data)
            try check(text.contains("柠檬茶") && text.contains(String(20 + min(2, Int(time)))) && abs(frame.time - time) < 0.12,"video frame \(time)")
            print("requested=\(time) actual=\(frame.time)")
        }
        let inbox = CaptureInbox(directory: root.appendingPathComponent("Recordings"))
        let audio = try inbox.begin()
        try check(inbox.inspect().isEmpty, "pending reservation before audio")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[3]), to: audio)
        try check(inbox.inspect().contains(audio) && CaptureInbox.hasAudio(audio), "recover readable recording")
        try inbox.finish(audio)
        try check(inbox.inspect().isEmpty && CaptureInbox.hasAudio(audio), "finished original kept")
        let truncated = try inbox.begin()
        try Data([1,2,3]).write(to: truncated)
        try check(!CaptureInbox.hasAudio(truncated), "truncated audio rejected")
        try check(inbox.recoveryEntries().contains(where: { $0.url == truncated && !$0.readable }), "retained corrupted audio marked export-only")
        try inbox.discard(truncated)
        try check(inbox.recoveryEntries().isEmpty && !FileManager.default.fileExists(atPath: truncated.path), "discard removes both corrupt CAF and pending marker")

        // Orphan .pending marker without .caf is pruned cleanly
        let orphan = try inbox.begin()
        inbox.pruneOrphanMarkers(excluding: [])
        let markersLeft = try FileManager.default.contentsOfDirectory(at: inbox.directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "pending" }
        try check(markersLeft.isEmpty && !FileManager.default.fileExists(atPath: orphan.deletingPathExtension().appendingPathExtension("pending").path),
                  "pruneOrphanMarkers removes orphan pending marker")

        // Memory-safe 4K display cap on >24MP (48MP-class) image & OCR recognition
        let hugeData = try hugeFixture(width: 5600, height: 4400)
        let cappedDisplay = try CaptureOCR.preview(hugeData, longest: CaptureOCR.maxDisplayPixels)
        try check(max(cappedDisplay.width, cappedDisplay.height) <= 4096, "display preview exceeded 4096px cap")
        let hugeText = try CaptureOCR.recognize(hugeData)
        try check(hugeText.contains("柠檬茶"), "large >24MP OCR failed")

        print("PASS capture archive, recovery, discard, orphan cleanup, >24MP cap, twenty images, screenshot and five frame selections")
    }

    private static func hugeFixture(width: Int, height: Int) throws -> Data {
        let image = NSImage(size: .init(width: width, height: height))
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        let style: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 180), .foregroundColor: NSColor.black]
        ("超大照片测试 柠檬茶 88 元" as NSString).draw(at: .init(x: 320, y: height / 2), withAttributes: style)
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85]) else {
            throw Failure.check("hugeFixture")
        }
        return jpeg
    }
}

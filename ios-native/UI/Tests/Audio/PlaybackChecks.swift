import AVFoundation
import Foundation

@main struct PlaybackChecks {
    @MainActor static func main() async throws {
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        let playback = AudioPreviewSession()
        await playback.load(url, autoplay: false)
        precondition(playback.duration > 1 && !playback.isPlaying)
        playback.seek(to: playback.duration * 0.5)
        try await Task.sleep(nanoseconds: 400_000_000)
        precondition(abs(playback.position - playback.duration / 2) < 0.3)
        playback.toggle()
        try await Task.sleep(nanoseconds: 600_000_000)
        precondition(playback.isPlaying && playback.position > playback.duration / 2)
        playback.toggle()
        precondition(!playback.isPlaying)
        playback.stop()
        precondition(playback.duration == 0 && !playback.isPlaying)
        await playback.load(url.appendingPathExtension("absent"), autoplay: false)
        precondition(playback.message != nil && playback.duration == 0)

        // Ultra-short audio (< 0.05s) + cancellation + natural completion
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("playback-checks-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tiny = tempDir.appendingPathComponent("tiny.wav")
        try writeSilenceOrToneWAV(to: tiny, duration: 0.03)
        await playback.load(tiny, autoplay: false)
        precondition(playback.duration > 0 && playback.duration < 0.05)
        playback.toggle()
        playback.stop()

        let shortClip = tempDir.appendingPathComponent("short.wav")
        try writeSilenceOrToneWAV(to: shortClip, duration: 0.3)
        await playback.load(shortClip, autoplay: true)
        try await Task.sleep(nanoseconds: 800_000_000)
        precondition(!playback.isPlaying, "playback did not stop after AVPlayerItemDidPlayToEndTime")

        let cancelTask = Task { @MainActor in
            await playback.load(url, autoplay: false)
        }
        cancelTask.cancel()
        _ = await cancelTask.value
        playback.stop()

        print("PASS controls read actual duration, seek, play, pause, stop, handle ultra-short audio, end notification, cancel and missing audio")
    }

    private static func writeSilenceOrToneWAV(to url: URL, duration: Double) throws {
        let rate = 44_100.0
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames = Int((rate * duration).rounded())
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        for i in 0..<frames {
            buffer.floatChannelData![0][i] = Float(0.3 * sin(2 * Double.pi * 440 * Double(i) / rate))
        }
        try file.write(from: buffer)
    }
}

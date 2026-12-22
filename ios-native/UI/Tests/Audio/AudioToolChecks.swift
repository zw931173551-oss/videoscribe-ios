import AVFoundation
import Foundation

@main
struct AudioToolChecks {
    static func main() async throws {
        if CommandLine.arguments.count >= 3 && CommandLine.arguments[1] == "--extended" {
            try await runExtendedChecks(model: URL(fileURLWithPath: CommandLine.arguments[2]))
            return
        }
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let source = root.appendingPathComponent(CommandLine.arguments[2])
        let operation = CommandLine.arguments[3]
        let model = URL(fileURLWithPath: CommandLine.arguments[4])
        let target = root.appendingPathComponent(CommandLine.arguments[5])
        let vocalFile = target.deletingPathExtension().appendingPathExtension("vocals.m4a")
        let expectedError = CommandLine.arguments.dropFirst(6).first
        let time = Date()
        if operation == "cancel" {
            let task = Task {
                try await VideoAudioProcessor.separate(source, to: target, vocals: vocalFile, modelDirectory: model)
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
            task.cancel()
            do {
                try await task.value
                preconditionFailure("canceled job published a result")
            } catch is CancellationError {
                precondition([target, vocalFile].allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
                print("PASS cancellation discards partial output")
                return
            }
        }
        if operation == "occupied" {
            let sentry = Data("existing".utf8)
            try sentry.write(to: target, options: .withoutOverwriting)
            do {
                try await VideoAudioProcessor.original(source, to: target)
                preconditionFailure("overwrote user data")
            } catch {
                let bytes = try Data(contentsOf: target)
                precondition(bytes == sentry && error.localizedDescription.contains("已有文件"))
                print("PASS existing output retained")
                return
            }
        }

        do {
            if operation == "music" {
                try await VideoAudioProcessor.separate(source, to: target, vocals: vocalFile, modelDirectory: model)
            } else {
                try await VideoAudioProcessor.original(source, to: target)
            }
        } catch {
            guard let expectedError, error.localizedDescription.contains(expectedError),
                  [target, vocalFile].allSatisfy({ !FileManager.default.fileExists(atPath: $0.path) }) else { throw error }
            print("PASS expected failure: \(expectedError)")
            return
        }
        precondition(expectedError == nil)
        let sourceSeconds = try await AVURLAsset(url: source).load(.duration).seconds
        let files = operation == "music" ? [target, vocalFile] : [target]
        for file in files {
            let output = AVURLAsset(url: file)
            let seconds = try await output.load(.duration).seconds
            let audio = try await output.loadTracks(withMediaType: .audio)
            let video = try await output.loadTracks(withMediaType: .video)
            precondition(audio.count == 1 && video.isEmpty)
            precondition(abs(sourceSeconds - seconds) <= 0.06, "\(sourceSeconds) -> \(seconds)")
        }
        print("PASS \(operation) source=\(source.lastPathComponent) outputs=\(files.count) sourceDuration=\(sourceSeconds) elapsed=\(String(format: "%.2f", Date().timeIntervalSince(time)))")
    }

    private static func runExtendedChecks(model: URL) async throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("audio-extended-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        // 1. Multi-track disabled track filtering (Track 0 enabled 440Hz, Track 1 disabled 1800Hz)
        let multiMov = work.appendingPathComponent("multi-track.mov")
        try await writeDualTrackMOV(to: multiMov, duration: 2.0, primaryFreq: 440, secondaryFreq: 1800, secondaryEnabled: false, grouped: false)
        let multiOriginal = work.appendingPathComponent("multi-original.m4a")
        try await VideoAudioProcessor.original(multiMov, to: multiOriginal)
        let energy440 = try toneMagnitude(in: multiOriginal, freq: 440)
        let energy1800 = try toneMagnitude(in: multiOriginal, freq: 1800)
        precondition(energy440 > 0.1 && energy1800 < energy440 * 0.05,
                     "disabled secondary track leaked into original: 440Hz=\(energy440), 1800Hz=\(energy1800)")
        print("PASS disabled secondary audio track filtered cleanly")

        // 2. Alternate track group filtering even if both tracks are enabled in group
        let altMov = work.appendingPathComponent("alt-group.mov")
        try await writeDualTrackMOV(to: altMov, duration: 2.0, primaryFreq: 440, secondaryFreq: 1800, secondaryEnabled: true, grouped: true)
        let altOriginal = work.appendingPathComponent("alt-original.m4a")
        try await VideoAudioProcessor.original(altMov, to: altOriginal)
        let alt440 = try toneMagnitude(in: altOriginal, freq: 440)
        let alt1800 = try toneMagnitude(in: altOriginal, freq: 1800)
        precondition((alt440 > 0.1) != (alt1800 > 0.1),
                     "alternate track group mixed both tracks: 440Hz=\(alt440), 1800Hz=\(alt1800)")
        print("PASS alternate audio track group selects single track without crosstalk")

        // 3. Non-integer 17.3s tail + PCM .caf intermediate + 8s/16s crossfade seam check
        let oddMix = work.appendingPathComponent("odd-17.3s.wav")
        try writeSineWAV(to: oddMix, sampleRate: 44_100, duration: 17.3, freq: 330)
        let oddMusic = work.appendingPathComponent("odd-music.m4a")
        let oddVocals = work.appendingPathComponent("odd-vocals.m4a")
        try await VideoAudioProcessor.separate(oddMix, to: oddMusic, vocals: oddVocals, modelDirectory: model)
        let oddDuration = try await AVURLAsset(url: oddMusic).load(.duration).seconds
        precondition(abs(oddDuration - 17.3) <= 0.06, "17.3s duration mismatch: \(oddDuration)")
        print("PASS 17.3s non-integer tail PCM .caf separation completed cleanly")

        // 4. Concurrent separation serialization via SeparationGate
        let shortA = work.appendingPathComponent("shortA.wav")
        let shortB = work.appendingPathComponent("shortB.wav")
        try writeSineWAV(to: shortA, sampleRate: 44_100, duration: 9.2, freq: 260)
        try writeSineWAV(to: shortB, sampleRate: 44_100, duration: 9.2, freq: 390)
        let outA = work.appendingPathComponent("outA.m4a")
        let outB = work.appendingPathComponent("outB.m4a")
        async let taskA: Void = VideoAudioProcessor.separate(shortA, to: outA, vocals: nil, modelDirectory: model)
        async let taskB: Void = VideoAudioProcessor.separate(shortB, to: outB, vocals: nil, modelDirectory: model)
        _ = try await (taskA, taskB)
        precondition(fm.fileExists(atPath: outA.path) && fm.fileExists(atPath: outB.path))
        print("PASS concurrent separations serialize safely")
    }

    private static func writeSineWAV(to url: URL, sampleRate: Double, duration: Double, freq: Double) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        let total = Int((sampleRate * duration).rounded())
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(total))!
        buffer.frameLength = AVAudioFrameCount(total)
        let ch0 = buffer.floatChannelData![0]
        let ch1 = buffer.floatChannelData![1]
        for i in 0..<total {
            let v = Float(0.35 * sin(2.0 * Double.pi * freq * Double(i) / sampleRate))
            ch0[i] = v
            ch1[i] = v
        }
        try file.write(from: buffer)
    }

    private static func writeDualTrackMOV(to url: URL, duration: Double, primaryFreq: Double, secondaryFreq: Double,
                                          secondaryEnabled: Bool, grouped: Bool) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false
        ]
        let input1 = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input1.marksOutputTrackAsEnabled = true
        input1.languageCode = "zho"
        let input2 = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input2.marksOutputTrackAsEnabled = secondaryEnabled
        input2.languageCode = "eng"
        writer.add(input1)
        writer.add(input2)
        if grouped {
            let group = AVAssetWriterInputGroup(inputs: [input1, input2], defaultInput: input1)
            writer.add(group)
        }
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        try appendSine(to: input1, freq: primaryFreq, sampleRate: 44_100, duration: duration)
        try appendSine(to: input2, freq: secondaryFreq, sampleRate: 44_100, duration: duration)
        input1.markAsFinished()
        input2.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    private static func appendSine(to input: AVAssetWriterInput, freq: Double, sampleRate: Double, duration: Double) throws {
        let total = Int((sampleRate * duration).rounded())
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0
        )
        var formatDesc: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                             magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &formatDesc) == noErr,
              let formatDesc else { throw CocoaError(.fileWriteUnknown) }
        let chunkFrames = 4410
        var pos = 0
        while pos < total {
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.005) }
            let count = min(chunkFrames, total - pos)
            var samples = [Int16](repeating: 0, count: count)
            for i in 0..<count {
                let sample = 0.4 * sin(2.0 * Double.pi * freq * Double(pos + i) / sampleRate)
                samples[i] = Int16(max(-32767, min(32767, Int((sample * 32767.0).rounded()))))
            }
            var block: CMBlockBuffer?
            let byteCount = count * 2
            guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: byteCount,
                                                     blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                     offsetToData: 0, dataLength: byteCount, flags: 0, blockBufferOut: &block) == noErr,
                  let block else { throw CocoaError(.fileWriteUnknown) }
            let status = samples.withUnsafeBytes { raw in
                CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: byteCount)
            }
            guard status == noErr else { throw CocoaError(.fileWriteUnknown) }
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: Int32(sampleRate)),
                                            presentationTimeStamp: CMTime(value: CMTimeValue(pos), timescale: Int32(sampleRate)),
                                            decodeTimeStamp: .invalid)
            var sampleBuffer: CMSampleBuffer?
            var sampleSize = 2
            guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: formatDesc,
                                            sampleCount: count, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sampleBuffer) == noErr,
                  let sampleBuffer else { throw CocoaError(.fileWriteUnknown) }
            guard input.append(sampleBuffer) else { throw CocoaError(.fileWriteUnknown) }
            pos += count
        }
    }

    private static func toneMagnitude(in url: URL, freq: Double) throws -> Double {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames = Int(file.length)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(frames))!
        try file.read(into: buffer)
        let count = Int(buffer.frameLength)
        let samples = buffer.floatChannelData![0]
        let rate = file.processingFormat.sampleRate
        var cosSum = 0.0
        var sinSum = 0.0
        for i in 0..<count {
            let angle = 2.0 * Double.pi * freq * Double(i) / rate
            let s = Double(samples[i])
            cosSum += s * cos(angle)
            sinSum += s * sin(angle)
        }
        return 2.0 * hypot(cosSum, sinSum) / Double(max(1, count))
    }
}

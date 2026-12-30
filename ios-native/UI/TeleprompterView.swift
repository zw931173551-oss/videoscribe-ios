import AVFoundation
import Foundation
import SwiftUI
#if os(iOS)
import Speech
import UIKit
#endif

enum TeleprompterScrollMode: String, CaseIterable, Identifiable {
    case voiceFollow = "voice"
    case autoScroll = "auto"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .voiceFollow: return "语音跟读"
        case .autoScroll: return "匀速滚动"
        }
    }
}

@MainActor
final class TeleprompterScriptStore: ObservableObject {
    private static let scriptKey = "v10.teleprompter.script"
    private static let speedKey = "v10.teleprompter.speed"
    private static let fontKey = "v10.teleprompter.font"
    private static let mirrorKey = "v10.teleprompter.mirror"
    private static let cameraKey = "v10.teleprompter.camera"
    private static let themeKey = "v10.teleprompter.dark"
    private static let scrollModeKey = "v10.teleprompter.scrollMode"
    private static let autoSavePhotosKey = "v10.teleprompter.autoSavePhotos"

    @Published var script: String {
        didSet { UserDefaults.standard.set(script, forKey: Self.scriptKey) }
    }
    @Published var scrollMode: TeleprompterScrollMode {
        didSet { UserDefaults.standard.set(scrollMode.rawValue, forKey: Self.scrollModeKey) }
    }
    @Published var speed: Double {
        didSet { UserDefaults.standard.set(speed, forKey: Self.speedKey) }
    }
    @Published var fontSize: Double {
        didSet { UserDefaults.standard.set(fontSize, forKey: Self.fontKey) }
    }
    @Published var mirrored: Bool {
        didSet { UserDefaults.standard.set(mirrored, forKey: Self.mirrorKey) }
    }
    @Published var cameraBackdrop: Bool {
        didSet { UserDefaults.standard.set(cameraBackdrop, forKey: Self.cameraKey) }
    }
    @Published var autoSaveToPhotos: Bool {
        didSet { UserDefaults.standard.set(autoSaveToPhotos, forKey: Self.autoSavePhotosKey) }
    }
    @Published var darkTheme: Bool {
        didSet { UserDefaults.standard.set(darkTheme, forKey: Self.themeKey) }
    }
    @Published var countdownSeconds: Int = 3

    init() {
        let d = UserDefaults.standard
        self.script = d.string(forKey: Self.scriptKey) ?? ""
        if let rawMode = d.string(forKey: Self.scrollModeKey),
           let parsed = TeleprompterScrollMode(rawValue: rawMode) {
            self.scrollMode = parsed
        } else {
            self.scrollMode = .voiceFollow
        }
        let sp = d.double(forKey: Self.speedKey)
        self.speed = sp > 0 ? sp : 1.2
        let fs = d.double(forKey: Self.fontKey)
        self.fontSize = fs >= 18 ? fs : 30
        self.mirrored = d.bool(forKey: Self.mirrorKey)
        self.cameraBackdrop = d.bool(forKey: Self.cameraKey)
        if d.object(forKey: Self.autoSavePhotosKey) == nil {
            self.autoSaveToPhotos = true
        } else {
            self.autoSaveToPhotos = d.bool(forKey: Self.autoSavePhotosKey)
        }
        if d.object(forKey: Self.themeKey) == nil {
            self.darkTheme = true
        } else {
            self.darkTheme = d.bool(forKey: Self.themeKey)
        }
    }
}

enum TeleprompterScriptSegment: Identifiable, Equatable {
    case spacer(Int)
    case text(Int, String)

    var id: Int {
        switch self {
        case .spacer(let idx), .text(let idx, _):
            return idx
        }
    }

    var textContent: String? {
        if case .text(_, let content) = self { return content }
        return nil
    }

    static func build(from script: String, voiceGranularity: Bool = false) -> [TeleprompterScriptSegment] {
        let normalized = script
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var rawLines = normalized.components(separatedBy: "\n")
        while let last = rawLines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            rawLines.removeLast()
        }
        let maxChunk = voiceGranularity ? 46 : 400
        let softTarget = voiceGranularity ? 22 : 240
        let hardLimit = voiceGranularity ? 54 : 300

        var result: [TeleprompterScriptSegment] = []
        var nextIndex = 0
        for line in rawLines {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                result.append(.spacer(nextIndex))
                nextIndex += 1
            } else if line.count <= maxChunk {
                result.append(.text(nextIndex, line))
                nextIndex += 1
            } else {
                for chunk in chunkLongLine(line, softTarget: softTarget, hardLimit: hardLimit) {
                    result.append(.text(nextIndex, chunk))
                    nextIndex += 1
                }
            }
        }
        return result
    }

    private static func chunkLongLine(_ line: String, softTarget: Int, hardLimit: Int) -> [String] {
        let strongBreaks: Set<Character> = ["。", "！", "？", "；", "…", "!", "?"]
        let softBreaks: Set<Character> = ["，", ",", "、", " "]
        var chunks: [String] = []
        var current = ""
        for ch in line {
            current.append(ch)
            let count = current.count
            if (count >= softTarget && strongBreaks.contains(ch))
                || (count >= Int(Double(softTarget) * 1.4) && softBreaks.contains(ch))
                || count >= hardLimit {
                let trimmed = current.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty {
                    chunks.append(trimmed)
                }
                current = ""
            }
        }
        let tail = current.trimmingCharacters(in: .whitespaces)
        if !tail.isEmpty {
            chunks.append(tail)
        }
        return chunks
    }
}

/// Monotonic forward-window matcher that tracks spoken ASR text against script segments.
/// Advances to the next line once the speaker finishes reading the current line.
struct TeleprompterVoiceMatcher {
    private let chars: [Character]
    private let segmentForChar: [Int]
    private let textSegmentIDs: [Int]
    private let segmentEndChar: [Int: Int]
    private let segmentStartChar: [Int: Int]

    private(set) var cursor: Int = 0
    private(set) var activeSegmentID: Int = 0
    private var lastProcessedTail: String = ""

    var progress: Double {
        guard !chars.isEmpty else { return 0 }
        return min(1.0, max(0.0, Double(cursor) / Double(chars.count)))
    }

    init(script: String) {
        let segments = TeleprompterScriptSegment.build(from: script, voiceGranularity: true)
        var builtChars: [Character] = []
        var builtSegForChar: [Int] = []
        var ids: [Int] = []
        var starts: [Int: Int] = [:]
        var ends: [Int: Int] = [:]

        for seg in segments {
            guard case .text(let id, let content) = seg else { continue }
            let norm = Self.normalize(content)
            guard !norm.isEmpty else { continue }
            ids.append(id)
            starts[id] = builtChars.count
            for ch in norm {
                builtChars.append(ch)
                builtSegForChar.append(id)
            }
            ends[id] = builtChars.count
        }
        self.chars = builtChars
        self.segmentForChar = builtSegForChar
        self.textSegmentIDs = ids
        self.segmentStartChar = starts
        self.segmentEndChar = ends
        self.activeSegmentID = ids.first ?? 0
    }

    static func normalize(_ input: String) -> [Character] {
        let digitMap: [Character: Character] = [
            "零": "0", "〇": "0", "一": "1", "二": "2", "两": "2", "三": "3",
            "四": "4", "五": "5", "六": "6", "七": "7", "八": "8", "九": "9"
        ]
        return input.lowercased().compactMap { ch in
            if let mapped = digitMap[ch] {
                return mapped
            }
            if ch.isLetter || ch.isNumber {
                return ch
            }
            return nil
        }
    }

    mutating func reset() {
        cursor = 0
        activeSegmentID = textSegmentIDs.first ?? 0
        lastProcessedTail = ""
    }

    mutating func stepSegment(delta: Int) -> Int {
        guard !textSegmentIDs.isEmpty else { return 0 }
        let currentPos = textSegmentIDs.firstIndex(of: activeSegmentID) ?? 0
        let targetPos = min(textSegmentIDs.count - 1, max(0, currentPos + delta))
        let targetID = textSegmentIDs[targetPos]
        activeSegmentID = targetID
        cursor = segmentStartChar[targetID] ?? cursor
        lastProcessedTail = ""
        return targetID
    }

    mutating func syncToFraction(_ fraction: Double) -> Int {
        guard !chars.isEmpty else { return activeSegmentID }
        let clamped = min(1.0, max(0.0, fraction))
        let idx = min(chars.count - 1, max(0, Int((Double(chars.count - 1) * clamped).rounded())))
        cursor = idx
        activeSegmentID = segmentForChar[idx]
        lastProcessedTail = ""
        return activeSegmentID
    }

    /// Returns updated activeSegmentID ONLY when activeSegmentID actually advances.
    @discardableResult
    mutating func advance(recognizedText: String) -> Int? {
        let norm = Self.normalize(recognizedText)
        guard norm.count >= 2, cursor < chars.count else { return nil }

        let tailSlice = Array(norm.suffix(10))
        let tailKey = String(tailSlice)
        if tailKey == lastProcessedTail { return nil }

        let searchEnd = min(chars.count, cursor + 44)
        var bestNewCursor: Int?

        // Pass 1: exact suffix match (length 4 -> 3) closest to current cursor
        for len in stride(from: min(4, tailSlice.count), through: 3, by: -1) {
            let needle = Array(tailSlice.suffix(len))
            if let endPos = findExact(needle, in: cursor..<searchEnd) {
                bestNewCursor = endPos
                break
            }
        }

        // Pass 2: tolerant 3-of-4 match for Chinese homophones BEFORE dropping to 2-char bigrams
        if bestNewCursor == nil && tailSlice.count >= 4 {
            let lastFour = Array(tailSlice.suffix(4))
            if let endPos = findFuzzy(lastFour, minHits: 3, in: cursor..<searchEnd) {
                bestNewCursor = endPos
            }
        }

        // Pass 3: exact 2-char or 2-of-3 within tight forward window (<= 14 chars to prevent false jumps)
        if bestNewCursor == nil {
            let shortEnd = min(chars.count, cursor + 14)
            let lastTwo = Array(tailSlice.suffix(2))
            if let endPos = findExact(lastTwo, in: cursor..<shortEnd) {
                bestNewCursor = endPos
            } else if tailSlice.count >= 3 {
                let lastThree = Array(tailSlice.suffix(3))
                if let endPos = findFuzzy(lastThree, minHits: 2, in: cursor..<shortEnd) {
                    bestNewCursor = endPos
                }
            }
        }

        guard let newCursor = bestNewCursor, newCursor > cursor else { return nil }
        cursor = newCursor
        lastProcessedTail = tailKey

        // Jump to next line once we reached within 1 char of current line's end.
        let segIdx = min(chars.count - 1, max(0, cursor - 1))
        var resolvedSegID = segmentForChar[segIdx]
        if let endOfSeg = segmentEndChar[resolvedSegID], cursor >= max(1, endOfSeg - 1),
           let pos = textSegmentIDs.firstIndex(of: resolvedSegID), pos + 1 < textSegmentIDs.count {
            resolvedSegID = textSegmentIDs[pos + 1]
        }
        guard resolvedSegID != activeSegmentID else { return nil }
        activeSegmentID = resolvedSegID
        return resolvedSegID
    }

    private func findExact(_ needle: [Character], in range: Range<Int>) -> Int? {
        let n = needle.count
        guard n > 0, range.upperBound - range.lowerBound >= n else { return nil }
        for start in range.lowerBound...(range.upperBound - n) {
            var matched = true
            for i in 0..<n where chars[start + i] != needle[i] {
                matched = false
                break
            }
            if matched {
                return start + n
            }
        }
        return nil
    }

    private func findFuzzy(_ pattern: [Character], minHits: Int, in range: Range<Int>) -> Int? {
        let n = pattern.count
        guard n > 0, range.upperBound - range.lowerBound >= n else { return nil }
        for start in range.lowerBound...(range.upperBound - n) {
            var hits = 0
            for i in 0..<n where chars[start + i] == pattern[i] {
                hits += 1
            }
            if hits >= minHits {
                return start + n
            }
        }
        return nil
    }
}

#if os(iOS)
private final class SpeechRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var current: SFSpeechAudioBufferRecognitionRequest?

    func set(_ request: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock()
        current = request
        lock.unlock()
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        let req = current
        lock.unlock()
        req?.append(buffer)
    }

    func append(_ sampleBuffer: CMSampleBuffer) {
        lock.lock()
        let req = current
        lock.unlock()
        req?.appendAudioSampleBuffer(sampleBuffer)
    }
}

@MainActor
final class TeleprompterVoiceFollower: ObservableObject {
    @Published private(set) var isListening = false
    @Published private(set) var statusNotice: String?
    @Published private(set) var activeSegmentID: Int = 0
    @Published private(set) var progress: Double = 0
    @Published private(set) var fellBackToAutoScroll = false

    private var matcher = TeleprompterVoiceMatcher(script: "")
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var audioEngine: AVAudioEngine?
    private var rolloverTask: Task<Void, Never>?
    private var usesExternalAudio = false
    private var ownsAudioSession = false
    private var active = false
    private var sessionGeneration: UInt64 = 0
    private var consecutiveFailures = 0
    private let requestBox = SpeechRequestBox()

    func configure(script: String) {
        matcher = TeleprompterVoiceMatcher(script: script)
        activeSegmentID = matcher.activeSegmentID
        progress = matcher.progress
    }

    func reset(script: String) {
        matcher = TeleprompterVoiceMatcher(script: script)
        activeSegmentID = matcher.activeSegmentID
        progress = matcher.progress
        if active {
            restartRecognitionSession()
        }
    }

    func stepSegment(delta: Int) {
        activeSegmentID = matcher.stepSegment(delta: delta)
        progress = matcher.progress
        if active {
            restartRecognitionSession()
        }
    }

    func syncToFraction(_ fraction: Double, restartSession: Bool = true) {
        activeSegmentID = matcher.syncToFraction(fraction)
        progress = matcher.progress
        if active && restartSession {
            restartRecognitionSession()
        }
    }

    func start(script: String, externalAudioSource: Bool) {
        stop()
        sessionGeneration &+= 1
        let gen = sessionGeneration
        matcher = TeleprompterVoiceMatcher(script: script)
        activeSegmentID = matcher.activeSegmentID
        progress = matcher.progress
        usesExternalAudio = externalAudioSource
        fellBackToAutoScroll = false
        statusNotice = nil
        consecutiveFailures = 0
        active = true

        #if targetEnvironment(simulator)
        statusNotice = "模拟器无实时麦克风，已切换为匀速滚动"
        fellBackToAutoScroll = true
        active = false
        return
        #else
        requestPermissionsAndBegin(generation: gen)
        #endif
    }

    func triggerExternalFallback(_ message: String) {
        guard active || isListening else { return }
        fallback(message)
    }

    func switchToInternalMicIfActive(script: String) {
        guard active, usesExternalAudio else { return }
        start(script: script, externalAudioSource: false)
    }

    func stop() {
        active = false
        sessionGeneration &+= 1
        rolloverTask?.cancel()
        rolloverTask = nil
        stopRecognitionOnly()
        if let engine = audioEngine {
            if engine.isRunning {
                engine.stop()
            }
            engine.inputNode.removeTap(onBus: 0)
            audioEngine = nil
        }
        if ownsAudioSession {
            ownsAudioSession = false
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        isListening = false
    }

    nonisolated func appendExternalAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        requestBox.append(sampleBuffer)
    }

    private func requestPermissionsAndBegin(generation gen: UInt64) {
        SFSpeechRecognizer.requestAuthorization { [weak self] authStatus in
            Task { @MainActor [weak self] in
                guard let self, self.active, self.sessionGeneration == gen else { return }
                guard authStatus == .authorized else {
                    self.fallback("未授予语音识别权限，已切换为匀速滚动")
                    return
                }
                if self.usesExternalAudio {
                    self.beginRecognitionPipeline(generation: gen)
                } else {
                    AVCaptureDevice.requestAccess(for: .audio) { [weak self] micGranted in
                        Task { @MainActor [weak self] in
                            guard let self, self.active, self.sessionGeneration == gen else { return }
                            guard micGranted else {
                                self.fallback("未授予麦克风权限，已切换为匀速滚动")
                                return
                            }
                            self.beginRecognitionPipeline(generation: gen)
                        }
                    }
                }
            }
        }
    }

    private func fallback(_ message: String) {
        statusNotice = message
        fellBackToAutoScroll = true
        stop()
    }

    private func beginRecognitionPipeline(generation gen: UInt64) {
        guard active, sessionGeneration == gen else { return }
        guard let recognizer, recognizer.isAvailable else {
            fallback("当前离线语音识别不可用，已切换为匀速滚动")
            return
        }
        if !usesExternalAudio {
            let engine = AVAudioEngine()
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.record, mode: .measurement, options: .duckOthers)
                try session.setActive(true, options: .notifyOthersOnDeactivation)
                ownsAudioSession = true
                let inputNode = engine.inputNode
                let format = inputNode.outputFormat(forBus: 0)
                guard format.sampleRate > 0, format.channelCount > 0 else {
                    fallback("当前音频输入不可用，已切换为匀速滚动")
                    return
                }
                inputNode.removeTap(onBus: 0)
                let box = self.requestBox
                inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                    box.append(buffer)
                }
                engine.prepare()
                try engine.start()
                self.audioEngine = engine
            } catch {
                engine.inputNode.removeTap(onBus: 0)
                if engine.isRunning { engine.stop() }
                fallback("麦克风启动失败，已切换为匀速滚动")
                return
            }
        }
        restartRecognitionSession()
    }

    private func stopRecognitionOnly() {
        requestBox.set(nil)
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    private func restartRecognitionSession() {
        guard active, let recognizer, recognizer.isAvailable else { return }
        sessionGeneration &+= 1
        let gen = sessionGeneration
        stopRecognitionOnly()

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        recognitionRequest = request
        requestBox.set(request)

        isListening = true
        statusNotice = nil

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self, self.active, self.sessionGeneration == gen else { return }
                if let result {
                    self.consecutiveFailures = 0
                    let text = result.bestTranscription.formattedString
                    if let nextSeg = self.matcher.advance(recognizedText: text) {
                        self.activeSegmentID = nextSeg
                        self.progress = self.matcher.progress
                    }
                    if result.isFinal {
                        self.restartRecognitionSession()
                    }
                } else if let error {
                    let nsErr = error as NSError
                    // Ignore cancellation errors from superseded tasks
                    if nsErr.code == 216 || nsErr.code == 203 || nsErr.code == 1110 {
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        if self.active && self.sessionGeneration == gen {
                            self.restartRecognitionSession()
                        }
                        return
                    }
                    self.consecutiveFailures += 1
                    if self.consecutiveFailures >= 3 {
                        self.fallback("语音识别暂时不可用，已切换为匀速滚动")
                        return
                    }
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    if self.active && self.sessionGeneration == gen {
                        self.restartRecognitionSession()
                    }
                }
            }
        }

        // Proactively rotate before iOS 60-second ASR limit so long talks never stall.
        rolloverTask?.cancel()
        rolloverTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 45_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.active, self.sessionGeneration == gen else { return }
                self.restartRecognitionSession()
            }
        }
    }
}

final class TeleprompterCameraController: NSObject, ObservableObject, AVCaptureFileOutputRecordingDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    @Published var isRunning = false
    @Published var isRecording = false
    @Published var cameraNotice: String?
    @Published var audioNotice: String?
    @Published var audioStreamAvailable = false

    private let movieOutput = AVCaptureMovieFileOutput()
    private let audioDataOutput = AVCaptureAudioDataOutput()
    private let sessionQueue = DispatchQueue(label: "com.videoscribe.teleprompter.camera")
    private let audioSampleQueue = DispatchQueue(label: "com.videoscribe.teleprompter.audioSample")
    private let callbackLock = NSLock()
    private var _onAudioSampleBuffer: ((CMSampleBuffer) -> Void)?
    private var configured = false
    private var tearingDown = false
    private var recordingGeneration: UInt64 = 0
    private var isRecordingRequested = false
    private var recordingCompletion: ((Result<URL, Error>) -> Void)?

    func setAudioSampleHandler(_ handler: ((CMSampleBuffer) -> Void)?) {
        callbackLock.lock()
        _onAudioSampleBuffer = handler
        callbackLock.unlock()
    }

    func start() {
        callbackLock.lock()
        tearingDown = false
        callbackLock.unlock()

        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            requestAudioAndStart()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                if granted {
                    self.requestAudioAndStart()
                } else {
                    Task { @MainActor [weak self] in
                        self?.audioStreamAvailable = false
                        self?.cameraNotice = "未授予相机权限，已切换为纯提词模式（可在系统设置开启）。"
                    }
                }
            }
        default:
            Task { @MainActor [weak self] in
                self?.audioStreamAvailable = false
                self?.cameraNotice = "未授予相机权限，已切换为纯提词模式。"
            }
        }
    }

    private func requestAudioAndStart() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            Task { @MainActor [weak self] in self?.audioNotice = nil }
            configureAndStart(micGranted: true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Task { @MainActor [weak self] in
                    self?.audioNotice = granted ? nil : "未开启麦克风权限，本次录制将无声"
                }
                self?.configureAndStart(micGranted: granted)
            }
        default:
            Task { @MainActor [weak self] in
                self?.audioNotice = "未开启麦克风权限，本次录制将无声"
            }
            configureAndStart(micGranted: false)
        }
    }

    private func configureAndStart(micGranted: Bool) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.callbackLock.lock()
            let stopped = self.tearingDown
            self.callbackLock.unlock()
            guard !stopped else { return }

            var hasAudioInput = false
            if !self.configured {
                guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) else {
                    Task { @MainActor [weak self] in
                        self?.audioStreamAvailable = false
                        self?.cameraNotice = "当前设备或模拟器无前置摄像头，已切换为纯提词模式。"
                    }
                    return
                }
                do {
                    self.session.beginConfiguration()
                    self.session.sessionPreset = .high
                    let videoInput = try AVCaptureDeviceInput(device: camera)
                    guard self.session.canAddInput(videoInput) else {
                        self.session.commitConfiguration()
                        Task { @MainActor [weak self] in
                            self?.audioStreamAvailable = false
                            self?.cameraNotice = "前置摄像头不可用，已切换为纯提词模式。"
                        }
                        return
                    }
                    self.session.addInput(videoInput)
                    if micGranted,
                       let mic = AVCaptureDevice.default(for: .audio),
                       let audioInput = try? AVCaptureDeviceInput(device: mic),
                       self.session.canAddInput(audioInput) {
                        self.session.addInput(audioInput)
                        hasAudioInput = true
                    }
                    if self.session.canAddOutput(self.movieOutput) {
                        self.session.addOutput(self.movieOutput)
                    }
                    self.audioDataOutput.setSampleBufferDelegate(self, queue: self.audioSampleQueue)
                    if hasAudioInput && self.session.canAddOutput(self.audioDataOutput) {
                        self.session.addOutput(self.audioDataOutput)
                    }
                    if let videoConn = self.movieOutput.connection(with: .video),
                       videoConn.isVideoRotationAngleSupported(90) {
                        videoConn.videoRotationAngle = 90
                    }
                    self.session.commitConfiguration()
                    self.configured = true
                } catch {
                    self.session.commitConfiguration()
                    Task { @MainActor [weak self] in
                        self?.audioStreamAvailable = false
                        self?.cameraNotice = "相机初始化失败，已切换为纯提词模式。"
                    }
                    return
                }
            } else {
                hasAudioInput = self.session.inputs.contains { ($0 as? AVCaptureDeviceInput)?.device.hasMediaType(.audio) == true }
            }
            if !self.session.isRunning {
                self.session.startRunning()
            }
            let running = self.session.isRunning
            let audioOK = running && hasAudioInput
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.callbackLock.lock()
                let tornDown = self.tearingDown
                self.callbackLock.unlock()
                guard !tornDown else { return }
                self.isRunning = running
                self.audioStreamAvailable = audioOK
                self.cameraNotice = nil
            }
        }
    }

    nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        callbackLock.lock()
        let handler = _onAudioSampleBuffer
        callbackLock.unlock()
        handler?(sampleBuffer)
    }

    func stop() {
        callbackLock.lock()
        tearingDown = true
        recordingGeneration &+= 1
        isRecordingRequested = false
        recordingCompletion = nil
        _onAudioSampleBuffer = nil
        callbackLock.unlock()

        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.movieOutput.isRecording {
                self.movieOutput.stopRecording()
            }
            if self.session.isRunning {
                self.session.stopRunning()
            }
            Task { @MainActor [weak self] in
                self?.isRunning = false
                self?.isRecording = false
                self?.audioStreamAvailable = false
            }
        }
    }

    func toggleRecording(onFinished: @escaping (Result<URL, Error>) -> Void) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.callbackLock.lock()
            let stopped = self.tearingDown
            let requested = self.isRecordingRequested
            self.callbackLock.unlock()
            guard !stopped else { return }

            if self.movieOutput.isRecording || requested {
                self.movieOutput.stopRecording()
            } else {
                guard self.session.isRunning else { return }
                if let videoConn = self.movieOutput.connection(with: .video),
                   videoConn.isVideoRotationAngleSupported(90) {
                    videoConn.videoRotationAngle = 90
                }
                let out = FileManager.default.temporaryDirectory
                    .appendingPathComponent("提词录制-\(UUID().uuidString).mov")
                try? FileManager.default.removeItem(at: out)
                self.callbackLock.lock()
                self.recordingGeneration &+= 1
                self.recordingCompletion = onFinished
                self.isRecordingRequested = true
                self.callbackLock.unlock()
                self.movieOutput.startRecording(to: out, recordingDelegate: self)
            }
        }
    }

    nonisolated func fileOutput(
        _ output: AVCaptureFileOutput,
        didStartRecordingTo fileURL: URL,
        from connections: [AVCaptureConnection]
    ) {
        Task { @MainActor [weak self] in
            self?.isRecording = true
        }
    }

    nonisolated func fileOutput(
        _ output: AVCaptureFileOutput,
        didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection],
        error: Error?
    ) {
        callbackLock.lock()
        let cb = recordingCompletion
        let tornDown = tearingDown
        isRecordingRequested = false
        recordingCompletion = nil
        callbackLock.unlock()

        if tornDown || cb == nil {
            try? FileManager.default.removeItem(at: outputFileURL)
            Task { @MainActor [weak self] in
                self?.isRecording = false
            }
            return
        }

        Task { @MainActor [weak self] in
            self?.isRecording = false
            if let error {
                try? FileManager.default.removeItem(at: outputFileURL)
                cb?(.failure(error))
            } else {
                cb?(.success(outputFileURL))
            }
        }
    }
}

private struct TeleprompterCameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer? { layer as? AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.backgroundColor = .black
        view.previewLayer?.session = session
        view.previewLayer?.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {
        uiView.previewLayer?.session = session
    }
}
#endif

struct TeleprompterSetupView: View {
    @ObservedObject var store: TeleprompterScriptStore
    let currentTranscriptText: String?
    let recentTranscripts: [SavedTranscript]
    let onLaunchRunner: () -> Void

    @FocusState private var scriptFocused: Bool
    private let accent = Color(red: 0.0, green: 0.478, blue: 1.0)

    var body: some View {
        let isEmpty = store.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        VStack(alignment: .leading, spacing: 10) {
            scriptCard
            settingsCard
            Button {
                scriptFocused = false
                onLaunchRunner()
            } label: {
                Label(isEmpty ? "输入或粘贴台词后开始全屏提词" : "开始全屏提词", systemImage: "play.rectangle.fill")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .foregroundStyle(isEmpty ? Color(red: 0.30, green: 0.37, blue: 0.48) : .white)
                    .background(
                        isEmpty ? Color(red: 0.87, green: 0.90, blue: 0.96) : accent,
                        in: RoundedRectangle(cornerRadius: 14)
                    )
            }
            .disabled(isEmpty)
            .accessibilityIdentifier("launchTeleprompter")
        }
    }

    private var scriptCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("口播台词", systemImage: "text.bubble.fill")
                    .font(.subheadline.weight(.bold))
                Spacer()
                if let current = currentTranscriptText, !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button("载入当前文案") {
                        store.script = current
                    }
                    .font(.caption.weight(.semibold))
                }
                if !recentTranscripts.isEmpty {
                    Menu("从历史导入") {
                        ForEach(recentTranscripts.prefix(8)) { item in
                            Button(item.title) {
                                store.script = item.result.transcript
                            }
                        }
                    }
                    .font(.caption.weight(.semibold))
                }
            }

            TextEditor(text: $store.script)
                .focused($scriptFocused)
                .frame(minHeight: 100, maxHeight: 132)
                .padding(8)
                .background(Color(red: 0.96, green: 0.97, blue: 0.99), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.black.opacity(0.08), lineWidth: 1))
                .overlay(alignment: .topLeading) {
                    if store.script.isEmpty {
                        Text("在此输入或粘贴你的口播稿件，支持语音跟读跳行与前置镜头边看边录…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 16)
                            .allowsHitTesting(false)
                    }
                }

            HStack {
                let secs = ComplianceChecker.estimatedSpeakingSeconds(for: store.script)
                Text("\(store.script.count) 字 · 预计口播 \(secs) 秒")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("智能断句排版") {
                    store.script = ComplianceChecker.formatForTeleprompter(store.script)
                }
                .font(.caption.weight(.semibold))
                .disabled(store.script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                #if os(iOS)
                Button("粘贴") {
                    if let s = UIPasteboard.general.string, !s.isEmpty {
                        store.script = s
                    }
                }
                .font(.caption.weight(.semibold))
                #endif
                if scriptFocused {
                    Button("完成") { scriptFocused = false }
                        .font(.caption.weight(.semibold))
                }
            }
        }
        .padding(12)
        .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.black.opacity(0.06), lineWidth: 1))
    }

    private var settingsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("提词参数")
                .font(.subheadline.weight(.bold))

            Picker("滚动模式", selection: $store.scrollMode) {
                ForEach(TeleprompterScrollMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("teleprompterScrollModePicker")

            if store.scrollMode == .voiceFollow {
                Text("本机离线识别口播内容，读完当前行自动平滑跳至下一行，不读不滚。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("滚动速度")
                        Spacer()
                        Text(String(format: "%.1fx", store.speed)).monospacedDigit().foregroundStyle(.secondary)
                    }.font(.subheadline)
                    Slider(value: $store.speed, in: 0.5...3.0, step: 0.1)
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("字号大小")
                    Spacer()
                    Text("\(Int(store.fontSize)) pt").monospacedDigit().foregroundStyle(.secondary)
                }.font(.subheadline)
                Slider(value: $store.fontSize, in: 20...56, step: 2)
            }

            Toggle("前置镜头取景 + 边看边录", isOn: $store.cameraBackdrop)
                .font(.subheadline)
                .tint(accent)

            if store.cameraBackdrop {
                Toggle("录完自动保存到相册", isOn: $store.autoSaveToPhotos)
                    .font(.subheadline)
                    .tint(accent)
            }

            Toggle("深色高对比提词背景", isOn: $store.darkTheme)
                .font(.subheadline)
                .tint(accent)

            Toggle("水平镜像翻转（配反光板）", isOn: $store.mirrored)
                .font(.subheadline)
                .tint(accent)

            Picker("开拍倒计时", selection: $store.countdownSeconds) {
                Text("无倒计时").tag(0)
                Text("3 秒").tag(3)
                Text("5 秒").tag(5)
            }
            .pickerStyle(.segmented)
        }
        .padding(12)
        .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.black.opacity(0.06), lineWidth: 1))
    }
}

private struct SegmentYPreferenceKey: PreferenceKey {
    static var defaultValue: [Int: CGFloat] = [:]
    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct TeleprompterScriptBody: View {
    let segments: [TeleprompterScriptSegment]
    let fontSize: Double
    let textColor: Color
    let textWidth: CGFloat
    let activeSegmentID: Int?
    let trackSegmentPositions: Bool

    var body: some View {
        let paragraphSpacing = max(10, CGFloat(fontSize) * 0.42)
        let lineGap = max(8, CGFloat(fontSize) * 0.36)
        let blankGap = max(12, CGFloat(fontSize) * 0.55)

        VStack(alignment: .leading, spacing: paragraphSpacing) {
            ForEach(segments) { segment in
                switch segment {
                case .spacer:
                    Color.clear
                        .frame(height: blankGap)
                case .text(let id, let content):
                    let isPast = activeSegmentID.map { id < $0 } ?? false
                    Text(content)
                        .font(.system(size: fontSize, weight: .semibold))
                        .lineSpacing(lineGap)
                        .lineLimit(nil)
                        .foregroundStyle(textColor.opacity(isPast ? 0.42 : 1.0))
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: textWidth, alignment: .leading)
                        .background {
                            if trackSegmentPositions {
                                GeometryReader { segGeo in
                                    Color.clear.preference(
                                        key: SegmentYPreferenceKey.self,
                                        value: [id: segGeo.frame(in: .named("teleprompterScriptSpace")).minY]
                                    )
                                }
                            }
                        }
                }
            }
        }
        .padding(.horizontal, 24)
        .frame(width: textWidth + 48, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .coordinateSpace(name: "teleprompterScriptSpace")
    }
}

struct TeleprompterRunnerView: View {
    @ObservedObject var store: TeleprompterScriptStore
    var onRecordedVideo: ((URL) -> Void)?
    @Environment(\.dismiss) private var dismiss

    #if os(iOS)
    @StateObject private var camera = TeleprompterCameraController()
    @StateObject private var voiceFollower = TeleprompterVoiceFollower()
    @State private var keepAliveToken: AppKeepAlive.Token?
    #endif

    @State private var playing = false
    @State private var countdown = 0
    @State private var countdownTask: Task<Void, Never>?
    @State private var accumulatedOffset: CGFloat = 0
    @State private var voiceTargetOffset: CGFloat = 0
    @State private var suppressNextVoiceScroll = false
    @State private var playAnchorDate: Date?
    @State private var dragDeltaY: CGFloat = 0
    @State private var isDragging = false
    @State private var contentHeight: CGFloat = 0
    @State private var viewportHeight: CGFloat = 400
    @State private var segmentTopY: [Int: CGFloat] = [:]
    @State private var recordedURL: URL?
    @State private var savingVideoURL: URL?
    @State private var savedToPhotosNotice: String?
    @State private var saveNoticeIsError = false
    @State private var saveVideoTask: Task<Void, Never>?

    private var isVoiceModeActive: Bool {
        #if os(iOS)
        return store.scrollMode == .voiceFollow && !voiceFollower.fellBackToAutoScroll
        #else
        return false
        #endif
    }

    private var segments: [TeleprompterScriptSegment] {
        TeleprompterScriptSegment.build(from: store.script, voiceGranularity: isVoiceModeActive)
    }

    private var pointsPerSecond: CGFloat {
        CGFloat(store.speed * 42.0)
    }

    private func computeMaxOffset(contentHeight: CGFloat) -> CGFloat {
        guard contentHeight > 0 else { return 0 }
        let tailHold = min(contentHeight * 0.5, CGFloat(store.fontSize) * 1.25)
        return max(0, contentHeight - tailHold)
    }

    var body: some View {
        ZStack {
            backgroundLayer
            Color.clear
                .ignoresSafeArea()
                .allowsHitTesting(false)
                .accessibilityIdentifier("teleprompterRunnerRoot")
            VStack(spacing: 0) {
                topBar
                readingViewport
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay {
                        if countdown > 0 {
                            ZStack {
                                Color.black.opacity(0.45)
                                VStack(spacing: 8) {
                                    Text("\(countdown)")
                                        .font(.system(size: 86, weight: .bold, design: .rounded))
                                        .foregroundStyle(.white)
                                    Text("轻触屏幕跳过倒计时")
                                        .font(.caption)
                                        .foregroundStyle(.white.opacity(0.85))
                                }
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                togglePlayPause(at: Date())
                            }
                        }
                    }
                bottomControls
            }
        }
        .preferredColorScheme(store.darkTheme || store.cameraBackdrop ? .dark : .light)
        .onAppear {
            #if os(iOS)
            keepAliveToken = AppKeepAlive.begin(name: "VideoScribeTeleprompter")
            if store.cameraBackdrop {
                camera.setAudioSampleHandler { [weak voiceFollower] sample in
                    voiceFollower?.appendExternalAudioSampleBuffer(sample)
                }
                camera.start()
            }
            voiceFollower.configure(script: store.script)
            #endif
            startWithCountdown()
        }
        .onChange(of: store.script) { _, newScript in
            accumulatedOffset = 0
            voiceTargetOffset = 0
            dragDeltaY = 0
            isDragging = false
            playAnchorDate = playing && !isVoiceModeActive ? Date() : nil
            #if os(iOS)
            voiceFollower.reset(script: newScript)
            #endif
        }
        #if os(iOS)
        .onChange(of: voiceFollower.activeSegmentID) { _, newSegID in
            if suppressNextVoiceScroll {
                suppressNextVoiceScroll = false
                return
            }
            guard isVoiceModeActive, playing, !isDragging else { return }
            scrollToVoiceSegment(newSegID)
        }
        .onChange(of: voiceFollower.fellBackToAutoScroll) { _, fellBack in
            if fellBack && playing {
                accumulatedOffset = voiceTargetOffset
                playAnchorDate = Date()
            }
        }
        .onChange(of: camera.cameraNotice) { _, notice in
            // If front camera failed or denied while voice-following expected external audio, switch to internal mic cleanly.
            if notice != nil && store.cameraBackdrop && isVoiceModeActive {
                voiceFollower.switchToInternalMicIfActive(script: store.script)
            }
        }
        .onChange(of: camera.audioNotice) { _, notice in
            // If mic permission was denied under camera mode, fall back voice-follow to auto-scroll instead of stalling.
            if notice != nil && store.cameraBackdrop && isVoiceModeActive {
                voiceFollower.triggerExternalFallback("未授予麦克风权限，已切换为匀速滚动")
            }
        }
        #endif
        .onDisappear {
            countdownTask?.cancel()
            countdownTask = nil
            #if os(iOS)
            voiceFollower.stop()
            camera.stop()
            keepAliveToken?.end()
            keepAliveToken = nil
            #endif
        }
    }

    @ViewBuilder
    private var backgroundLayer: some View {
        #if os(iOS)
        if store.cameraBackdrop && camera.cameraNotice == nil {
            ZStack {
                TeleprompterCameraPreview(session: camera.session)
                    .ignoresSafeArea()
                LinearGradient(
                    colors: [Color.black.opacity(0.68), Color.black.opacity(0.32), Color.black.opacity(0.75)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()
            }
        } else {
            (store.darkTheme ? Color(red: 0.05, green: 0.06, blue: 0.09) : Color(red: 0.97, green: 0.97, blue: 0.98))
                .ignoresSafeArea()
        }
        #else
        (store.darkTheme ? Color.black : Color.white).ignoresSafeArea()
        #endif
    }

    private var statusBadgeText: String {
        if isVoiceModeActive {
            #if os(iOS)
            if playing && voiceFollower.isListening {
                return "语音跟读中 · \(Int(store.fontSize))pt"
            }
            #endif
            return playing ? "语音跟读 · \(Int(store.fontSize))pt" : "已暂停 · 语音跟读"
        }
        return playing ? String(format: "%.1fx · %dpt", store.speed, Int(store.fontSize)) : String(format: "已暂停 · %.1fx", store.speed)
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            Button {
                dismiss()
            } label: {
                Label("退出", systemImage: "xmark.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.black.opacity(0.45), in: Capsule())
            }
            .accessibilityIdentifier("teleprompterExitButton")

            HStack(spacing: 5) {
                #if os(iOS)
                if isVoiceModeActive && playing && voiceFollower.isListening {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 7, height: 7)
                }
                #endif
                Text(statusBadgeText)
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.black.opacity(0.48), in: Capsule())
            .accessibilityIdentifier("teleprompterSpeedBadge")

            Spacer()

            Button {
                switchScrollModeLive()
            } label: {
                Text(isVoiceModeActive ? "切匀速" : "切跟读")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.48), in: Capsule())
            }
            .accessibilityIdentifier("teleprompterModeSwitchButton")
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 4)
        .overlay(alignment: .bottom) {
            #if os(iOS)
            let bannerText = savedToPhotosNotice ?? voiceFollower.statusNotice ?? (store.cameraBackdrop ? (camera.cameraNotice ?? camera.audioNotice) : nil)
            if let bannerText {
                Text(bannerText)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(saveNoticeIsError ? .red : .yellow)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.68), in: Capsule())
                    .offset(y: 28)
            }
            #endif
        }
    }

    private var readingViewport: some View {
        GeometryReader { geo in
            let vpW = max(1, geo.size.width)
            let vpH = max(120, geo.size.height)
            let textWidth = max(80, vpW - 48)
            let guideY = vpH * 0.26
            let focusBandHeight = max(46, CGFloat(store.fontSize) * 1.65)
            let startY = guideY + CGFloat(store.fontSize) * 0.36
            let isLightMode = !store.darkTheme && !store.cameraBackdrop
            let textColor: Color = isLightMode ? .black : .white
            let guideColor: Color = isLightMode ? Color.orange.opacity(0.92) : Color.yellow.opacity(0.9)
            let isTimelinePaused = !playing || countdown > 0 || isVoiceModeActive

            TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: isTimelinePaused)) { context in
                let maxOffset = computeMaxOffset(contentHeight: contentHeight)
                let baseOffset: CGFloat = {
                    if isVoiceModeActive {
                        return voiceTargetOffset
                    }
                    guard !isTimelinePaused, let anchor = playAnchorDate else { return accumulatedOffset }
                    return accumulatedOffset + CGFloat(max(0, context.date.timeIntervalSince(anchor))) * pointsPerSecond
                }()
                let rawOffset = baseOffset - dragDeltaY
                let clampedOffset = min(maxOffset, max(0, rawOffset))
                let reachedEnd = !isVoiceModeActive && playing && countdown == 0 && !isDragging && contentHeight > 0 && maxOffset > 0 && rawOffset >= maxOffset

                Color.clear
                    .frame(width: vpW, height: vpH)
                    .overlay(alignment: .top) {
                        ZStack {
                            LinearGradient(
                                stops: [
                                    .init(color: .clear, location: 0.0),
                                    .init(color: guideColor.opacity(isLightMode ? 0.14 : 0.12), location: 0.35),
                                    .init(color: guideColor.opacity(isLightMode ? 0.14 : 0.12), location: 0.65),
                                    .init(color: .clear, location: 1.0)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .frame(height: focusBandHeight * 1.25)
                            .padding(.horizontal, 16)
                            HStack {
                                Capsule()
                                    .fill(guideColor)
                                    .frame(width: 4, height: focusBandHeight * 0.52)
                                Spacer()
                                Capsule()
                                    .fill(guideColor)
                                    .frame(width: 4, height: focusBandHeight * 0.52)
                            }
                            .padding(.horizontal, 6)
                        }
                        .frame(height: focusBandHeight)
                        .offset(y: guideY)
                        .allowsHitTesting(false)
                    }
                    .overlay(alignment: .top) {
                        Color.clear
                            .frame(width: vpW, height: vpH)
                            .overlay(alignment: .top) {
                                TeleprompterScriptBody(
                                    segments: segments,
                                    fontSize: store.fontSize,
                                    textColor: textColor,
                                    textWidth: textWidth,
                                    activeSegmentID: activeHighlightSegmentID,
                                    trackSegmentPositions: isVoiceModeActive
                                )
                                .accessibilityElement(children: .contain)
                                .accessibilityIdentifier("teleprompterScriptContent")
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newH in
                                    if newH > 0, abs(contentHeight - newH) > 0.5 {
                                        contentHeight = newH
                                    }
                                }
                                .onPreferenceChange(SegmentYPreferenceKey.self) { map in
                                    segmentTopY = map
                                }
                                .scaleEffect(x: store.mirrored ? -1 : 1, y: 1)
                                .offset(y: startY - clampedOffset)
                                .animation(isVoiceModeActive && !isDragging ? .easeOut(duration: 0.35) : nil, value: voiceTargetOffset)
                            }
                            .clipped()
                            .mask(
                                LinearGradient(
                                    stops: [
                                        .init(color: .clear, location: 0.0),
                                        .init(color: .clear, location: 0.03),
                                        .init(color: .black.opacity(0.28), location: 0.12),
                                        .init(color: .black, location: 0.23),
                                        .init(color: .black, location: 0.80),
                                        .init(color: .black.opacity(0.28), location: 0.90),
                                        .init(color: .clear, location: 0.965),
                                        .init(color: .clear, location: 1.0)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                    }
                    .clipped()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        togglePlayPause(at: Date())
                    }
                    .gesture(
                        DragGesture(minimumDistance: 6)
                            .onChanged { value in
                                isDragging = true
                                dragDeltaY = value.translation.height
                            }
                            .onEnded { value in
                                isDragging = false
                                if isVoiceModeActive {
                                    let maxOff = computeMaxOffset(contentHeight: contentHeight)
                                    voiceTargetOffset = min(maxOff, max(0, voiceTargetOffset - value.translation.height))
                                    #if os(iOS)
                                    if maxOff > 0 {
                                        suppressNextVoiceScroll = true
                                        voiceFollower.syncToFraction(Double(voiceTargetOffset / maxOff), restartSession: true)
                                    }
                                    #endif
                                } else {
                                    commitScrollProgress(now: Date(), extraDelta: -value.translation.height)
                                }
                                dragDeltaY = 0
                            }
                    )
                    .task(id: reachedEnd) {
                        if reachedEnd {
                            accumulatedOffset = maxOffset
                            playing = false
                            playAnchorDate = nil
                        }
                    }
            }
            .onAppear { viewportHeight = vpH }
            .onChange(of: geo.size.height) { _, h in viewportHeight = h }
        }
    }

    private var activeHighlightSegmentID: Int? {
        #if os(iOS)
        return isVoiceModeActive ? voiceFollower.activeSegmentID : nil
        #else
        return nil
        #endif
    }

    private var bottomControls: some View {
        VStack(spacing: 8) {
            if let recordedURL {
                HStack(spacing: 10) {
                    Text("已录好口播视频")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                    Spacer()
                    if !store.autoSaveToPhotos || saveNoticeIsError {
                        Button(saveNoticeIsError ? "重试存相册" : "存相册") {
                            saveRecordedVideoToPhotos(url: recordedURL)
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                    }
                    Button("用此视频转写/去字幕") {
                        onRecordedVideo?(recordedURL)
                    }
                    .font(.caption.weight(.bold))
                    .buttonStyle(.borderedProminent)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
            }

            HStack(spacing: 14) {
                Button {
                    resetToTop()
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .frame(width: 40, height: 40)
                }
                .accessibilityIdentifier("teleprompterResetButton")

                if isVoiceModeActive {
                    Button {
                        stepVoiceLine(-1)
                    } label: {
                        Text("上行").font(.caption.bold()).frame(width: 36, height: 36)
                    }
                    .accessibilityIdentifier("teleprompterPrevLineButton")
                } else {
                    Button {
                        adjustSpeed(-0.2)
                    } label: {
                        Text("慢").font(.caption.bold()).frame(width: 36, height: 36)
                    }
                    .accessibilityIdentifier("teleprompterSlowButton")
                }

                Button {
                    togglePlayPause(at: Date())
                } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill")
                        .font(.title3.bold())
                        .frame(width: 52, height: 44)
                        .foregroundStyle(.black)
                        .background(Color.white, in: Capsule())
                }
                .accessibilityIdentifier("teleprompterPlayPauseButton")

                if isVoiceModeActive {
                    Button {
                        stepVoiceLine(1)
                    } label: {
                        Text("下行").font(.caption.bold()).frame(width: 36, height: 36)
                    }
                    .accessibilityIdentifier("teleprompterNextLineButton")
                } else {
                    Button {
                        adjustSpeed(0.2)
                    } label: {
                        Text("快").font(.caption.bold()).frame(width: 36, height: 36)
                    }
                    .accessibilityIdentifier("teleprompterFastButton")
                }

                Button {
                    store.mirrored.toggle()
                } label: {
                    Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                        .foregroundStyle(store.mirrored ? .yellow : .white)
                        .frame(width: 40, height: 40)
                }
                .accessibilityIdentifier("teleprompterMirrorButton")

                #if os(iOS)
                if store.cameraBackdrop && camera.isRunning {
                    Button {
                        camera.toggleRecording { result in
                            switch result {
                            case .success(let url):
                                if let old = recordedURL, old != url, old != savingVideoURL {
                                    try? FileManager.default.removeItem(at: old)
                                }
                                recordedURL = url
                                if store.autoSaveToPhotos {
                                    saveRecordedVideoToPhotos(url: url)
                                } else {
                                    saveNoticeIsError = false
                                    savedToPhotosNotice = "已录制完成，可点下方存入相册"
                                }
                            case .failure(let error):
                                saveNoticeIsError = true
                                savedToPhotosNotice = "录制失败：\(error.localizedDescription)"
                            }
                        }
                    } label: {
                        Image(systemName: camera.isRecording ? "stop.circle.fill" : "record.circle")
                            .font(.title2)
                            .foregroundStyle(camera.isRecording ? .red : .white)
                            .frame(width: 42, height: 42)
                    }
                }
                #endif
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.black.opacity(0.62), in: Capsule())
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
    }

    private func saveRecordedVideoToPhotos(url: URL) {
        saveNoticeIsError = false
        savedToPhotosNotice = "正在存入相册…"
        savingVideoURL = url
        saveVideoTask = Task {
            do {
                try await PhotoLibraryVideoSaver().saveVideo(fileURL: url)
                await MainActor.run {
                    if savingVideoURL == url { savingVideoURL = nil }
                    saveNoticeIsError = false
                    savedToPhotosNotice = "已存入相册"
                }
            } catch {
                await MainActor.run {
                    if savingVideoURL == url { savingVideoURL = nil }
                    saveNoticeIsError = true
                    savedToPhotosNotice = "相册保存失败：\(error.localizedDescription)"
                }
            }
        }
    }

    private func scrollToVoiceSegment(_ segID: Int) {
        let maxOff = computeMaxOffset(contentHeight: contentHeight)
        if let targetY = segmentTopY[segID] {
            voiceTargetOffset = min(maxOff, max(0, targetY))
        } else {
            #if os(iOS)
            voiceTargetOffset = min(maxOff, max(0, maxOff * CGFloat(voiceFollower.progress)))
            #endif
        }
    }

    private func stepVoiceLine(_ delta: Int) {
        #if os(iOS)
        voiceFollower.stepSegment(delta: delta)
        scrollToVoiceSegment(voiceFollower.activeSegmentID)
        #endif
    }

    private func startVoiceOrAutoAnchor(now: Date, initialHold: TimeInterval = 0) {
        if isVoiceModeActive {
            #if os(iOS)
            let useExternal = store.cameraBackdrop && camera.cameraNotice == nil && camera.audioNotice == nil
            voiceFollower.start(script: store.script, externalAudioSource: useExternal)
            #endif
            // If voiceFollower synchronously fell back (e.g. simulator), ensure auto-scroll anchor is set.
            if !isVoiceModeActive {
                accumulatedOffset = voiceTargetOffset
                playAnchorDate = now.addingTimeInterval(initialHold)
            }
        } else {
            playAnchorDate = now.addingTimeInterval(initialHold)
        }
    }

    private func switchScrollModeLive() {
        let now = Date()
        if isVoiceModeActive {
            #if os(iOS)
            voiceFollower.stop()
            #endif
            accumulatedOffset = voiceTargetOffset
            store.scrollMode = .autoScroll
            playAnchorDate = playing ? now : nil
        } else {
            commitScrollProgress(now: now)
            voiceTargetOffset = accumulatedOffset
            store.scrollMode = .voiceFollow
            if playing {
                startVoiceOrAutoAnchor(now: now)
                #if os(iOS)
                let maxOff = computeMaxOffset(contentHeight: contentHeight)
                if isVoiceModeActive && maxOff > 0 {
                    suppressNextVoiceScroll = true
                    voiceFollower.syncToFraction(Double(voiceTargetOffset / maxOff), restartSession: false)
                }
                #endif
            }
        }
    }

    private func startWithCountdown() {
        countdownTask?.cancel()
        guard store.countdownSeconds > 0 else {
            countdown = 0
            playing = true
            startVoiceOrAutoAnchor(now: Date(), initialHold: 0.75)
            return
        }
        countdown = store.countdownSeconds
        playing = false
        playAnchorDate = nil
        countdownTask = Task {
            while countdown > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
                countdown -= 1
            }
            playing = true
            startVoiceOrAutoAnchor(now: Date())
        }
    }

    private func commitScrollProgress(now: Date, extraDelta: CGFloat = 0) {
        if playing, let anchor = playAnchorDate {
            accumulatedOffset += CGFloat(max(0, now.timeIntervalSince(anchor))) * pointsPerSecond
            playAnchorDate = now
        }
        let maxOff = computeMaxOffset(contentHeight: contentHeight)
        accumulatedOffset = min(maxOff, max(0, accumulatedOffset + extraDelta))
    }

    private func togglePlayPause(at now: Date) {
        if countdown > 0 {
            countdownTask?.cancel()
            countdown = 0
            playing = true
            startVoiceOrAutoAnchor(now: now)
            return
        }
        if playing {
            if isVoiceModeActive {
                #if os(iOS)
                voiceFollower.stop()
                #endif
            } else {
                commitScrollProgress(now: now)
            }
            playing = false
            playAnchorDate = nil
        } else {
            if isVoiceModeActive {
                playing = true
                startVoiceOrAutoAnchor(now: now)
                #if os(iOS)
                let maxOff = computeMaxOffset(contentHeight: contentHeight)
                if isVoiceModeActive && maxOff > 0 {
                    suppressNextVoiceScroll = true
                    voiceFollower.syncToFraction(Double(voiceTargetOffset / maxOff), restartSession: false)
                }
                #endif
            } else {
                let maxOff = computeMaxOffset(contentHeight: contentHeight)
                if maxOff > 0 && accumulatedOffset >= maxOff - 1 {
                    accumulatedOffset = 0
                }
                playing = true
                playAnchorDate = now
            }
        }
    }

    private func adjustSpeed(_ delta: Double) {
        let now = Date()
        commitScrollProgress(now: now)
        store.speed = min(3.0, max(0.5, (store.speed + delta * 1.0).roundedToTenths))
    }

    private func resetToTop() {
        accumulatedOffset = 0
        voiceTargetOffset = 0
        dragDeltaY = 0
        isDragging = false
        playAnchorDate = playing && !isVoiceModeActive ? Date() : nil
        #if os(iOS)
        if isVoiceModeActive {
            voiceFollower.reset(script: store.script)
        }
        #endif
    }
}

private extension Double {
    var roundedToTenths: Double {
        (self * 10.0).rounded() / 10.0
    }
}

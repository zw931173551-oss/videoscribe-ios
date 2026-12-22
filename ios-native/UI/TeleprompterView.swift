import AVFoundation
import Foundation
import SwiftUI
#if os(iOS)
import UIKit
#endif

@MainActor
final class TeleprompterScriptStore: ObservableObject {
    private static let scriptKey = "v10.teleprompter.script"
    private static let speedKey = "v10.teleprompter.speed"
    private static let fontKey = "v10.teleprompter.font"
    private static let mirrorKey = "v10.teleprompter.mirror"
    private static let cameraKey = "v10.teleprompter.camera"
    private static let themeKey = "v10.teleprompter.dark"

    @Published var script: String {
        didSet { UserDefaults.standard.set(script, forKey: Self.scriptKey) }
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
    @Published var darkTheme: Bool {
        didSet { UserDefaults.standard.set(darkTheme, forKey: Self.themeKey) }
    }
    @Published var countdownSeconds: Int = 3

    init() {
        let d = UserDefaults.standard
        self.script = d.string(forKey: Self.scriptKey) ?? ""
        let sp = d.double(forKey: Self.speedKey)
        self.speed = sp > 0 ? sp : 1.2
        let fs = d.double(forKey: Self.fontKey)
        self.fontSize = fs >= 18 ? fs : 30
        self.mirrored = d.bool(forKey: Self.mirrorKey)
        self.cameraBackdrop = d.bool(forKey: Self.cameraKey)
        if d.object(forKey: Self.themeKey) == nil {
            self.darkTheme = true
        } else {
            self.darkTheme = d.bool(forKey: Self.themeKey)
        }
    }
}

#if os(iOS)
final class TeleprompterCameraController: NSObject, ObservableObject, AVCaptureFileOutputRecordingDelegate {
    let session = AVCaptureSession()
    @Published var isRunning = false
    @Published var isRecording = false
    @Published var cameraNotice: String?
    @Published var audioNotice: String?

    private let movieOutput = AVCaptureMovieFileOutput()
    private let sessionQueue = DispatchQueue(label: "com.videoscribe.teleprompter.camera")
    private let callbackLock = NSLock()
    private var configured = false
    private var tearingDown = false
    private var isRecordingRequested = false
    private var recordingCompletion: ((Result<URL, Error>) -> Void)?
    private var activeRecordingURL: URL?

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
                        self?.cameraNotice = "未授予相机权限，已切换为纯提词模式（可在系统设置开启）。"
                    }
                }
            }
        default:
            Task { @MainActor [weak self] in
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

            if !self.configured {
                guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) else {
                    Task { @MainActor [weak self] in
                        self?.cameraNotice = "当前设备或模拟器无前置摄像头，已切换为纯提词模式。"
                    }
                    return
                }
                do {
                    self.session.beginConfiguration()
                    self.session.sessionPreset = .high
                    let videoInput = try AVCaptureDeviceInput(device: camera)
                    if self.session.canAddInput(videoInput) {
                        self.session.addInput(videoInput)
                    }
                    if micGranted,
                       let mic = AVCaptureDevice.default(for: .audio),
                       let audioInput = try? AVCaptureDeviceInput(device: mic),
                       self.session.canAddInput(audioInput) {
                        self.session.addInput(audioInput)
                    }
                    if self.session.canAddOutput(self.movieOutput) {
                        self.session.addOutput(self.movieOutput)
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
                        self?.cameraNotice = "相机初始化失败，已切换为纯提词模式。"
                    }
                    return
                }
            }
            if !self.session.isRunning {
                self.session.startRunning()
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.callbackLock.lock()
                let tornDown = self.tearingDown
                self.callbackLock.unlock()
                guard !tornDown else { return }
                self.isRunning = self.session.isRunning
                self.cameraNotice = nil
            }
        }
    }

    func stop() {
        callbackLock.lock()
        tearingDown = true
        isRecordingRequested = false
        recordingCompletion = nil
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
                self.recordingCompletion = onFinished
                self.activeRecordingURL = out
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
        activeRecordingURL = nil
        callbackLock.unlock()

        if tornDown {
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
                        Text("在此输入或粘贴你的口播稿件，支持一键断句排版与前置镜头录制提词…")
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

            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("滚动速度")
                    Spacer()
                    Text(String(format: "%.1fx", store.speed)).monospacedDigit().foregroundStyle(.secondary)
                }.font(.subheadline)
                Slider(value: $store.speed, in: 0.5...3.0, step: 0.1)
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

private enum ScriptSegment: Identifiable {
    case spacer(Int)
    case text(Int, String)

    var id: Int {
        switch self {
        case .spacer(let idx), .text(let idx, _):
            return idx
        }
    }
}

private struct TeleprompterScriptBody: View {
    let script: String
    let fontSize: Double
    let textColor: Color
    let textWidth: CGFloat

    private var segments: [ScriptSegment] {
        let normalized = script
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var rawLines = normalized.components(separatedBy: "\n")
        while let last = rawLines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            rawLines.removeLast()
        }
        var result: [ScriptSegment] = []
        var nextIndex = 0
        for line in rawLines {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                result.append(.spacer(nextIndex))
                nextIndex += 1
            } else if line.count <= 400 {
                result.append(.text(nextIndex, line))
                nextIndex += 1
            } else {
                for chunk in Self.chunkLongLine(line) {
                    result.append(.text(nextIndex, chunk))
                    nextIndex += 1
                }
            }
        }
        return result
    }

    private static func chunkLongLine(_ line: String) -> [String] {
        let breakChars: Set<Character> = ["。", "！", "？", "；", "…", "!", "?", "，", ",", " "]
        var chunks: [String] = []
        var current = ""
        for ch in line {
            current.append(ch)
            if (current.count >= 240 && breakChars.contains(ch)) || current.count >= 300 {
                chunks.append(current)
                current = ""
            }
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }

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
                case .text(_, let content):
                    Text(content)
                        .font(.system(size: fontSize, weight: .semibold))
                        .lineSpacing(lineGap)
                        .lineLimit(nil)
                        .foregroundStyle(textColor)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: textWidth, alignment: .leading)
                }
            }
        }
        .padding(.horizontal, 24)
        .frame(width: textWidth + 48, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct TeleprompterRunnerView: View {
    @ObservedObject var store: TeleprompterScriptStore
    var onRecordedVideo: ((URL) -> Void)?
    @Environment(\.dismiss) private var dismiss

    #if os(iOS)
    @StateObject private var camera = TeleprompterCameraController()
    @State private var keepAliveToken: AppKeepAlive.Token?
    #endif

    @State private var playing = false
    @State private var countdown = 0
    @State private var countdownTask: Task<Void, Never>?
    @State private var accumulatedOffset: CGFloat = 0
    @State private var playAnchorDate: Date?
    @State private var dragDeltaY: CGFloat = 0
    @State private var isDragging = false
    @State private var contentHeight: CGFloat = 0
    @State private var viewportHeight: CGFloat = 400
    @State private var recordedURL: URL?
    @State private var savedToPhotosNotice: String?
    @State private var saveNoticeIsError = false
    @State private var saveVideoTask: Task<Void, Never>?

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
                camera.start()
            }
            #endif
            startWithCountdown()
        }
        .onChange(of: store.script) { _, _ in
            accumulatedOffset = 0
            dragDeltaY = 0
            isDragging = false
            playAnchorDate = playing ? Date() : nil
        }
        .onDisappear {
            countdownTask?.cancel()
            countdownTask = nil
            saveVideoTask?.cancel()
            saveVideoTask = nil
            #if os(iOS)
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

            Text(playing ? String(format: "%.1fx · %dpt", store.speed, Int(store.fontSize)) : String(format: "已暂停 · %.1fx", store.speed))
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.black.opacity(0.48), in: Capsule())
                .accessibilityIdentifier("teleprompterSpeedBadge")

            Spacer()
            #if os(iOS)
            if let notice = camera.cameraNotice ?? camera.audioNotice, store.cameraBackdrop {
                Text(notice)
                    .font(.caption2)
                    .foregroundStyle(.yellow)
                    .lineLimit(1)
            }
            #endif
            if let savedToPhotosNotice {
                Text(savedToPhotosNotice)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(saveNoticeIsError ? .red : .green)
                    .lineLimit(2)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.6), in: Capsule())
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 6)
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
            let isPaused = !playing || countdown > 0

            TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: isPaused)) { context in
                let elapsed: CGFloat = {
                    guard !isPaused, let anchor = playAnchorDate else { return 0 }
                    return CGFloat(max(0, context.date.timeIntervalSince(anchor))) * pointsPerSecond
                }()
                let rawOffset = accumulatedOffset + elapsed - dragDeltaY
                let maxOffset = computeMaxOffset(contentHeight: contentHeight)
                let clampedOffset = min(maxOffset, max(0, rawOffset))
                let reachedEnd = playing && countdown == 0 && !isDragging && contentHeight > 0 && maxOffset > 0 && rawOffset >= maxOffset

                Color.clear
                    .frame(width: vpW, height: vpH)
                    .overlay(alignment: .top) {
                        // Soft feathered eye-line focal glow behind text + outer-margin pointers so no box edge cuts lines.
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
                                    script: store.script,
                                    fontSize: store.fontSize,
                                    textColor: textColor,
                                    textWidth: textWidth
                                )
                                .accessibilityElement(children: .contain)
                                .accessibilityIdentifier("teleprompterScriptContent")
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { newH in
                                    if newH > 0, abs(contentHeight - newH) > 0.5 {
                                        contentHeight = newH
                                    }
                                }
                                .scaleEffect(x: store.mirrored ? -1 : 1, y: 1)
                                .offset(y: startY - clampedOffset)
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
                                commitScrollProgress(now: Date(), extraDelta: -value.translation.height)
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

    private var bottomControls: some View {
        VStack(spacing: 8) {
            if let recordedURL {
                HStack(spacing: 10) {
                    Text("已录好口播视频")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                    Spacer()
                    Button("用此视频转写/去字幕") {
                        onRecordedVideo?(recordedURL)
                        dismiss()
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

                Button {
                    adjustSpeed(-0.2)
                } label: {
                    Text("慢").font(.caption.bold()).frame(width: 36, height: 36)
                }
                .accessibilityIdentifier("teleprompterSlowButton")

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

                Button {
                    adjustSpeed(0.2)
                } label: {
                    Text("快").font(.caption.bold()).frame(width: 36, height: 36)
                }
                .accessibilityIdentifier("teleprompterFastButton")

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
                                if let old = recordedURL, old != url {
                                    try? FileManager.default.removeItem(at: old)
                                }
                                recordedURL = url
                                saveNoticeIsError = false
                                savedToPhotosNotice = "正在存入相册…"
                                saveVideoTask?.cancel()
                                saveVideoTask = Task {
                                    do {
                                        try await PhotoLibraryVideoSaver().saveVideo(fileURL: url)
                                        guard !Task.isCancelled else { return }
                                        saveNoticeIsError = false
                                        savedToPhotosNotice = "已存入相册"
                                    } catch is CancellationError {
                                    } catch {
                                        guard !Task.isCancelled else { return }
                                        saveNoticeIsError = true
                                        savedToPhotosNotice = "相册保存失败：\(error.localizedDescription)"
                                    }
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

    private func startWithCountdown() {
        countdownTask?.cancel()
        guard store.countdownSeconds > 0 else {
            countdown = 0
            playing = true
            // Hold scrolling briefly while fullScreenCover transition finishes so line 1 starts inside the focus band.
            playAnchorDate = Date().addingTimeInterval(0.75)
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
            playAnchorDate = Date()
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
            playAnchorDate = now
            return
        }
        if playing {
            commitScrollProgress(now: now)
            playing = false
            playAnchorDate = nil
        } else {
            let maxOff = computeMaxOffset(contentHeight: contentHeight)
            if maxOff > 0 && accumulatedOffset >= maxOff - 1 {
                accumulatedOffset = 0
            }
            playing = true
            playAnchorDate = now
        }
    }

    private func adjustSpeed(_ delta: Double) {
        let now = Date()
        commitScrollProgress(now: now)
        store.speed = min(3.0, max(0.5, (store.speed + delta * 1.0).roundedToTenths))
    }

    private func resetToTop() {
        accumulatedOffset = 0
        dragDeltaY = 0
        isDragging = false
        playAnchorDate = playing ? Date() : nil
    }
}

private extension Double {
    var roundedToTenths: Double {
        (self * 10.0).rounded() / 10.0
    }
}

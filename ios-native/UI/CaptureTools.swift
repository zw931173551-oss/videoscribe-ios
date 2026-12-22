import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

enum CaptureFailure: LocalizedError {
    case badImage, noWords, tooLarge, frame, unusableAudio, microphone, start, storage, camera
    var errorDescription: String? {
        switch self {
        case .badImage: return "图片无法读取，请重新选择。"
        case .noWords: return "未识别到文字，可以换一张清晰的图片，或对照原图手工输入。"
        case .tooLarge: return "图片超过 64 MB，请先裁出需要识别的区域。"
        case .frame: return "这个时间点没有可读取的视频画面。"
        case .unusableAudio: return "这段录音没有可读取的声音，保留了已有文件。"
        case .microphone: return "麦克风权限未开启。可在系统设置中允许录音后重试。"
        case .start: return "录音没有开始，请检查麦克风或音频设备后重试。"
        case .storage: return "可用空间不足，请腾出空间后重试。"
        case .camera: return "相机不可用或未获授权，可从相册选择图片。"
        }
    }
}

struct OCRDocument: Codable {
    let image: Data
    let originalText: String
    var text: String
    let sourceName: String
    let frameTime: Double?

    func encodedData() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }

    func write(to url: URL) throws {
        #if os(iOS)
        try encodedData().write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try encodedData().write(to: url, options: .atomic)
        #endif
    }
    static func read(_ url: URL) throws -> Self {
        try PropertyListDecoder().decode(Self.self, from: Data(contentsOf: url, options: .mappedIfSafe))
    }
}

enum CaptureOCR {
    static let maxBytes = 64 * 1024 * 1024
    static let maxDisplayPixels = 4096
    static func preview(_ data: Data, longest: Int = 1600) throws -> CGImage {
        guard data.count <= maxBytes else { throw CaptureFailure.tooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: longest,
                kCGImageSourceShouldCache: false
              ] as CFDictionary) else { throw CaptureFailure.badImage }
        return image
    }
    static func recognize(_ data: Data) throws -> String {
        try autoreleasepool {
            guard data.count <= maxBytes else { throw CaptureFailure.tooLarge }
            let targetLongest: Int
            if let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
               let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let width = props[kCGImagePropertyPixelWidth] as? Int,
               let height = props[kCGImagePropertyPixelHeight] as? Int,
               width > 0, height > 0 {
                let pixelCount = Double(width) * Double(height)
                if pixelCount > 24_000_000.0 {
                    let scale = sqrt(20_000_000.0 / pixelCount)
                    targetLongest = min(maxDisplayPixels, max(1600, Int((Double(max(width, height)) * scale).rounded())))
                } else {
                    targetLongest = min(maxDisplayPixels, max(1, max(width, height)))
                }
            } else {
                targetLongest = maxDisplayPixels
            }
            let image = try preview(data, longest: targetLongest)
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            request.usesLanguageCorrection = true
            request.minimumTextHeight = 0
            try VNImageRequestHandler(cgImage: image).perform([request])
            let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CaptureFailure.noWords }
            return text
        }
    }
    static func frame(_ url: URL, at seconds: Double) async throws -> (data: Data, time: Double) {
        let asset = AVURLAsset(url: url)
        guard seconds.isFinite, let track = try await asset.loadTracks(withMediaType: .video).first else { throw CaptureFailure.frame }
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw CaptureFailure.frame }
        let nominalRate = Double(try await track.load(.nominalFrameRate))
        let step = nominalRate.isFinite && nominalRate > 0 ? 1 / nominalRate : 1.0 / 30
        let target = min(max(0, duration - min(step, duration)), max(0, seconds))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1920, height: 1920)
        generator.requestedTimeToleranceBefore = CMTime(seconds: step, preferredTimescale: 60000)
        generator.requestedTimeToleranceAfter = .zero
        let result = try await generator.image(at: CMTime(seconds: target, preferredTimescale: 60000))
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { throw CaptureFailure.frame }
        CGImageDestinationAddImage(destination, result.image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CaptureFailure.frame }
        return (output as Data, result.actualTime.seconds)
    }
}

// Write the recovery marker before touching the microphone. A crash between stopping
// the recorder and indexing it leaves the original CAF discoverable on the next launch.
struct CaptureInbox {
    let directory: URL
    init(directory: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("CaptureRecordings", isDirectory: true)) { self.directory = directory }
    func begin() throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(UUID().uuidString + ".caf")
        try Data().write(to: marker(url), options: .atomic)
        return url
    }
    func finish(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: marker(url).path) else { return }
        try FileManager.default.removeItem(at: marker(url))
    }
    func discard(_ url: URL) throws {
        for target in [url, marker(url)] {
            do { try FileManager.default.removeItem(at: target) }
            catch let error as CocoaError where error.code == .fileNoSuchFile {}
        }
    }
    func pruneOrphanMarkers(excluding active: Set<URL> = []) {
        let items = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let activePaths = Set(active.map { $0.standardizedFileURL.path })
        for item in items where item.pathExtension == "pending" {
            let audio = directory.appendingPathComponent(item.deletingPathExtension().lastPathComponent + ".caf")
            if !FileManager.default.fileExists(atPath: audio.path), !activePaths.contains(audio.standardizedFileURL.path) {
                try? FileManager.default.removeItem(at: item)
            }
        }
    }
    func inspect() -> [URL] {
        let markers = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return markers.filter { $0.pathExtension == "pending" }.sorted {
            (($0.modificationDate) ?? .distantPast) > (($1.modificationDate) ?? .distantPast)
        }.map { directory.appendingPathComponent($0.deletingPathExtension().lastPathComponent + ".caf") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }
    struct RecoveryEntry {
        let url: URL
        let readable: Bool
    }
    func recoveryEntries() -> [RecoveryEntry] {
        inspect().map { RecoveryEntry(url: $0, readable: Self.hasAudio($0)) }
    }
    static func hasAudio(_ url: URL) -> Bool {
        guard let audio = try? AVAudioFile(forReading: url), audio.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 1)
        else { return false }
        do { try audio.read(into: buffer, frameCount: 1); return buffer.frameLength == 1 }
        catch { return false }
    }
    private func marker(_ url: URL) -> URL { url.deletingPathExtension().appendingPathExtension("pending") }
}

private extension URL {
    var modificationDate: Date? { (try? resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate }
}


#if os(iOS)
import SwiftUI
import PhotosUI
import UIKit

@MainActor
private final class FieldRecorder: NSObject, ObservableObject, AVAudioRecorderDelegate, AVAudioPlayerDelegate {
    @Published private(set) var recordingSince: Date?
    @Published private(set) var requesting = false
    @Published private(set) var current: URL?
    @Published private(set) var playing: URL?
    @Published private(set) var drafts: [CaptureInbox.RecoveryEntry] = []
    @Published private(set) var needsMicrophoneSettings = false
    var isRecording: Bool { recordingSince != nil }
    var recovery: [URL] { drafts.map(\.url) }
    @Published var message: String?
    private let inbox = CaptureInbox()
    private var permissionID = UUID()
    private var commit: ((URL, String) throws -> Void)?
    private var isInterrupted = false
    private var pendingSessionRelease = false

    private final class RecorderResources: @unchecked Sendable {
        var recorder: AVAudioRecorder?
        var player: AVAudioPlayer?
        var observers: [NSObjectProtocol] = []
        var ownsAudioSession = false
        var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
        var disablesIdleTimer = false

        func releaseAudioSession() {
            if ownsAudioSession {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                ownsAudioSession = false
            }
        }

        func teardown() {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers.removeAll()
            recorder?.delegate = nil
            recorder?.stop()
            recorder = nil
            player?.delegate = nil
            player?.stop()
            player = nil
            releaseAudioSession()
            if disablesIdleTimer {
                disablesIdleTimer = false
                if Thread.isMainThread {
                    MainActor.assumeIsolated { UIApplication.shared.isIdleTimerDisabled = false }
                } else {
                    Task { @MainActor in UIApplication.shared.isIdleTimerDisabled = false }
                }
            }
            if backgroundTaskID != .invalid {
                let id = backgroundTaskID
                backgroundTaskID = .invalid
                if Thread.isMainThread {
                    MainActor.assumeIsolated { UIApplication.shared.endBackgroundTask(id) }
                } else {
                    Task { @MainActor in UIApplication.shared.endBackgroundTask(id) }
                }
            }
        }
    }

    private let resources = RecorderResources()

    override init() {
        super.init()
        installObservers()
    }

    deinit {
        resources.teardown()
    }

    private func installObservers() {
        let session = AVAudioSession.sharedInstance()
        let interruption = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [weak self] note in
            let typeRaw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            MainActor.assumeIsolated {
                guard let self, let typeRaw,
                      let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
                switch type {
                case .began:
                    self.isInterrupted = true
                    if self.resources.ownsAudioSession {
                        self.pendingSessionRelease = true
                    }
                    self.stopPlayback(deactivateSession: false)
                    if self.resources.recorder != nil {
                        self.stop("录音被打断，已保存可回听的部分。", deactivateSession: false)
                    }
                case .ended:
                    self.isInterrupted = false
                    _ = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
                    if self.resources.recorder == nil, self.resources.player == nil, self.pendingSessionRelease {
                        self.pendingSessionRelease = false
                        self.releaseSession()
                    }
                @unknown default:
                    break
                }
            }
        }

        let routeChange = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { [weak self] note in
            let reasonRaw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            MainActor.assumeIsolated {
                guard let self, let reasonRaw,
                      AVAudioSession.RouteChangeReason(rawValue: reasonRaw) == .oldDeviceUnavailable else { return }
                if self.resources.player != nil {
                    self.stopPlayback()
                }
            }
        }

        let reset = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isInterrupted = false
                self.pendingSessionRelease = false
                self.stop("音频服务已重启，已尝试保存录音。", deactivateSession: false)
                self.stopPlayback(deactivateSession: false)
            }
        }

        let terminate = NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.resources.recorder != nil {
                    _ = self.stop("应用即将关闭，已保存可回听的部分。", deactivateSession: false)
                }
                self.stopPlayback(deactivateSession: false)
            }
        }

        resources.observers = [interruption, routeChange, reset, terminate]
    }

    func reload() {
        if resources.recorder == nil && !requesting {
            var active = Set<URL>()
            if let current { active.insert(current) }
            inbox.pruneOrphanMarkers(excluding: active)
        }
        needsMicrophoneSettings = AVAudioSession.sharedInstance().recordPermission == .denied
        drafts = inbox.recoveryEntries()
    }

    func start(save: @escaping (URL,String) throws -> Void) async {
        guard resources.recorder == nil, !requesting else { return }
        stopPlayback()
        requesting = true
        let id = UUID(); permissionID = id
        defer { if permissionID == id { requesting = false } }
        let session = AVAudioSession.sharedInstance()
        do {
            let allowed = await withCheckedContinuation { continuation in
                session.requestRecordPermission { continuation.resume(returning: $0) }
            }
            guard permissionID == id else { return }
            needsMicrophoneSettings = !allowed
            guard allowed else { throw CaptureFailure.microphone }
            stopPlayback(deactivateSession: false)
            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let capacityValues = try? documents.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
            let capacity = capacityValues?.volumeAvailableCapacityForImportantUsage ?? capacityValues?.volumeAvailableCapacity.map(Int64.init)
            if let capacity, capacity < 20 * 1024 * 1024 { throw CaptureFailure.storage }
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
            try session.setActive(true)
            resources.ownsAudioSession = true
            isInterrupted = false
            pendingSessionRelease = false
            let url = try inbox.begin()
            do {
                let audio = try AVAudioRecorder(url: url, settings: [
                    AVFormatIDKey: Int(kAudioFormatLinearPCM), AVSampleRateKey: 16000,
                    AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
                ])
                audio.delegate = self
                guard audio.prepareToRecord(), audio.record() else { throw CaptureFailure.start }
                current = nil; message = nil
                commit = save; resources.recorder = audio; recordingSince = Date()
                setIdleTimer(disabled: true)
            } catch {
                if !CaptureInbox.hasAudio(url) { try? inbox.discard(url) }
                throw error
            }
        } catch { releaseSession(); message = error.localizedDescription; reload() }
    }

    @discardableResult func stop(_ reason: String, deactivateSession: Bool = true) -> URL? {
        permissionID = UUID(); requesting = false
        guard let audio = resources.recorder else { return nil }
        resources.recorder = nil; recordingSince = nil
        setIdleTimer(disabled: false)
        let bgTask = beginSaveBackgroundTask()
        defer { endSaveBackgroundTask(bgTask) }
        audio.delegate = nil
        audio.stop()
        if deactivateSession && !isInterrupted {
            releaseSession()
        } else if resources.ownsAudioSession {
            pendingSessionRelease = true
        }
        let source = audio.url
        let save = commit; commit = nil
        current = source
        guard let save else { return nil }
        return archive(source, save: save, reason: reason) ? source : nil
    }
    @discardableResult func archive(_ url: URL, save: (URL,String) throws -> Void, reason: String) -> Bool {
        defer { reload() }
        do {
            guard CaptureInbox.hasAudio(url) else { throw CaptureFailure.unusableAudio }
            try save(url, "现场录音")
            try inbox.finish(url)
            current = url
            message = reason
            return true
        } catch { message = "录音保存在本机，登记记录时遇到问题。\n" + error.localizedDescription; return false }
    }
    func discardDraft(_ url: URL) {
        if playing == url { stopPlayback() }
        if current == url { current = nil }
        do {
            try inbox.discard(url)
            message = "已删除未保存的录音。"
        } catch {
            message = "未能删除录音文件。\n" + error.localizedDescription
        }
        reload()
    }
    func togglePlayback(_ url: URL) {
        if playing == url { stopPlayback(); return }
        stopPlayback()
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback)
            try AVAudioSession.sharedInstance().setActive(true)
            resources.ownsAudioSession = true
            isInterrupted = false
            pendingSessionRelease = false
            let audio = try AVAudioPlayer(contentsOf: url)
            audio.delegate = self
            guard audio.play() else { throw CaptureFailure.unusableAudio }
            resources.player = audio; playing = url
        } catch { releaseSession(); message = error.localizedDescription }
    }
    func stopPlayback(deactivateSession: Bool = true) {
        if let audio = resources.player {
            audio.delegate = nil
            audio.stop()
            if deactivateSession && !isInterrupted && resources.recorder == nil {
                releaseSession()
            } else if resources.ownsAudioSession && isInterrupted {
                pendingSessionRelease = true
            }
        }
        resources.player = nil; playing = nil
    }
    private func releaseSession() {
        guard !isInterrupted else {
            if resources.ownsAudioSession { pendingSessionRelease = true }
            return
        }
        resources.releaseAudioSession()
    }
    private func setIdleTimer(disabled: Bool) {
        resources.disablesIdleTimer = disabled
        UIApplication.shared.isIdleTimerDisabled = disabled
    }
    private func beginSaveBackgroundTask() -> UIBackgroundTaskIdentifier {
        let taskID = UIApplication.shared.beginBackgroundTask(withName: "SaveFieldRecording") { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.resources.backgroundTaskID != .invalid else { return }
                let id = self.resources.backgroundTaskID
                self.resources.backgroundTaskID = .invalid
                UIApplication.shared.endBackgroundTask(id)
            }
        }
        resources.backgroundTaskID = taskID
        return taskID
    }
    private func endSaveBackgroundTask(_ id: UIBackgroundTaskIdentifier) {
        guard id != .invalid else { return }
        if resources.backgroundTaskID == id {
            resources.backgroundTaskID = .invalid
        }
        UIApplication.shared.endBackgroundTask(id)
    }
    nonisolated func audioRecorderDidFinishRecording(_ sender: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.resources.recorder === sender else { return }
            self.stop(flag ? "录音已结束，已保存可回听的音频。" : "录音意外结束，已保存可回听的部分。")
        }
    }
    nonisolated func audioRecorderEncodeErrorDidOccur(_ sender: AVAudioRecorder, error: Error?) {
        Task { @MainActor [weak self] in
            guard let self, self.resources.recorder === sender else { return }
            let _ = self.stop("写入中断，已保存可回听的部分。" + (error?.localizedDescription ?? ""))
        }
    }
    nonisolated func audioPlayerDidFinishPlaying(_ sender: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.resources.player === sender else { return }
            self.stopPlayback()
        }
    }
}

struct RecordingTool: View {
    @Binding var isRecordingActive: Bool
    let onTranscribe: (URL) -> Void
    let onSave: (URL,String) throws -> Void
    @StateObject private var capture = FieldRecorder()
    @Environment(\.scenePhase) private var scene
    @Environment(\.openURL) private var openURL
    @State private var draftToDelete: URL?

    init(isRecordingActive: Binding<Bool> = .constant(false),
         onTranscribe: @escaping (URL) -> Void,
         onSave: @escaping (URL, String) throws -> Void) {
        self._isRecordingActive = isRecordingActive
        self.onTranscribe = onTranscribe
        self.onSave = onSave
    }

    var body: some View {
        Form {
            Section {
                if let start = capture.recordingSince {
                    HStack { Label("录音中", systemImage: "mic.fill"); Spacer(); Text(start, style: .timer).monospacedDigit() }
                    Button("结束并转写") {
                        if let url = capture.stop("录音已保存。") { onTranscribe(url) }
                    }.accessibilityIdentifier("record-finish")
                    Button("结束，仅保存录音") { capture.stop("录音已保存，可在记录里回听或转写。") }
                } else {
                    Button { Task { await capture.start(save: onSave) } } label: { Label("开始录音", systemImage: "mic.circle.fill") }
                        .accessibilityIdentifier("record-start").disabled(capture.requesting)
                    if capture.requesting { ProgressView("正在准备麦克风") }
                }
            } footer: { Text("录音保存在这台设备。支持锁屏或切到后台继续录音；被来电打断或关闭应用时会自动停止并保存。") }
            if capture.message != nil || capture.needsMicrophoneSettings {
                Section {
                    if let note = capture.message { Text(note).accessibilityIdentifier("record-status") }
                    if capture.needsMicrophoneSettings {
                        Button("前往系统设置") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                    }
                }
            }
            if let url = capture.current, capture.recordingSince == nil, !capture.recovery.contains(url) {
                Section("最近录音") {
                    Button(capture.playing == url ? "停止回听" : "回听录音") { capture.togglePlayback(url) }
                        .disabled(capture.requesting || capture.isRecording)
                    Button("转写这段录音") { capture.stopPlayback(); onTranscribe(url) }
                    ShareLink(item: url) { Label("导出录音", systemImage: "square.and.arrow.up") }
                }
            }
            if !capture.recovery.isEmpty && capture.recordingSince == nil {
                Section("待恢复录音") {
                    ForEach(capture.drafts, id: \.url) { entry in
                        let url = entry.url
                        VStack(alignment: .leading, spacing: 10) {
                            if let date = url.modificationDate { Text(date, format: .dateTime.month().day().hour().minute()) }
                            else { Text("录音时间未知") }
                            if entry.readable {
                                Button(capture.playing == url ? "停止回听" : "回听") { capture.togglePlayback(url) }
                                    .buttonStyle(.borderless)
                                    .disabled(capture.requesting || capture.isRecording)
                                Button("恢复到记录") { capture.archive(url, save: onSave, reason: "录音已恢复。") }.buttonStyle(.borderless)
                            } else {
                                Text("录音文件未写完整，暂时无法回听。可以导出已有文件或删除。").font(.footnote).foregroundStyle(.secondary)
                            }
                            HStack(spacing: 16) {
                                ShareLink(item: url) { Text("导出已有文件") }.buttonStyle(.borderless)
                                Spacer()
                                Button("删除", role: .destructive) { draftToDelete = url }.buttonStyle(.borderless)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("现场录音")
        .interactiveDismissDisabled(capture.isRecording)
        .confirmationDialog(
            "删除这条待恢复录音？",
            isPresented: Binding(get: { draftToDelete != nil }, set: { if !$0 { draftToDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("确认删除", role: .destructive) {
                if let target = draftToDelete {
                    draftToDelete = nil
                    capture.discardDraft(target)
                }
            }
            Button("取消", role: .cancel) { draftToDelete = nil }
        } message: {
            Text("删除后无法恢复该录音文件。")
        }
        .onAppear { capture.reload() }
        .onDisappear {
            isRecordingActive = false
            capture.stop("离开录音页，录音已保存。")
            capture.stopPlayback()
        }
        .onChange(of: capture.isRecording || capture.requesting) { active in
            isRecordingActive = active
        }
        .onChange(of: scene) { phase in
            if phase == .background && !capture.isRecording { capture.stopPlayback() }
            if phase == .active { capture.reload() }
        }
    }
}


private struct CaptureImageFile: Transferable {
    let bytes: Data
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            let size = try received.file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= CaptureOCR.maxBytes else { throw CaptureFailure.tooLarge }
            return Self(bytes: try Data(contentsOf: received.file))
        }
    }
}

private struct CaptureCamera: UIViewControllerRepresentable {
    let captured: (Data?) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraCaptureMode = .photo
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CaptureCamera
        init(_ parent: CaptureCamera) { self.parent = parent }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.captured(nil) }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey:Any]) {
            parent.captured((info[.originalImage] as? UIImage)?.jpegData(compressionQuality: 0.95))
        }
    }
}

private struct CaptureZoom: UIViewRepresentable {
    let image: UIImage
    func makeUIView(context: Context) -> ZoomScroll {
        let scroll = ZoomScroll()
        scroll.delegate = scroll
        scroll.addSubview(scroll.picture)
        scroll.backgroundColor = .black
        scroll.update(image: image)
        return scroll
    }
    func updateUIView(_ scroll: ZoomScroll, context: Context) {
        scroll.update(image: image)
    }
    final class ZoomScroll: UIScrollView, UIScrollViewDelegate {
        let picture = UIImageView()
        private var viewport: CGSize = .zero
        private var configuredImageSize: CGSize = .zero

        func update(image: UIImage) {
            if picture.image === image { return }
            let previousSize = configuredImageSize
            let previousMinScale = minimumZoomScale
            let previousZoom = zoomScale
            let previousOffset = contentOffset
            picture.image = image
            configuredImageSize = image.size
            guard image.size.width > 0, image.size.height > 0, bounds.width > 0, bounds.height > 0 else {
                setNeedsLayout()
                return
            }
            let fit = min(bounds.width / image.size.width, bounds.height / image.size.height)
            picture.frame = CGRect(origin: .zero, size: image.size)
            contentSize = image.size
            minimumZoomScale = fit
            maximumZoomScale = max(3, fit * 6)
            if previousSize.width > 0, previousMinScale > 0 {
                let zoomFactor = previousZoom / previousMinScale
                zoomScale = min(maximumZoomScale, max(minimumZoomScale, fit * zoomFactor))
                let ratio = image.size.width / previousSize.width
                contentOffset = CGPoint(x: previousOffset.x * ratio, y: previousOffset.y * ratio)
            } else {
                zoomScale = fit
            }
            updateInsets()
        }

        private func updateInsets() {
            let horizontal = max(0, (bounds.width - picture.frame.width) / 2)
            let vertical = max(0, (bounds.height - picture.frame.height) / 2)
            contentInset = UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let size = picture.image?.size, size.width > 0, size.height > 0 else { return }
            if viewport != bounds.size && bounds.width > 0 && bounds.height > 0 {
                let hadViewport = viewport != .zero
                let relativeZoom = (hadViewport && minimumZoomScale > 0) ? (zoomScale / minimumZoomScale) : 1
                viewport = bounds.size
                configuredImageSize = size
                let fit = min(bounds.width / size.width, bounds.height / size.height)
                picture.frame = CGRect(origin: .zero, size: size)
                contentSize = size
                minimumZoomScale = fit
                maximumZoomScale = max(3, fit * 6)
                zoomScale = hadViewport ? min(maximumZoomScale, max(minimumZoomScale, fit * relativeZoom)) : fit
            }
            updateInsets()
        }
        func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }
    }
}

private struct OCRImageSection: View {
    let document: OCRDocument
    @Binding var expanded: Bool
    @State private var thumbnail: UIImage?
    @State private var large: UIImage?
    @State private var failure: String?
    var body: some View {
        Section("原图") {
            if let thumbnail {
                Button { expanded = true } label: {
                    Image(uiImage: thumbnail).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 210)
                }.accessibilityLabel("查看原图，可双指缩放")
            }
            Text(document.sourceName).font(.caption).foregroundStyle(.secondary)
            if let frame = document.frameTime {
                Text("视频时间 \(frame, format: .number.precision(.fractionLength(2))) 秒").font(.caption)
            }
            if let failure { Text(failure).foregroundStyle(.red) }
        }
        .task {
            let data = document.image
            do { let image = try await Task.detached { try CaptureOCR.preview(data) }.value; thumbnail = UIImage(cgImage: image) }
            catch { failure = error.localizedDescription }
        }
        .fullScreenCover(isPresented: $expanded, onDismiss: { large = nil }) {
            NavigationStack {
                Group {
                    if let loaded = large ?? thumbnail { CaptureZoom(image: loaded) }
                    else { ProgressView() }
                }
                .navigationTitle("原图").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { expanded = false } } }
            }.task {
                let data = document.image
                if let image = try? await Task.detached(operation: { try CaptureOCR.preview(data, longest: CaptureOCR.maxDisplayPixels) }).value {
                    guard !Task.isCancelled else { return }
                    large = UIImage(cgImage: image)
                }
            }
        }
    }
}

private func removeCorrectionFile(beside original: URL) throws {
    let sidecar = original.deletingLastPathComponent().appendingPathComponent(OCRCorrection.filename)
    do { try FileManager.default.removeItem(at: sidecar) }
    catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {}
}

struct OCRTool: View {
    let source: URL?
    let time: Double
    var sourceName: String = ""
    @Binding var draftDidFail: Bool
    let onArchive: (URL, String, OCRDocument, OCRCorrection?) throws -> URL
    let onChangeText: (URL, String) -> Void
    @Environment(\.openURL) private var openURL
    @State private var photo: PhotosPickerItem?
    @State private var camera = false
    @State private var document: OCRDocument?
    @State private var text = ""
    @State private var status: String?
    @State private var busy = false
    @State private var saving = false
    @State private var needsCameraSettings = false
    @State private var generation = UUID()
    @State private var docGeneration = UUID()
    @State private var isMounted = true
    @State private var savedText: String?
    @State private var archivedURL: URL?
    @State private var imageID = UUID()
    @State private var filePicker = false
    @State private var confirmReplacement = false
    @State private var pendingReplacement: (() -> Void)?
    @State private var debounceTask: Task<Void, Never>?
    @State private var writeQueueTask: Task<Void, Never>?
    @State private var viewingFullImage = false
    @FocusState private var editing: Bool
    private var label: String { source == nil ? "图片识字" : "视频帧识字" }
    private var hasText: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        Form {
            Section {
                if source == nil {
                    PhotosPicker(selection: $photo, matching: .images) { Label("从相册选择图片", systemImage: "photo") }
                    Button("从文件选择图片") { filePicker = true }
                    Button { Task { await openCamera() } } label: { Label("拍照识字", systemImage: "camera") }
                } else { Button(document == nil ? "识别当前帧" : "重新读取当前帧") { loadFrame() } }
            }.disabled(busy || saving)
            if busy { Section { ProgressView("正在本机识别") } }
            if let document {
                OCRImageSection(document: document, expanded: $viewingFullImage).id(imageID)
                Section("识别文字") {
                    TextEditor(text: Binding(get: { text }, set: { updateText($0, in: document) }))
                        .focused($editing).frame(minHeight: 140).accessibilityLabel("校对识别文字").disabled(busy || saving)
                    Button("复制文字") { UIPasteboard.general.string = text }.disabled(busy || saving || !hasText)
                    Button("保存到记录") { save(document) }
                        .disabled(busy || saving || !hasText || (!draftDidFail && savedText == text))
                    if document.originalText.isEmpty {
                        Button("重试识别") {
                            process { (document.image, document.sourceName, document.frameTime) }
                        }.disabled(busy || saving || hasText)
                    }
                }
            }
            if status != nil || needsCameraSettings {
                Section {
                    if let status { Text(status) }
                    if needsCameraSettings {
                        Button("前往系统设置") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                    }
                }
            }
        }
        .navigationTitle(source == nil ? "图片提文案" : "识别当前帧")
        .toolbar { ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("完成编辑") { editing = false } } }
        .alert("开始新的识别？", isPresented: $confirmReplacement) {
            if draftDidFail {
                Button("放弃未写入的校对", role: .destructive) { runPendingReplacement() }
            } else {
                Button("继续识别") { runPendingReplacement() }
            }
            Button("保留校对", role: .cancel) { pendingReplacement = nil }
        } message: {
            Text(draftDidFail ? "当前校对还未写入。可以返回复制文字，或重试保存。" : "当前校对草稿在「记录」中可继续编辑。")
        }
        .task {
            isMounted = true
            if source != nil && document == nil && !busy { loadFrame() }
        }
        .onAppear { isMounted = true }
        .onChange(of: editing) { isEditing in
            if !isEditing, let document {
                flushDraftWrite(for: document)
            }
        }
        .onDisappear {
            if viewingFullImage {
                if debounceTask != nil, let document {
                    flushDraftWrite(for: document)
                }
                return
            }
            isMounted = false
            if debounceTask != nil, let document {
                flushDraftWrite(for: document)
            }
            generation = UUID()
            busy = false
            pendingReplacement = nil
            draftDidFail = false
        }
        .onChange(of: photo) { item in
            guard let item else { return }
            photo = nil
            process {
                guard let image = try await item.loadTransferable(type: CaptureImageFile.self) else { throw CaptureFailure.badImage }
                return (image.bytes, "相册图片", nil)
            }
        }
        .sheet(isPresented: $camera) {
            CaptureCamera { bytes in
                camera = false
                guard let bytes else { return }
                process { (bytes, "拍照图片", nil) }
            }.ignoresSafeArea()
        }
        .fileImporter(isPresented: $filePicker, allowedContentTypes: [.image]) { result in
            switch result {
            case .success(let url):
                process {
                    let data = try await Task.detached {
                        let scope = url.startAccessingSecurityScopedResource()
                        defer { if scope { url.stopAccessingSecurityScopedResource() } }
                        if let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > CaptureOCR.maxBytes { throw CaptureFailure.tooLarge }
                        return try Data(contentsOf: url)
                    }.value
                    return (data,url.lastPathComponent,nil)
                }
            case .failure(let error):
                guard (error as NSError).code != NSUserCancelledError else { return }
                status = error.localizedDescription
            }
        }
    }
    @MainActor private func openCamera() async {
        needsCameraSettings = false
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else { status = CaptureFailure.camera.localizedDescription; return }
        let authStatus = AVCaptureDevice.authorizationStatus(for: .video)
        if authStatus == .denied || authStatus == .restricted {
            needsCameraSettings = (authStatus == .denied)
            status = CaptureFailure.camera.localizedDescription
            return
        }
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            needsCameraSettings = AVCaptureDevice.authorizationStatus(for: .video) == .denied
            status = CaptureFailure.camera.localizedDescription
            return
        }
        camera = true
    }
    private func loadFrame() {
        guard let source else { return }
        process {
            let frame = try await CaptureOCR.frame(source, at: time)
            return (frame.data, sourceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? source.lastPathComponent : sourceName, frame.time)
        }
    }
    private func process(_ load: @escaping () async throws -> (Data, String, Double?)) {
        if let document, text != (savedText ?? document.originalText) {
            editing = false
            pendingReplacement = {
                if !draftDidFail {
                    flushDraftWrite(for: document)
                    Task { @MainActor in
                        _ = await writeQueueTask?.value
                        if !draftDidFail {
                            startRecognition(load)
                        }
                    }
                } else {
                    startRecognition(load)
                }
            }
            confirmReplacement = true
        } else { startRecognition(load) }
    }
    private func runPendingReplacement() {
        let action = pendingReplacement
        pendingReplacement = nil
        action?()
    }

    private func startRecognition(_ load: @escaping () async throws -> (Data, String, Double?)) {
        editing = false
        debounceTask?.cancel()
        debounceTask = nil
        needsCameraSettings = false
        let id = UUID()
        generation = id; busy = true; status = nil
        Task { @MainActor in
            defer { if generation == id { busy = false } }
            do {
                let (bytes, name, frameTime) = try await load()
                let output: String
                var notice: String?
                do { output = try await Task.detached { try CaptureOCR.recognize(bytes) }.value }
                catch CaptureFailure.noWords { output = ""; notice = CaptureFailure.noWords.localizedDescription }
                guard generation == id else { return }
                docGeneration = UUID()
                document = OCRDocument(image: bytes, originalText: output, text: output, sourceName: name, frameTime: frameTime)
                text = output
                savedText = nil
                archivedURL = nil
                draftDidFail = false
                imageID = UUID()
                status = notice
            } catch { if generation == id { status = error.localizedDescription } }
        }
    }
    private func updateText(_ value: String, in original: OCRDocument) {
        guard text != value else { return }
        text = value
        debounceTask?.cancel()
        debounceTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 280_000_000)
            guard !Task.isCancelled else { return }
            debounceTask = nil
            enqueueDraftWrite(expectedText: value, original: original)
        }
    }

    private func flushDraftWrite(for original: OCRDocument) {
        debounceTask?.cancel()
        debounceTask = nil
        enqueueDraftWrite(expectedText: text, original: original)
    }

    private func enqueueDraftWrite(expectedText: String, original: OCRDocument) {
        let prev = writeQueueTask
        let docID = docGeneration
        writeQueueTask = Task { @MainActor in
            _ = await prev?.value
            guard docGeneration == docID, text == expectedText else { return }
            do {
                if expectedText == original.text {
                    if let archivedURL {
                        try await Task.detached(priority: .utility) { try removeCorrectionFile(beside: archivedURL) }.value
                        guard docGeneration == docID else { return }
                        onChangeText(archivedURL, expectedText)
                    }
                    draftDidFail = false
                    status = nil
                    return
                }
                if archivedURL == nil && original.text.isEmpty && expectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    draftDidFail = false
                    status = nil
                    return
                }
                let correction = OCRCorrection(base: original.text, text: expectedText)
                if let archivedURL {
                    try await Task.detached(priority: .utility) { try correction.write(beside: archivedURL) }.value
                    guard docGeneration == docID else { return }
                    onChangeText(archivedURL, expectedText)
                } else {
                    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".vocr")
                    defer { try? FileManager.default.removeItem(at: scratch) }
                    try await Task.detached(priority: .userInitiated) { try original.write(to: scratch) }.value
                    guard docGeneration == docID else { return }
                    archivedURL = try onArchive(scratch, label, original, correction)
                }
                draftDidFail = false
                status = "校对草稿已保存，可在「记录」继续。"
            } catch {
                guard docGeneration == docID else { return }
                if isMounted {
                    draftDidFail = true
                }
                status = "校对暂未写入，请先保留此页或复制文字，再重试保存。\n" + error.localizedDescription
            }
        }
    }

    private func save(_ original: OCRDocument) {
        debounceTask?.cancel()
        debounceTask = nil
        guard !saving else { return }
        saving = true
        let docID = docGeneration
        let prev = writeQueueTask
        let textToSave = text
        var copy = original
        copy.text = textToSave
        let task = Task { @MainActor in
            defer { saving = false }
            _ = await prev?.value
            guard docGeneration == docID else { return }
            do {
                if let archivedURL {
                    try await Task.detached(priority: .userInitiated) {
                        try copy.write(to: archivedURL)
                        try removeCorrectionFile(beside: archivedURL)
                    }.value
                    guard docGeneration == docID else { return }
                    onChangeText(archivedURL, textToSave)
                } else {
                    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".vocr")
                    defer { try? FileManager.default.removeItem(at: scratch) }
                    try await Task.detached(priority: .userInitiated) { try copy.write(to: scratch) }.value
                    guard docGeneration == docID else { return }
                    archivedURL = try onArchive(scratch, label, copy, nil)
                }
                document = copy
                savedText = textToSave
                draftDidFail = false
                status = "已保存到记录。"
            } catch {
                guard docGeneration == docID else { return }
                if isMounted { draftDidFail = true }
                status = "保存失败，校对文字仍在本页。\n" + error.localizedDescription
            }
        }
        writeQueueTask = task
    }
}

struct OCRRecordView: View {
    let url: URL
    @Binding var draftDidFail: Bool
    var onUpdate: ((String) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @FocusState private var editing: Bool
    @State private var confirmsLeaving = false
    @State private var document: OCRDocument?
    @State private var text = ""
    @State private var status: String?
    @State private var saving = false
    @State private var docGeneration = UUID()
    @State private var isMounted = true
    @State private var viewingFullImage = false
    @State private var debounceTask: Task<Void, Never>?
    @State private var writeQueueTask: Task<Void, Never>?
    private var hasText: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        Form {
            if let status {
                Section { Text(status).accessibilityIdentifier("ocrRecordStatus") }
            }
            if let document {
                OCRImageSection(document: document, expanded: $viewingFullImage)
                Section("校对文字") {
                    TextEditor(text: Binding(get: { text }, set: { updateText($0, in: document) }))
                        .focused($editing).frame(minHeight: 140).accessibilityLabel("校对已保存文字").disabled(saving)
                    Button("保存修改") { persist(document) }
                        .disabled(saving || !hasText || (text == document.text && !draftDidFail))
                    Button("复制文字") { UIPasteboard.general.string = text }
                        .disabled(saving || !hasText)
                }
                if !document.originalText.isEmpty && document.originalText != text {
                    DisclosureGroup("原始识别") { Text(document.originalText).textSelection(.enabled) }
                }
            } else if status == nil { ProgressView() }
        }.navigationTitle("识字记录")
        .navigationBarBackButtonHidden(draftDidFail)
        .toolbar {
            if draftDidFail {
                ToolbarItem(placement: .cancellationAction) { Button("返回") { confirmsLeaving = true } }
            }
            ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("完成编辑") { editing = false } }
        }
        .alert("校对尚未写入", isPresented: $confirmsLeaving) {
            Button("保留校对", role: .cancel) {}
            Button("放弃并返回", role: .destructive) {
                draftDidFail = false
                dismiss()
            }
        } message: {
            Text("请先复制文字，或重试保存。返回后会保留上次成功写入的内容。")
        }
        .onChange(of: editing) { isEditing in
            if !isEditing, let document {
                flushDraftWrite(for: document)
            }
        }
        .onAppear {
            isMounted = true
        }
        .onDisappear {
            if viewingFullImage {
                if debounceTask != nil, let document {
                    flushDraftWrite(for: document)
                }
                return
            }
            isMounted = false
            if debounceTask != nil, let document {
                flushDraftWrite(for: document)
            }
            if !confirmsLeaving {
                draftDidFail = false
            }
        }
        .task(id: url) {
            isMounted = true
            debounceTask?.cancel()
            debounceTask = nil
            docGeneration = UUID()
            document = nil
            text = ""
            status = nil
            draftDidFail = false
            do {
                let loaded = try await Task.detached { try OCRDocument.read(url) }.value
                guard !Task.isCancelled else { return }
                document = loaded
                text = loaded.text
                do {
                    if let draft = try OCRCorrection.recover(beside: url, base: loaded.text) {
                        text = draft
                        status = "已恢复未提交的校对草稿。"
                    }
                } catch { status = "校对草稿无法读取，原记录已保留。" }
            } catch { guard !Task.isCancelled else { return }; status = "记录无法读取。\n" + error.localizedDescription }
        }
    }
    private func updateText(_ value: String, in original: OCRDocument) {
        guard text != value else { return }
        text = value
        debounceTask?.cancel()
        debounceTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 280_000_000)
            guard !Task.isCancelled else { return }
            debounceTask = nil
            enqueueDraftWrite(expectedText: value, original: original)
        }
    }

    private func flushDraftWrite(for original: OCRDocument) {
        debounceTask?.cancel()
        debounceTask = nil
        enqueueDraftWrite(expectedText: text, original: original)
    }

    private func enqueueDraftWrite(expectedText: String, original: OCRDocument) {
        let prev = writeQueueTask
        let docID = docGeneration
        let targetURL = url
        writeQueueTask = Task { @MainActor in
            _ = await prev?.value
            guard docGeneration == docID, text == expectedText else { return }
            do {
                if expectedText == original.text {
                    try await Task.detached(priority: .utility) { try removeCorrectionFile(beside: targetURL) }.value
                    guard docGeneration == docID else { return }
                    onUpdate?(expectedText)
                    draftDidFail = false
                    status = nil
                } else {
                    let correction = OCRCorrection(base: original.text, text: expectedText)
                    try await Task.detached(priority: .utility) { try correction.write(beside: targetURL) }.value
                    guard docGeneration == docID else { return }
                    onUpdate?(expectedText)
                    draftDidFail = false
                    status = "校对草稿已保存在本机。"
                }
            } catch {
                guard docGeneration == docID else { return }
                if isMounted {
                    draftDidFail = true
                }
                status = "校对暂未写入，请先保留此页或复制文字，再重试保存。\n" + error.localizedDescription
            }
        }
    }

    private func persist(_ original: OCRDocument) {
        debounceTask?.cancel()
        debounceTask = nil
        guard !saving else { return }
        saving = true
        let docID = docGeneration
        let prev = writeQueueTask
        let targetURL = url
        let textToSave = text
        var copy = original
        copy.text = textToSave
        let task = Task { @MainActor in
            defer { saving = false }
            _ = await prev?.value
            guard docGeneration == docID else { return }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try copy.write(to: targetURL)
                    try removeCorrectionFile(beside: targetURL)
                }.value
                guard docGeneration == docID else { return }
                document = copy
                onUpdate?(copy.text)
                draftDidFail = false
                status = "修改已保存。"
            } catch {
                guard docGeneration == docID else { return }
                if isMounted { draftDidFail = true }
                status = "修改未保存。\n" + error.localizedDescription
            }
        }
        writeQueueTask = task
    }
}
#endif


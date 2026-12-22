import SwiftUI
import UIKit
import UserNotifications
#if DEBUG
import AVFoundation
import CryptoKit
import Darwin
#endif

@main
struct VideoScribeApp: App {
    @UIApplicationDelegateAdaptor(RenewalNotificationDelegate.self) private var notificationDelegate
    @Environment(\.scenePhase) private var scenePhase

    @State private var storageReady = false
    @State private var storageError = false
    @State private var isPreparingStorage = false

    init() {
        AppKeepAlive.installSharedIdleCoordinator()
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if storageReady {
                    VideoToolView(transcriber: SherpaSenseVoiceTranscriber(),
                                  downloader: NativePlatformDownloader(),
                                  videoSaver: PhotoLibraryVideoSaver())
                        .task {
                            #if DEBUG
                            await DeviceRegression.runIfRequested()
                            #endif
                        }
                } else if storageError {
                    VStack(spacing: 16) {
                        Text("上次备份恢复尚未完成").font(.headline)
                        Text("请确保本机有可用空间，然后重试。")
                        Button("重试恢复") {
                            storageError = false
                        }
                    }.padding()
                } else {
                    ProgressView("正在检查本机记录").task {
                        await prepareStorage()
                    }
                }
            }
            .task(id: storageReady) {
                guard storageReady else { return }
                await AutomaticRenewalReminder.shared.refresh()
            }
            .onChange(of: scenePhase) { phase in
                if phase == .active, storageReady {
                    Task { await AutomaticRenewalReminder.shared.refresh() }
                }
            }
        }
    }

    @MainActor private func prepareStorage() async {
        guard !storageReady, !isPreparingStorage else { return }
        isPreparingStorage = true
        defer { isPreparingStorage = false }
        do {
            try await Task.detached(priority: .userInitiated) {
                try LocalBackupRestore.recoverInterruptedRestore()
            }.value
            storageReady = true
            storageError = false
        } catch {
            storageError = true
        }
    }
}


private final class RenewalNotificationDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        AutomaticRenewalReminder.registerNotificationCategory(on: center)
        return true
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let request = notification.request
        let identifier = request.identifier
        guard RenewalSchedule.isRenewal(identifier) else { return [] }
        if identifier.hasPrefix(RenewalSchedule.automaticPrefix) {
            let expiration = AutomaticRenewalReminder.notificationExpiration(request.content.userInfo)
            let show = await AutomaticRenewalReminder.shared.canPresent(identifier: identifier, expiration: expiration)
            if show {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    await AutomaticRenewalReminder.shared.refresh()
                }
            }
            return show ? [.banner, .list, .sound] : []
        }
        let isManual = await MainActor.run {
            guard AutomaticRenewalReminder.shared.expiration == nil else { return false }
            NotificationCenter.default.post(name: .renewalReminderPresented, object: identifier)
            return true
        }
        return isManual ? [.banner, .list, .sound] : []
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        let request = response.notification.request
        guard response.actionIdentifier == RenewalSchedule.acknowledgeAction,
              request.content.categoryIdentifier == RenewalSchedule.category,
              RenewalSchedule.automaticIdentifiers.contains(request.identifier),
              let expiration = AutomaticRenewalReminder.notificationExpiration(request.content.userInfo) else { return }
        await AutomaticRenewalReminder.shared.acknowledge(expiration)
    }
}

extension Notification.Name {
    static let renewalReminderPresented = Notification.Name("renewalReminderPresented")
}

#if DEBUG
/// Explicit opt-in, device-only regression using the user's public test link.
/// Never logs media URLs, account data, transcript, or recognized sentences.
@MainActor
private enum DeviceRegression {
    private static var started = false

    static func runIfRequested() async {
        let mode = ProcessInfo.processInfo.environment["VIDEO_SCRIBE_DIAGNOSTIC"]
        guard (mode == "1" || mode == "existing"), !started else { return }
        started = true
        var stage = "download"
        var exitCode: Int32 = 1
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("video-scribe-regression-\(UUID().uuidString)", isDirectory: true)
        // Exit only the explicitly invoked diagnostic process, after cleaning
        // its private temp directory, so devicectl --console can complete.
        defer { exit(exitCode) }
        // Keep the opted-in, foreground diagnostic active. Restore the app's
        // previous setting before exit; normal launches are unaffected.
        let previousIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = previousIdleTimerDisabled }
        defer { if mode == "1" { try? FileManager.default.removeItem(at: directory) } }
        report("start")
        do {
            let video: URL
            var fingerprint: (bytes: Int, sha256: String)?
            if mode == "existing" {
                stage = "existingVideo"
                let documents = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                             appropriateFor: nil, create: false)
                video = documents.appendingPathComponent("DownloadedVideos/00D94F8B-9808-4793-8CDF-EFB04271CB51.mp4")
            } else {
                let xhs = ProcessInfo.processInfo.environment["VIDEO_SCRIBE_TEST_PLATFORM"] == "xhs"
                let share = xhs ? "https://xhslink.cn/o/12QoG22xZZy" : "https://v.douyin.com/2DjnuTxID58/"
                report("platform=\(xhs ? "xhs" : "douyin")")
                video = try await NativePlatformDownloader(destinationDirectory: directory)
                    .download(shareText: share)
                stage = "fingerprint"
                let handle = try FileHandle(forReadingFrom: video)
                do {
                    defer { try? handle.close() }
                    var hasher = SHA256()
                    var byteCount = 0
                    while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                        hasher.update(data: chunk)
                        byteCount += chunk.count
                    }
                    fingerprint = (byteCount, hasher.finalize().map { String(format: "%02x", $0) }.joined())
                }
            }
            stage = "duration"
            let asset = AVURLAsset(url: video)
            let seconds = CMTimeGetSeconds(try await asset.load(.duration))
            guard seconds.isFinite, seconds > 0 else {
                report("failure stage=duration")
                return
            }
            // Apple's chunks are fixed at 50 seconds. Sherpa chooses quiet
            // boundaries dynamically, so only report its maximum chunk length.
            let isApple = ProcessInfo.processInfo.environment["VIDEO_SCRIBE_ENGINE"] == "apple"
            let segmentInfo = isApple ? "plannedSegments=\(Int(ceil(seconds / 50)))" : "maxSegmentSeconds=10"
            if let fingerprint {
                report("downloaded durationSeconds=\(seconds) bytes=\(fingerprint.bytes) sha256=\(fingerprint.sha256) \(segmentInfo)")
            } else {
                report("existing durationSeconds=\(seconds) \(segmentInfo)")
            }
            stage = "transcription"
            let result = try await makeTranscriber().transcribe(fileURL: video)
            report("transcription complete characters=\(result.transcript.count) warnings=\(result.warnings.count)")
            report("end")
            exitCode = 0
        } catch {
            let details = safeErrorDetails(error)
            report("failure stage=\(stage) cancelled=\(error is CancellationError) domain=\(details.domain) code=\(details.code) reason=\(details.reason)")
        }
    }

    private static func makeTranscriber() -> any OnDeviceTranscribing {
        if ProcessInfo.processInfo.environment["VIDEO_SCRIBE_ENGINE"] == "apple" {
            return SystemSpeechTranscriber()
        }
        return SherpaSenseVoiceTranscriber()
    }

    private static func safeErrorDetails(_ error: Error) -> (domain: String, code: Int, reason: String) {
        let ns = error as NSError
        let approvedDomains = [NSURLErrorDomain, NSCocoaErrorDomain, NSOSStatusErrorDomain,
                               AVFoundationErrorDomain]
        let isDownloadError = String(reflecting: type(of: error)).hasSuffix(".LocalDownloadError")
        let domain = isDownloadError ? "LocalDownloadError" :
            (approvedDomains.contains(ns.domain) ? ns.domain : "other")
        // LocalDownloadError descriptions are application-owned fixed strings.
        // Match them to fixed codes; never emit arbitrary error descriptions.
        var reason = "other"
        if isDownloadError {
            let fixed: [String: String] = [
                "网络连接失败，请检查手机网络后重试。": "network",
                "链接跳转到了不受支持的地址，已停止处理。": "unsafeRedirect",
                "平台暂时限制请求，请稍后重试。": "rateLimited",
                "平台要求登录，无法直接取得视频。": "requiresLogin",
                "平台要求安全验证，请在原平台处理后重试。": "requiresVerification",
                "没有在公开页面找到该视频的下载地址，可能需要登录或平台已调整。可选择手机中已保存的视频。": "noMedia",
                "平台拒绝或未提供可用的视频地址；可选择手机中已保存的视频。": "mediaUnavailable",
                "视频超过 500 MB，已停止下载。": "tooLarge",
                "未识别出单条视频，请复制该视频的完整分享链接。": "noVideoID"
            ]
            reason = fixed[error.localizedDescription] ?? "other"
        }
        return (domain, ns.code, reason)
    }

    private static func report(_ message: String) {
        print("VS_DEVICE_REGRESSION \(message)")
        fflush(stdout)
    }
}
#endif

import CryptoKit
import AppKit

@main
struct PublicLinkRegression {
    @MainActor
    static func main() async {
        _ = NSApplication.shared
        let expectedHash = "3fd5d09641ddea22d689e3f5807af32f8a93d1ba7788e62056f76d91884d7a8b"
        let platform = ProcessInfo.processInfo.environment["VIDEO_SCRIBE_TEST_PLATFORM"] ?? "douyin"
        let share: String
        switch platform {
        case "xhs": share = "https://xhslink.cn/o/12QoG22xZZy"
        case "kuaishou": share = "https://v.kuaishou.com/JlzUsGd8"
        default: share = "https://v.douyin.com/2DjnuTxID58/"
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("video-scribe-public-check-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for attempt in 1...2 {
            do {
                let video = try await NativePlatformDownloader(destinationDirectory: directory)
                    .download(shareText: share)
                let asset = AVURLAsset(url: video)
                let duration = CMTimeGetSeconds(try await asset.load(.duration))
                let content = try Data(contentsOf: video, options: .mappedIfSafe)
                let digest = SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
                let known = platform == "douyin" ? String(digest == expectedHash) : "unknown"
                print("LIVE_PUBLIC_CHECK attempt=\(attempt) downloaded=true durationSeconds=\(duration) bytes=\(content.count) matchesKnownSample=\(known)")
            } catch {
                let ns = error as NSError
                let description = error.localizedDescription
                let known = [
                    "平台要求安全验证，请在原平台处理后重试。": "verificationRequired",
                    "平台要求登录，无法直接取得视频。": "loginRequired",
                    "平台暂时限制请求，请稍后重试。": "rateLimited",
                    "没有在公开页面找到该视频的下载地址，可能需要登录或平台已调整。可选择手机中已保存的视频。": "noMedia",
                    "平台拒绝或未提供可用的视频地址；可选择手机中已保存的视频。": "mediaUnavailable",
                    "网络连接失败，请检查手机网络后重试。": "network"
                ]
                let reason = known[description] ?? "other"
                print("LIVE_PUBLIC_CHECK attempt=\(attempt) downloaded=false reason=\(reason) code=\(ns.code)")
                // Do not repeat if the platform demands access, a challenge,
                // or rate limits; those are not conditions to circumvent.
                if ["verificationRequired", "loginRequired", "rateLimited"].contains(reason) { break }
            }
            fflush(stdout)
        }
    }
}

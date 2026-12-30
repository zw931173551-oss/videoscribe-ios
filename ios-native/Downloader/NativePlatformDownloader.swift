import Foundation
import AVFoundation
import WebKit
import OSLog
#if DEBUG
import Darwin
#endif
#if canImport(UIKit)
import UIKit
#endif

private let linkLog = Logger(subsystem: "com.videoscribe.private.local", category: "public-link")

/// Opt-in regression output is intentionally limited to fixed phase labels and
/// bounded aggregate counts. No URLs, page content, or account data are logged.
private func debugPublicLink(_ message: String) {
    #if DEBUG
    guard ProcessInfo.processInfo.environment["VIDEO_SCRIBE_DIAGNOSTIC"] == "1" else { return }
    print("VS_PUBLIC_LINK \(message)")
    fflush(stdout)
    #endif
}

/// Downloads a single publicly accessible video from an allowlisted platform.
/// No login, credential import, challenge solving, or external parsing service is used.
struct NativePlatformDownloader: ProgressDownloading {
    private let destinationDirectory: URL?
    init(destinationDirectory: URL? = nil) { self.destinationDirectory = destinationDirectory }

    func download(shareText: String) async throws -> URL {
        try await download(shareText: shareText, progress: { _, _ in })
    }

    func download(shareText: String, progress: @escaping @Sendable (Double?, String) -> Void) async throws -> URL {
        try await download(shareText: shareText, sessionConfiguration: nil, progress: progress)
    }

    func download(shareText: String,
                  sessionConfiguration: URLSessionConfiguration?,
                  progress: @escaping @Sendable (Double?, String) -> Void) async throws -> URL {
        try Task.checkCancellation()
        progress(nil, "正在解析分享链接")
        let share = try PublicShare.parse(shareText)
        let delegate = TransferGuard(platform: share.platform, progress: progress)
        let configuration: URLSessionConfiguration
        if let sessionConfiguration {
            configuration = sessionConfiguration
        } else {
            let ephemeral = URLSessionConfiguration.ephemeral
            ephemeral.timeoutIntervalForRequest = 35
            ephemeral.timeoutIntervalForResource = 600
            ephemeral.httpCookieAcceptPolicy = .onlyFromMainDocumentDomain
            configuration = ephemeral
        }
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: share.url)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.5", forHTTPHeaderField: "Accept")

        let data: Data
        let http: HTTPURLResponse
        do {
            (data, http) = try await delegate.fetchData(for: request, on: session)
        } catch let error as LocalDownloadError {
            throw error
        } catch {
            if Self.isCancellation(error) || Task.isCancelled {
                throw Self.cancellationError(from: error)
            }
            throw LocalDownloadError.network
        }

        guard let finalURL = http.url, share.platform.allowsPage(finalURL) else {
            throw LocalDownloadError.unsafeRedirect
        }
        try Self.checkHTTP(http.statusCode)
        guard let page = Self.decodeHTML(data, response: http) else {
            throw LocalDownloadError.unreadablePage
        }
        let lower = page.lowercased()
        if lower.contains("<title>安全验证") || lower.contains("<title>访问验证") ||
            (lower.contains("byted_acrawler") && lower.contains("__ac_nonce")) {
            debugPublicLink("initialPageVerificationRequired")
            throw LocalDownloadError.requiresVerification
        }
        guard let videoID = share.platform.videoID(finalURL) ?? share.platform.videoID(share.url) else {
            throw LocalDownloadError.noVideoID
        }
        var candidates = PageState.mediaCandidates(page: page, id: videoID, platform: share.platform)
        var usedWebFallback = false
        debugPublicLink("initialPage candidateCount=\(candidates.count)")
        if candidates.isEmpty {
            // Render the platform's own public page in an isolated web view. The
            // view does not use the user's Safari session or solve challenges.
            linkLog.notice("No candidates in initial public page; opening isolated WebKit view")
            debugPublicLink("openingIsolatedWebView")
            usedWebFallback = true
            let resolution = await PublicWebResolver.resolve(url: finalURL, id: videoID, platform: share.platform)
            try Task.checkCancellation()
            switch resolution {
            case .success(let resolved):
                candidates = resolved
            case .failure(let error):
                throw error
            }
        }
        linkLog.notice("Validated public media candidate count: \(candidates.count, privacy: .public)")
        debugPublicLink("validatedCandidates count=\(candidates.count)")
        guard !candidates.isEmpty else { throw LocalDownloadError.noMedia }

        func tryCandidateURLs(_ urls: [URL], requestUserAgent: String?, refererURL: String) async throws -> (URL?, LocalDownloadError?) {
            var transientFailure: LocalDownloadError?
            for mediaURL in urls.prefix(3) {
                try Task.checkCancellation()
                var mediaRequest = URLRequest(url: mediaURL)
                mediaRequest.setValue(requestUserAgent, forHTTPHeaderField: "User-Agent")
                mediaRequest.setValue(refererURL, forHTTPHeaderField: "Referer")
                do {
                    let (temp, http) = try await delegate.downloadFile(for: mediaRequest, on: session)
                    defer { try? FileManager.default.removeItem(at: temp) }
                    guard let url = http.url, share.platform.allowsMedia(url) else {
                        throw LocalDownloadError.unsafeRedirect
                    }
                    if (500...599).contains(http.statusCode) {
                        transientFailure = .http(http.statusCode)
                        continue
                    }
                    if [403, 404, 410].contains(http.statusCode) {
                        continue
                    }
                    try Self.checkHTTP(http.statusCode)
                    let size = (try FileManager.default.attributesOfItem(atPath: temp.path)[.size] as? NSNumber)?.int64Value ?? 0
                    guard size <= TransferGuard.maxBytes else { throw LocalDownloadError.tooLarge }
                    guard MediaResponseVerifier.isComplete(http, fileSize: size) else {
                        debugPublicLink("incompleteMediaResponse status=\(http.statusCode)")
                        continue
                    }
                    let mime = http.mimeType?.lowercased() ?? ""
                    guard !mime.contains("text") && !mime.contains("json") && !mime.contains("html") else {
                        continue
                    }
                    let header: Data
                    do {
                        let handle = try FileHandle(forReadingFrom: temp)
                        defer { try? handle.close() }
                        header = try handle.read(upToCount: 16) ?? Data()
                    }
                    // Accept ISO Base Media files (.mp4/.mov), not a web error page.
                    guard header.count >= 12, String(data: header[4..<8], encoding: .ascii) == "ftyp" else {
                        transientFailure = nil
                        continue
                    }
                    let directory: URL
                    if let destinationDirectory {
                        directory = destinationDirectory
                    } else {
                        let documents = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                                     appropriateFor: nil, create: true)
                        directory = documents.appendingPathComponent("DownloadedVideos", isDirectory: true)
                    }
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    let destination = directory.appendingPathComponent(UUID().uuidString + ".mp4")
                    try FileManager.default.moveItem(at: temp, to: destination)
                    var keepDestination = false
                    defer { if !keepDestination { try? FileManager.default.removeItem(at: destination) } }
                    try Task.checkCancellation()
                    // AVFoundation determines the container type from the local file
                    // extension; URLSession's temporary file often has a .tmp suffix.
                    let asset = AVURLAsset(url: destination)
                    let videoTracks = try? await asset.loadTracks(withMediaType: .video)
                    try Task.checkCancellation()
                    let duration = try? await asset.load(.duration)
                    try Task.checkCancellation()
                    guard let videoTracks, !videoTracks.isEmpty,
                          let duration,
                          CMTimeGetSeconds(duration).isFinite, CMTimeGetSeconds(duration) > 0 else {
                        continue
                    }
                    keepDestination = true
                    return (destination, nil)
                } catch let error as LocalDownloadError {
                    throw error
                } catch {
                    if Self.isCancellation(error) || Task.isCancelled {
                        throw Self.cancellationError(from: error)
                    }
                    if delegate.exceededLimit { throw LocalDownloadError.tooLarge }
                    if Self.isTransientNetworkError(error) {
                        transientFailure = .network
                        continue
                    }
                    let ns = error as NSError
                    if ns.domain == NSCocoaErrorDomain || ns.domain == NSPOSIXErrorDomain {
                        throw LocalDownloadError.storageFailed
                    }
                    throw LocalDownloadError.network
                }
            }
            return (nil, transientFailure)
        }

        let userAgent = request.value(forHTTPHeaderField: "User-Agent")
        let referer = finalURL.absoluteString
        let (firstURL, firstFailure) = try await tryCandidateURLs(candidates, requestUserAgent: userAgent, refererURL: referer)
        if let firstURL {
            return firstURL
        }
        if !usedWebFallback {
            linkLog.notice("Stage 1 CDN candidates failed or expired; retrying via isolated WebKit view")
            debugPublicLink("stage1FailedOpeningIsolatedWebView")
            let resolution = await PublicWebResolver.resolve(url: finalURL, id: videoID, platform: share.platform)
            try Task.checkCancellation()
            switch resolution {
            case .success(let resolved) where !resolved.isEmpty:
                let (fallbackURL, fallbackFailure) = try await tryCandidateURLs(resolved, requestUserAgent: userAgent, refererURL: referer)
                if let fallbackURL {
                    return fallbackURL
                }
                throw fallbackFailure ?? firstFailure ?? LocalDownloadError.mediaUnavailable
            case .success:
                break
            case .failure(let webError):
                switch webError {
                case .requiresVerification, .requiresLogin, .rateLimited, .noForegroundWindow:
                    throw webError
                default:
                    if let firstFailure { throw firstFailure }
                    throw webError
                }
            }
        }
        throw firstFailure ?? LocalDownloadError.mediaUnavailable
    }

    private static func checkHTTP(_ status: Int) throws {
        if status == 401 { throw LocalDownloadError.requiresLogin }
        if status == 429 { throw LocalDownloadError.rateLimited }
        guard (200...299).contains(status) else { throw LocalDownloadError.http(status) }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    private static func cancellationError(from error: Error) -> Error {
        if error is CancellationError { return error }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled {
            return Task.isCancelled ? CancellationError() : error
        }
        return CancellationError()
    }

    private static func isTransientNetworkError(_ error: Error) -> Bool {
        let ns = error as NSError
        guard ns.domain == NSURLErrorDomain else { return false }
        let nonTransient: Set<Int> = [
            NSURLErrorCancelled,
            NSURLErrorBadURL,
            NSURLErrorUnsupportedURL,
            NSURLErrorAppTransportSecurityRequiresSecureConnection,
            NSURLErrorServerCertificateHasBadDate,
            NSURLErrorServerCertificateUntrusted,
            NSURLErrorServerCertificateHasUnknownRoot,
            NSURLErrorServerCertificateNotYetValid,
            NSURLErrorClientCertificateRejected,
            NSURLErrorClientCertificateRequired
        ]
        return !nonTransient.contains(ns.code)
    }

    fileprivate static func decodeHTML(_ data: Data, response: HTTPURLResponse?) -> String? {
        guard !data.isEmpty else { return nil }
        if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
        if let charset = response?.textEncodingName {
            let cfEncoding = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            if cfEncoding != kCFStringEncodingInvalidId {
                let nsEncoding = CFStringConvertEncodingToNSStringEncoding(cfEncoding)
                if let decoded = String(data: data, encoding: String.Encoding(rawValue: nsEncoding)) {
                    return decoded
                }
            }
        }
        let headASCII = String(decoding: data.prefix(4096), as: UTF8.self).lowercased()
        let hintsGB = (response?.textEncodingName?.lowercased().contains("gb") ?? false) ||
            headASCII.contains("charset=gb") || headASCII.contains("charset=\"gb")
        let gbEncoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        ))
        if hintsGB, let gb = String(data: data, encoding: gbEncoding) {
            return gb
        }
        let lossyUTF8 = String(decoding: data, as: UTF8.self)
        let replacementCount = lossyUTF8.reduce(into: 0) { count, ch in
            if ch == "\u{FFFD}" { count += 1 }
        }
        let hintsUTF8 = (response?.textEncodingName?.lowercased().contains("utf") ?? false) ||
            headASCII.contains("charset=utf") || headASCII.contains("charset=\"utf")
        if hintsUTF8 || replacementCount <= max(2, lossyUTF8.count / 50) {
            return lossyUTF8
        }
        if let gb = String(data: data, encoding: gbEncoding) { return gb }
        if let latin1 = String(data: data, encoding: .isoLatin1) { return latin1 }
        return lossyUTF8
    }
}

/// A successful transport alone doesn't establish that a range response
/// contains the whole representation. The app never requests partial ranges.
private enum MediaResponseVerifier {
    static func isComplete(_ response: HTTPURLResponse, fileSize: Int64) -> Bool {
        guard fileSize > 0, response.statusCode == 200 || response.statusCode == 206 else { return false }
        let encoding = response.value(forHTTPHeaderField: "Content-Encoding")?.lowercased()
        guard encoding == nil || encoding == "identity" else { return false }
        if let length = response.value(forHTTPHeaderField: "Content-Length") {
            guard let expected = Int64(length.trimmingCharacters(in: .whitespacesAndNewlines)),
                  expected == fileSize else { return false }
        }
        guard response.statusCode == 206 else {
            return response.value(forHTTPHeaderField: "Content-Range") == nil
        }
        guard let range = response.value(forHTTPHeaderField: "Content-Range"),
              let regex = try? NSRegularExpression(pattern: #"^bytes\s+0-(\d+)/(\d+)$"#, options: .caseInsensitive),
              let match = regex.firstMatch(in: range, range: NSRange(range.startIndex..., in: range)),
              let endRange = Range(match.range(at: 1), in: range),
              let totalRange = Range(match.range(at: 2), in: range),
              let end = Int64(range[endRange]), let total = Int64(range[totalRange]),
              end >= 0, end < Int64.max, total == end + 1, total == fileSize else { return false }
        return true
    }
}

private enum LocalDownloadError: LocalizedError {
    case invalidShare, unsupportedPlatform, unsafeRedirect, network, storageFailed, pageTooLarge, unreadablePage
    case requiresVerification, requiresLogin, rateLimited, noVideoID, noMedia, tooLarge, mediaUnavailable
    case noForegroundWindow
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .invalidShare: return "请粘贴抖音、小红书或快手的完整 HTTPS 分享链接。"
        case .unsupportedPlatform: return "目前只支持抖音、小红书和快手的单条视频链接。"
        case .unsafeRedirect: return "链接跳转到了不受支持的地址，已停止处理。"
        case .network: return "网络连接失败，请检查手机网络后重试。"
        case .storageFailed: return "保存下载文件失败，请检查手机可用存储空间后重试。"
        case .pageTooLarge: return "平台返回的页面过大，已停止处理。"
        case .unreadablePage: return "平台返回的页面无法读取。"
        case .requiresVerification: return "平台要求安全验证，请在原平台处理后重试。"
        case .requiresLogin: return "平台要求登录，无法直接取得视频。"
        case .rateLimited: return "平台暂时限制请求，请稍后重试。"
        case .noVideoID: return "未识别出单条视频，请复制该视频的完整分享链接。"
        case .noMedia: return "没有在公开页面找到该视频的下载地址，可能需要登录或平台已调整。可选择手机中已保存的视频。"
        case .tooLarge: return "视频超过 500 MB，已停止下载。"
        case .mediaUnavailable: return "平台拒绝或未提供可用的视频地址；可选择手机中已保存的视频。"
        case .noForegroundWindow: return "请打开本应用并保持在前台，再重新下载视频。"
        case let .http(status): return "平台返回 HTTP \(status)，未取得视频。可稍后重试或选择手机中已保存的视频。"
        }
    }
}

private enum VideoPlatform {
    case douyin, xiaohongshu, kuaishou

    private var pageDomains: [String] {
        switch self {
        case .douyin: return ["douyin.com", "iesdouyin.com", "amemv.com"]
        case .xiaohongshu: return ["xiaohongshu.com", "xhslink.com", "xhslink.cn"]
        case .kuaishou: return ["kuaishou.com", "gifshow.com", "chenzhongtech.com"]
        }
    }
    private var mediaDomains: [String] {
        switch self {
        case .douyin: return pageDomains + ["douyinvod.com", "byteimg.com", "zjcdn.com", "snssdk.com", "pstatp.com", "bytecdn.cn", "bytecdntp.com", "ibytedtos.com", "ixigua.com", "bytedance.com"]
        case .xiaohongshu: return pageDomains + ["xhscdn.com", "xhscdn.net"]
        case .kuaishou: return pageDomains + ["kwaicdn.com", "kwimgs.com", "kwai.net", "ksapisrv.com"]
        }
    }
    func allowsPage(_ url: URL) -> Bool { Self.allowed(url, domains: pageDomains) }
    func allowsMedia(_ url: URL) -> Bool { Self.allowed(url, domains: mediaDomains) }
    func mediaURL(_ raw: String) -> URL? {
        guard var parts = URLComponents(string: raw) else { return nil }
        if parts.scheme?.lowercased() == "http" {
            // Some public Xiaohongshu state embeds HTTP media addresses even
            // though its CDN supports HTTPS. Only upgrade known CDN hosts;
            // never issue a cleartext request or weaken redirect validation.
            guard self == .xiaohongshu, let host = parts.host?.lowercased(),
                  !host.hasSuffix("."), parts.user == nil, parts.password == nil,
                  parts.port == nil || parts.port == 80,
                  ["xhscdn.com", "xhscdn.net"].contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return nil }
            parts.scheme = "https"
            parts.port = nil
        }
        guard let url = parts.url, allowsMedia(url) else { return nil }
        return url
    }
    private static func allowed(_ url: URL, domains: [String]) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == 443, let host = parts.host?.lowercased(),
              !host.hasSuffix(".") else { return false }
        return domains.contains { host == $0 || host.hasSuffix("." + $0) }
    }
    func videoID(_ url: URL) -> String? {
        let path = url.path
        let pattern: String
        switch self {
        case .douyin: pattern = #"/(?:video|share/video)/(\d{10,30})(?:/|$)"#
        case .xiaohongshu: pattern = #"/(?:explore|discovery/item|user/profile/[^/]+)/([a-fA-F0-9]{16,32})(?:/|$)"#
        case .kuaishou: pattern = #"/(?:short-video|fw/photo|f)/([a-zA-Z0-9_-]{6,64})(?:/|$)"#
        }
        if let regex = try? NSRegularExpression(pattern: pattern),
           let match = regex.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)),
           let range = Range(match.range(at: 1), in: path) { return String(path[range]) }
        if self == .douyin, let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            for item in components.queryItems ?? [] where item.name == "modal_id" || item.name == "aweme_id" {
                if let value = item.value, value.range(of: #"^\d{10,30}$"#, options: .regularExpression) != nil { return value }
            }
        }
        return nil
    }
}

private struct PublicShare {
    let url: URL
    let platform: VideoPlatform
    static func parse(_ text: String) throws -> PublicShare {
        guard text.utf8.count <= 8192 else { throw LocalDownloadError.invalidShare }
        let regex = try NSRegularExpression(pattern: #"https?://[A-Za-z0-9\-._~:/?#\[\]@!$&'()*+,;=%]+"#, options: .caseInsensitive)
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        var allowed: [PublicShare] = []
        var seen = Set<String>()
        for match in matches {
            guard let range = Range(match.range, in: text) else { continue }
            let cleaned = stripTrailingPunctuation(String(text[range]))
            guard var components = URLComponents(string: cleaned) else { continue }
            if components.scheme?.lowercased() == "http" {
                // Some official Xiaohongshu share text uses an HTTP short
                // link. Upgrade only the exact short-link hosts before any
                // network request; all redirects remain HTTPS allowlisted.
                guard let host = components.host?.lowercased(),
                      ["xhslink.com", "xhslink.cn"].contains(host),
                      components.user == nil, components.password == nil,
                      components.port == nil || components.port == 80 else { continue }
                components.scheme = "https"
                components.port = nil
            }
            if let scheme = components.scheme?.lowercased() { components.scheme = scheme }
            if let host = components.host?.lowercased() { components.host = host }
            if components.port == 443, components.scheme == "https" { components.port = nil }
            guard let url = components.url else { continue }
            for platform in [VideoPlatform.douyin, .xiaohongshu, .kuaishou] where platform.allowsPage(url) {
                if seen.insert(url.absoluteString).inserted {
                    allowed.append(PublicShare(url: url, platform: platform))
                }
            }
        }
        guard allowed.count == 1, let first = allowed.first else {
            if matches.isEmpty { throw LocalDownloadError.invalidShare }
            throw LocalDownloadError.unsupportedPlatform
        }
        return first
    }

    private static func stripTrailingPunctuation(_ raw: String) -> String {
        var value = raw
        let trailing: Set<Character> = [".", ",", "!", "?", ";", ":", "'", "\"", "）", "】", "》", "」", "』", "”", "’", "，", "。", "！", "？", "、"]
        while let last = value.last {
            if trailing.contains(last) {
                value.removeLast()
                continue
            }
            if last == ")" {
                let opens = value.filter { $0 == "(" }.count
                let closes = value.filter { $0 == ")" }.count
                if closes > opens {
                    value.removeLast()
                    continue
                }
            }
            if last == "]" {
                let opens = value.filter { $0 == "[" }.count
                let closes = value.filter { $0 == "]" }.count
                if closes > opens {
                    value.removeLast()
                    continue
                }
            }
            break
        }
        return value
    }
}

private final class TransferGuard: NSObject, URLSessionDataDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    static let maxBytes: Int64 = 500 * 1024 * 1024
    static let maxPageBytes = 8 * 1024 * 1024

    enum RedirectPolicy {
        case page
        case media
    }

    private final class TaskContext {
        let policy: RedirectPolicy
        let isDownload: Bool
        var blockedRedirect = false
        var exceededLimit = false
        var cancelledByCaller = false
        var response: HTTPURLResponse?
        var data = Data()
        var tempFileURL: URL?
        var fileMoveError: Error?
        var dataContinuation: CheckedContinuation<(Data, HTTPURLResponse), Error>?
        var downloadContinuation: CheckedContinuation<(URL, HTTPURLResponse), Error>?

        init(policy: RedirectPolicy, isDownload: Bool) {
            self.policy = policy
            self.isDownload = isDownload
            if !isDownload {
                self.data.reserveCapacity(64 * 1024)
            }
        }
    }

    private let platform: VideoPlatform
    private let progress: @Sendable (Double?, String) -> Void
    private let lock = NSLock()
    private var tooLarge = false
    private var contexts: [Int: TaskContext] = [:]

    var exceededLimit: Bool { lock.lock(); defer { lock.unlock() }; return tooLarge }

    init(platform: VideoPlatform, progress: @escaping @Sendable (Double?, String) -> Void = { _, _ in }) {
        self.platform = platform
        self.progress = progress
    }

    func allowsRedirect(to url: URL?, policy: RedirectPolicy) -> Bool {
        guard let url else { return false }
        switch policy {
        case .page: return platform.allowsPage(url)
        case .media: return platform.allowsMedia(url)
        }
    }

    func fetchData(for request: URLRequest, on session: URLSession) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let task = session.dataTask(with: request)
        let ctx = TaskContext(policy: .page, isDownload: false)
        setContext(ctx, for: task.taskIdentifier)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if ctx.cancelledByCaller || Task.isCancelled {
                    ctx.cancelledByCaller = true
                    lock.unlock()
                    _ = removeContext(for: task.taskIdentifier)
                    continuation.resume(throwing: CancellationError())
                    return
                }
                ctx.dataContinuation = continuation
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            self.lock.lock()
            ctx.cancelledByCaller = true
            let cont = ctx.dataContinuation
            ctx.dataContinuation = nil
            let shouldCancel = !ctx.blockedRedirect && !ctx.exceededLimit
            self.lock.unlock()
            if shouldCancel { task.cancel() }
            cont?.resume(throwing: CancellationError())
        }
    }

    func downloadFile(for request: URLRequest, on session: URLSession) async throws -> (URL, HTTPURLResponse) {
        try Task.checkCancellation()
        let task = session.downloadTask(with: request)
        let ctx = TaskContext(policy: .media, isDownload: true)
        setContext(ctx, for: task.taskIdentifier)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if ctx.cancelledByCaller || Task.isCancelled {
                    ctx.cancelledByCaller = true
                    lock.unlock()
                    _ = removeContext(for: task.taskIdentifier)
                    continuation.resume(throwing: CancellationError())
                    return
                }
                ctx.downloadContinuation = continuation
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            self.lock.lock()
            ctx.cancelledByCaller = true
            let cont = ctx.downloadContinuation
            ctx.downloadContinuation = nil
            let shouldCancel = !ctx.blockedRedirect && !ctx.exceededLimit
            self.lock.unlock()
            if shouldCancel { task.cancel() }
            cont?.resume(throwing: CancellationError())
        }
    }

    private func setContext(_ ctx: TaskContext, for id: Int) {
        lock.lock()
        contexts[id] = ctx
        lock.unlock()
    }

    private func context(for id: Int) -> TaskContext? {
        lock.lock()
        defer { lock.unlock() }
        return contexts[id]
    }

    private func removeContext(for id: Int) -> TaskContext? {
        lock.lock()
        defer { lock.unlock() }
        return contexts.removeValue(forKey: id)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        let ctx = context(for: task.taskIdentifier)
        let policy = ctx?.policy ?? .media
        guard allowsRedirect(to: request.url, policy: policy) else {
            if let ctx {
                lock.lock()
                ctx.blockedRedirect = true
                lock.unlock()
            }
            completionHandler(nil)
            task.cancel()
            return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let ctx = context(for: dataTask.taskIdentifier) {
            lock.lock()
            ctx.response = response as? HTTPURLResponse
            if response.expectedContentLength > Int64(Self.maxPageBytes) {
                ctx.exceededLimit = true
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            lock.unlock()
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let ctx = context(for: dataTask.taskIdentifier) else { return }
        lock.lock()
        if ctx.exceededLimit || ctx.blockedRedirect || ctx.cancelledByCaller {
            lock.unlock()
            return
        }
        if ctx.data.count + data.count > Self.maxPageBytes {
            ctx.exceededLimit = true
            lock.unlock()
            dataTask.cancel()
            return
        }
        ctx.data.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let ctx = context(for: downloadTask.taskIdentifier) else { return }
        lock.lock()
        let shouldAbort = ctx.exceededLimit || ctx.blockedRedirect || ctx.cancelledByCaller
        if ctx.response == nil { ctx.response = downloadTask.response as? HTTPURLResponse }
        lock.unlock()
        guard !shouldAbort else { return }

        let size = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? NSNumber)?.int64Value ?? 0
        if size > Self.maxBytes {
            lock.lock()
            ctx.exceededLimit = true
            tooLarge = true
            lock.unlock()
            return
        }
        let staged = FileManager.default.temporaryDirectory.appendingPathComponent("vs-dl-\(UUID().uuidString).tmp")
        do {
            try FileManager.default.moveItem(at: location, to: staged)
            lock.lock()
            if ctx.exceededLimit || ctx.blockedRedirect || ctx.cancelledByCaller {
                lock.unlock()
                try? FileManager.default.removeItem(at: staged)
            } else {
                ctx.tempFileURL = staged
                lock.unlock()
            }
        } catch {
            lock.lock()
            ctx.fileMoveError = error
            lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if let ctx = context(for: downloadTask.taskIdentifier) {
            lock.lock()
            let aborted = ctx.exceededLimit || ctx.blockedRedirect || ctx.cancelledByCaller
            lock.unlock()
            if aborted { return }
        }
        let fraction = totalBytesExpectedToWrite > 0 ? min(1, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)) : nil
        progress(fraction, "正在下载视频：\(totalBytesWritten / 1024) KB")
        if totalBytesWritten > Self.maxBytes || totalBytesExpectedToWrite > Self.maxBytes {
            if let ctx = context(for: downloadTask.taskIdentifier) {
                lock.lock()
                ctx.exceededLimit = true
                lock.unlock()
            }
            lock.lock()
            tooLarge = true
            lock.unlock()
            downloadTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let ctx = removeContext(for: task.taskIdentifier) else { return }
        lock.lock()
        let blockedRedirect = ctx.blockedRedirect
        let exceededLimit = ctx.exceededLimit
        let cancelledByCaller = ctx.cancelledByCaller
        let isDownload = ctx.isDownload
        let response = ctx.response ?? (task.response as? HTTPURLResponse)
        let data = ctx.data
        let tempFileURL = ctx.tempFileURL
        let fileMoveError = ctx.fileMoveError
        let dataCont = ctx.dataContinuation
        let downloadCont = ctx.downloadContinuation
        ctx.dataContinuation = nil
        ctx.downloadContinuation = nil
        ctx.tempFileURL = nil
        lock.unlock()

        func cleanupTemp() {
            if let tempFileURL { try? FileManager.default.removeItem(at: tempFileURL) }
        }

        if blockedRedirect {
            cleanupTemp()
            dataCont?.resume(throwing: LocalDownloadError.unsafeRedirect)
            downloadCont?.resume(throwing: LocalDownloadError.unsafeRedirect)
            return
        }
        if exceededLimit {
            cleanupTemp()
            let limitError: LocalDownloadError = isDownload ? .tooLarge : .pageTooLarge
            dataCont?.resume(throwing: limitError)
            downloadCont?.resume(throwing: limitError)
            return
        }
        if cancelledByCaller {
            cleanupTemp()
            dataCont?.resume(throwing: CancellationError())
            downloadCont?.resume(throwing: CancellationError())
            return
        }
        if let error {
            cleanupTemp()
            dataCont?.resume(throwing: error)
            downloadCont?.resume(throwing: error)
            return
        }
        if let fileMoveError {
            cleanupTemp()
            downloadCont?.resume(throwing: fileMoveError)
            return
        }
        guard let http = response else {
            cleanupTemp()
            dataCont?.resume(throwing: LocalDownloadError.network)
            downloadCont?.resume(throwing: LocalDownloadError.network)
            return
        }
        if isDownload {
            guard let tempFileURL else {
                downloadCont?.resume(throwing: LocalDownloadError.network)
                return
            }
            downloadCont?.resume(returning: (tempFileURL, http))
        } else {
            dataCont?.resume(returning: (data, http))
        }
    }
}

private enum ForegroundWindowPolicy {
    static func firstActiveKeyIndex(_ candidates: [(active: Bool, key: Bool)]) -> Int? {
        candidates.firstIndex { $0.active && $0.key }
    }
}

@MainActor
private final class WebViewAttachment {
    private weak var view: WKWebView?
    init(view: WKWebView) { self.view = view }
    func detach() {
        view?.removeFromSuperview()
        view = nil
    }
}

/// The website runs normally in an ephemeral web view. Only responses that the
/// page itself already requests are observed; this code does not construct API
/// requests, read Safari cookies, log in, or answer verification challenges.
@MainActor
private final class PublicWebResolver: NSObject, WKNavigationDelegate, WKScriptMessageHandler, WKUIDelegate {
    private final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func markCancelled() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
        func check() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled || Task.isCancelled
        }
    }

    private let platform: VideoPlatform
    private let expectedID: String
    private let startingURL: URL
    private var webView: WKWebView?
    private var completion: CheckedContinuation<Result<[URL], LocalDownloadError>, Never>?
    private var deadlineTask: Task<Void, Never>?
    private var attachment: WebViewAttachment?
    private let cancellationFlag = CancellationFlag()
    #if canImport(UIKit)
    private var foregroundObserver: NSObjectProtocol?
    #endif

    private init(url: URL, id: String, platform: VideoPlatform) {
        self.startingURL = url
        self.expectedID = id
        self.platform = platform
    }

    static func resolve(url: URL, id: String, platform: VideoPlatform) async -> Result<[URL], LocalDownloadError> {
        let resolver = PublicWebResolver(url: url, id: id, platform: platform)
        return await resolver.run()
    }

    private nonisolated func markCancelled() {
        cancellationFlag.markCancelled()
    }

    private nonisolated func checkCancelled() -> Bool {
        cancellationFlag.check()
    }

    private func run() async -> Result<[URL], LocalDownloadError> {
        if checkCancelled() { return .failure(.noMedia) }
        return await withTaskCancellationHandler {
          await withCheckedContinuation { continuation in
            if self.checkCancelled() {
                continuation.resume(returning: .failure(.noMedia))
                return
            }
            completion = continuation
            let controller = WKUserContentController()
            controller.add(self, name: "publicVideoState")
            #if DEBUG
            if ProcessInfo.processInfo.environment["VIDEO_SCRIBE_DIAGNOSTIC"] == "1" {
                controller.addUserScript(WKUserScript(source: Self.diagnosticsScript,
                                                      injectionTime: .atDocumentStart, forMainFrameOnly: true))
            }
            #endif
            controller.addUserScript(WKUserScript(source: Self.observerScript,
                                                  injectionTime: .atDocumentStart, forMainFrameOnly: true))
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            config.userContentController = controller
            // Keep the short-lived public page runnable while attached. The
            // iOS choice matches the successful physical-device experiment.
            if #available(iOS 17.0, macOS 14.0, *) {
                #if canImport(UIKit)
                config.preferences.inactiveSchedulingPolicy = .none
                #else
                config.preferences.inactiveSchedulingPolicy = .throttle
                #endif
            }
            // WebKit's recommended mode means mobile on iPhone but desktop on
            // Mac. Use its ordinary desktop content mode consistently so both
            // devices request the same public site presentation; it does not
            // sign in, solve challenges, or access a separate parsing service.
            config.defaultWebpagePreferences.preferredContentMode = .desktop
            #if canImport(UIKit)
            let initialFrame = CGRect.zero
            #else
            let initialFrame = NSRect(x: 0, y: 0, width: 1280, height: 800)
            #endif
            let view = WKWebView(frame: initialFrame, configuration: config)
            view.navigationDelegate = self
            view.uiDelegate = self
            webView = view
            #if canImport(UIKit)
            // The validated physical-device flow needs a foreground window and
            // a real viewport. Keep the isolated page behind the app UI.
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let windows = scenes.flatMap { scene in scene.windows.map { (window: $0, active: scene.activationState == .foregroundActive) } }
            let flags = windows.map { (active: $0.active, key: $0.window.isKeyWindow) }
            guard let index = ForegroundWindowPolicy.firstActiveKeyIndex(flags) else {
                debugPublicLink("foregroundWindowUnavailable")
                finish(.failure(.noForegroundWindow))
                return
            }
            let window = windows[index].window
            view.frame = window.bounds
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.isUserInteractionEnabled = false
            window.insertSubview(view, at: 0)
            attachment = WebViewAttachment(view: view)
            debugPublicLink("foregroundViewAttached")
            foregroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.finish(.failure(.noForegroundWindow)) }
            }
            #endif
            if self.checkCancelled() {
                finish(.failure(.noMedia))
                return
            }
            view.load(URLRequest(url: startingURL))
            #if canImport(UIKit)
            let deadlineNanoseconds: UInt64 = 60_000_000_000
            #else
            let deadlineNanoseconds: UInt64 = 30_000_000_000
            #endif
            deadlineTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: deadlineNanoseconds)
                if !Task.isCancelled {
                    linkLog.notice("Isolated public page timed out without validated media")
                    debugPublicLink("timeout")
                    self?.logDiagnosticsAndFinish()
                }
            }
          }
        } onCancel: { [weak self] in
            self?.markCancelled()
            Task { @MainActor [weak self] in self?.finish(.failure(.noMedia)) }
        }
    }

    private func logDiagnosticsAndFinish() {
        guard let webView else { finish(.failure(.noMedia)); return }
        // Only bounded counters and booleans are returned. No page data,
        // URLs, account information, or response contents enter the log.
        let script = """
        (() => {
          const d = window.__videoScribeDiagnostics || {};
          return {fetch: d.fetch || 0, xhr: d.xhr || 0, detail: d.detail || 0,
                  eligible: d.eligible || 0, reported: d.reported || 0,
                  state: !!(window.__INITIAL_STATE__ || window.__APOLLO_STATE__ || window.INIT_STATE || window._ROUTER_DATA || window.__NEXT_DATA__),
                  diagnostics: typeof window.__videoScribeDebugSnapshot === 'function'
                    ? window.__videoScribeDebugSnapshot() : {}};
        })()
        """
        webView.evaluateJavaScript(script) { [weak self] value, _ in
            Task { @MainActor in
                guard let self else { return }
                if let values = value as? [String: Any] {
                    let fetch = min(max(values["fetch"] as? Int ?? 0, 0), 10000)
                    let xhr = min(max(values["xhr"] as? Int ?? 0, 0), 10000)
                    let detail = min(max(values["detail"] as? Int ?? 0, 0), 10000)
                    let eligible = min(max(values["eligible"] as? Int ?? 0, 0), 10000)
                    let reported = min(max(values["reported"] as? Int ?? 0, 0), 10000)
                    let state = values["state"] as? Bool ?? false
                    linkLog.notice("Public page diagnostics: fetch=\(fetch, privacy: .public) xhr=\(xhr, privacy: .public) detail=\(detail, privacy: .public) eligible=\(eligible, privacy: .public) reported=\(reported, privacy: .public) initialState=\(state, privacy: .public)")
                    debugPublicLink("diagnostics fetch=\(fetch) xhr=\(xhr) detail=\(detail) eligible=\(eligible) reported=\(reported) initialState=\(state)")
                    if let diagnostics = values["diagnostics"] as? [String: Any] { Self.logExtendedDiagnostics(diagnostics) }
                } else {
                    linkLog.notice("Public page diagnostics unavailable")
                    debugPublicLink("diagnosticsUnavailable")
                }
                self.finish(.failure(.noMedia))
            }
        }
        // A stalled WebContent process must not hold the operation open.
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if self?.completion != nil { debugPublicLink("diagnosticsTimedOut") }
            self?.finish(.failure(.noMedia))
        }
    }

    private func finish(_ result: Result<[URL], LocalDownloadError>) {
        guard let completion else { return }
        self.completion = nil
        deadlineTask?.cancel()
        deadlineTask = nil
        webView?.stopLoading()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "publicVideoState")
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
        attachment?.detach()
        attachment = nil
        #if canImport(UIKit)
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
        foregroundObserver = nil
        #endif
        webView = nil
        completion.resume(returning: result)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        debugPublicLink("windowOpenBlocked")
        return nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if action.targetFrame == nil {
            debugPublicLink("windowOpenBlocked")
            decisionHandler(.cancel)
            return
        }
        if action.targetFrame?.isMainFrame == false {
            if let url = action.request.url {
                let raw = url.absoluteString.lowercased()
                if raw == "about:blank" || raw == "about:srcdoc" {
                    decisionHandler(.allow)
                    return
                }
                if let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                   parts.scheme?.lowercased() == "https",
                   parts.user == nil,
                   parts.password == nil,
                   parts.port == nil || parts.port == 443,
                   (platform.allowsPage(url) || platform.allowsMedia(url)) {
                    decisionHandler(.allow)
                    return
                }
            }
            debugPublicLink("subframeNonHTTPSBlocked")
            decisionHandler(.cancel)
            return
        }
        guard let url = action.request.url else {
            decisionHandler(.cancel)
            return
        }
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme != "http" && scheme != "https" {
            debugPublicLink("appSchemeBlocked")
            decisionHandler(.cancel)
            return
        }
        if let host = url.host?.lowercased(),
           ["apps.apple.com", "itunes.apple.com", "a.app.qq.com"].contains(where: { host == $0 || host.hasSuffix("." + $0) }) {
            debugPublicLink("appStoreRedirectBlocked")
            decisionHandler(.cancel)
            return
        }
        guard platform.allowsPage(url) else {
            decisionHandler(.cancel)
            debugPublicLink("navigationBlocked")
            finish(.failure(.unsafeRedirect))
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let current = webView.url, platform.allowsPage(current) else {
            linkLog.notice("Public page navigation left allowlisted domains")
            debugPublicLink("navigationBlockedAfterFinish")
            finish(.failure(.unsafeRedirect))
            return
        }
        let title = webView.title ?? ""
        if title.contains("安全验证") || title.contains("访问验证") || title.contains("验证码") {
            linkLog.notice("Public page requires verification; stopping")
            debugPublicLink("verificationRequired")
            finish(.failure(.requiresVerification))
            return
        }
        guard platform.videoID(current) == expectedID else {
            linkLog.notice("Public page navigation did not match the requested video")
            debugPublicLink("navigationMismatch")
            if current.path.lowercased().contains("login") {
                finish(.failure(.requiresLogin))
            } else if current.path.lowercased().contains("verify") || current.path.lowercased().contains("captcha") {
                finish(.failure(.requiresVerification))
            } else {
                finish(.failure(.noMedia))
            }
            return
        }
        linkLog.notice("Public page loaded and target video matched")
        debugPublicLink("pageLoadedAndMatched")
        let script = """
        (() => {
          const title = document.title || '';
          const names = ['__INITIAL_STATE__', '__APOLLO_STATE__', 'INIT_STATE', '_ROUTER_DATA', '__ROUTER_DATA__', '_SSR_DATA', '__INITIAL_DATA__', '__NEXT_DATA__'];
          const chunks = [];
          for (const name of names) {
            try {
              const value = window[name];
              if (value && typeof value === 'object') {
                const json = JSON.stringify(value);
                if (json && json.length <= 3000000) chunks.push('window.' + name + '=' + json + ';');
                continue;
              }
              if (name === '__NEXT_DATA__') {
                const el = document.getElementById('__NEXT_DATA__');
                if (el && el.textContent && el.textContent.length <= 3000000) {
                  chunks.push('window.__NEXT_DATA__=' + el.textContent + ';');
                }
              }
            } catch (_) {}
          }
          try {
            const renderEl = document.getElementById('RENDER_DATA');
            if (renderEl && renderEl.textContent && renderEl.textContent.length <= 3000000) {
              const rawRender = renderEl.textContent.trim();
              const decodedRender = rawRender.startsWith('%') ? decodeURIComponent(rawRender) : rawRender;
              if (decodedRender.length <= 3000000) {
                chunks.push('window.__INITIAL_DATA__=' + decodedRender + ';');
              }
            }
          } catch (_) {}
          return {title, state: chunks.join('\\n')};
        })()
        """
        let expectedID = self.expectedID
        let platform = self.platform
        webView.evaluateJavaScript(script) { [weak self] value, _ in
            guard let value = value as? [String: Any] else { return }
            let title = value["title"] as? String ?? ""
            let state = value["state"] as? String ?? ""
            Task { @MainActor [weak self] in
                guard let self, self.completion != nil else { return }
                if title.contains("安全验证") || title.contains("访问验证") || title.contains("验证码") {
                    linkLog.notice("Public page requires verification; stopping")
                    debugPublicLink("verificationRequired")
                    self.finish(.failure(.requiresVerification))
                    return
                }
                guard !state.isEmpty, state.utf8.count <= 4 * 1024 * 1024 else { return }
                let candidates = await Task.detached(priority: .userInitiated) {
                    PageState.mediaCandidates(page: state, id: expectedID, platform: platform)
                }.value
                guard self.completion != nil, !candidates.isEmpty else { return }
                self.finish(.success(candidates))
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let ns = error as NSError
        let isCancelled = (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled) ||
            (ns.domain == "WebKitErrorDomain" && ns.code == 102)
        if isCancelled {
            debugPublicLink("navigationCancelledIgnored code=\(ns.code)")
            return
        }
        linkLog.notice("Public page navigation failed")
        debugPublicLink("navigationFailed code=\(ns.code)")
        finish(.failure(.noMedia))
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let ns = error as NSError
        let isCancelled = (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled) ||
            (ns.domain == "WebKitErrorDomain" && ns.code == 102)
        if isCancelled {
            debugPublicLink("initialNavigationCancelledIgnored code=\(ns.code)")
            return
        }
        linkLog.notice("Public page initial navigation failed")
        debugPublicLink("initialNavigationFailed code=\(ns.code)")
        if ns.domain == NSURLErrorDomain,
           [NSURLErrorNotConnectedToInternet, NSURLErrorTimedOut, NSURLErrorDNSLookupFailed].contains(ns.code) {
            finish(.failure(.network))
        } else {
            finish(.failure(.noMedia))
        }
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        debugPublicLink("webContentProcessTerminated")
        finish(.failure(.noMedia))
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let current = webView?.url,
              platform.allowsPage(current), platform.videoID(current) == expectedID,
              let body = message.body as? [String: Any], let responseURL = body["url"] as? String,
              let url = URL(string: responseURL), platform.allowsPage(url),
              let status = body["status"] as? Int else { return }
        let apiPath = url.path.lowercased()
        let isAuthoritativeDetail: Bool
        switch platform {
        case .douyin:
            isAuthoritativeDetail = apiPath.contains("/aweme/v1/web/aweme/detail") || apiPath.contains("/iteminfo")
        case .xiaohongshu:
            isAuthoritativeDetail = apiPath.contains("/api/sns/web/") && apiPath.contains("/feed")
        case .kuaishou:
            isAuthoritativeDetail = apiPath.contains("/graphql") || apiPath.contains("/photo/info") || apiPath.contains("/rest/wd/") || apiPath.contains("/rest/n/photo/")
        }
        if status == 401 && isAuthoritativeDetail {
            linkLog.notice("Public page response requires login; stopping")
            debugPublicLink("accessOrRateLimit status=\(status)")
            finish(.failure(.requiresLogin))
            return
        }
        if status == 403 && isAuthoritativeDetail {
            linkLog.notice("Public page response returned 403; stopping")
            debugPublicLink("accessOrRateLimit status=\(status)")
            finish(.failure(.http(403)))
            return
        }
        if status == 429 && isAuthoritativeDetail {
            linkLog.notice("Public page response is rate limited; stopping")
            debugPublicLink("accessOrRateLimit status=\(status)")
            finish(.failure(.rateLimited))
            return
        }
        guard (200...299).contains(status), let text = body["text"] as? String,
              text.utf8.count <= 3 * 1024 * 1024 else { return }
        if let diagnostics = body["diagnostics"] as? [String: Any] { Self.logExtendedDiagnostics(diagnostics) }
        let targetID = expectedID
        let targetPlatform = platform
        Task { @MainActor [weak self] in
            let parsed = await Task.detached(priority: .userInitiated) { () -> ([URL], LocalDownloadError?) in
                let candidates = PageState.mediaCandidates(page: "window.__INITIAL_STATE__=" + text,
                                                           id: targetID, platform: targetPlatform)
                if !candidates.isEmpty {
                    return (candidates, nil)
                }
                if targetPlatform == .douyin,
                   let data = text.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if let filter = json["filter_detail"] as? [String: Any],
                       (json["aweme_detail"] == nil || json["aweme_detail"] is NSNull),
                       let filterID = filter["aweme_id"] as? String, filterID == targetID,
                       !((filter["filter_reason"] as? String ?? "").isEmpty
                         && (filter["detail_msg"] as? String ?? "").isEmpty) {
                        return ([], .mediaUnavailable)
                    }
                    if let statusCode = json["status_code"] as? Int, statusCode == 8 {
                        return ([], .requiresLogin)
                    }
                }
                return ([], nil)
            }.value
            guard let self, self.completion != nil else { return }
            linkLog.notice("Public page response received; validated candidate count: \(parsed.0.count, privacy: .public)")
            debugPublicLink("detailResponse candidateCount=\(parsed.0.count)")
            if !parsed.0.isEmpty {
                self.finish(.success(parsed.0))
            } else if let earlyError = parsed.1 {
                debugPublicLink("detailResponse earlyTerminalFailure")
                self.finish(.failure(earlyError))
            }
        }
    }

    private static func logExtendedDiagnostics(_ values: [String: Any]) {
        let keys = ["requestDetail", "requestApi", "requestOther", "requestInvalid",
                    "response2xx", "response4xx", "response5xx", "responseOther",
                    "fetchRejected", "fetchAbort", "fetchType", "fetchNetwork", "fetchTimeout", "fetchOther",
                    "rejectedPlatform", "rejectedExternal", "rejectedNonHTTP", "rejectedInvalid",
                    "platformRequests", "externalRequests", "nonHTTPRequests",
                    "xhrError", "scriptErrors", "scriptResourceErrors", "otherResourceErrors", "jsRuntimeErrors",
                    "promiseErrors", "scriptElements", "scriptLoads",
                    "domContentLoaded", "windowLoad", "viewportWidth", "viewportHeight"]
        let fields = keys.map { key in
            let count = min(max(values[key] as? Int ?? 0, 0), 10000)
            return "\(key)=\(count)"
        }.joined(separator: " ")
        let complete = values["documentComplete"] as? Bool ?? false
        let uaMobile = values["uaMobile"] as? Bool ?? false
        let uaDesktop = values["uaDesktop"] as? Bool ?? false
        let visible = values["documentVisible"] as? Bool ?? false
        debugPublicLink("extended \(fields) documentComplete=\(complete) documentVisible=\(visible) uaMobile=\(uaMobile) uaDesktop=\(uaDesktop)")
    }

    #if DEBUG
    // Diagnostic-only counters. They never transmit request addresses, page
    // contents, error messages, cookies, or script names to the native app.
    private static let diagnosticsScript = #"""
    (() => {
      const d = {requestDetail: 0, requestApi: 0, requestOther: 0, requestInvalid: 0,
                 response2xx: 0, response4xx: 0, response5xx: 0, responseOther: 0,
                 fetchRejected: 0, fetchAbort: 0, fetchType: 0, fetchNetwork: 0, fetchTimeout: 0, fetchOther: 0,
                 rejectedPlatform: 0, rejectedExternal: 0, rejectedNonHTTP: 0, rejectedInvalid: 0,
                 platformRequests: 0, externalRequests: 0, nonHTTPRequests: 0,
                 xhrError: 0, scriptErrors: 0, scriptResourceErrors: 0, otherResourceErrors: 0, jsRuntimeErrors: 0,
                 promiseErrors: 0, scriptLoads: 0,
                 domContentLoaded: 0, windowLoad: 0};
      window.__videoScribeDebugCounters = d;
      window.__videoScribeDebugSnapshot = () => Object.assign({}, d, {
        scriptElements: document.scripts.length,
        documentComplete: document.readyState === 'complete',
        documentVisible: document.visibilityState === 'visible',
        viewportWidth: window.innerWidth, viewportHeight: window.innerHeight,
        uaMobile: /iPhone|iPad|Mobile/i.test(navigator.userAgent),
        uaDesktop: /Macintosh/i.test(navigator.userAgent)
      });
      const request = value => {
        try {
          const parsed = new URL(value && value.url ? value.url : value, location.href);
          const host = parsed.hostname.toLowerCase();
          const platform = ['douyin.com', 'iesdouyin.com', 'amemv.com', 'xiaohongshu.com', 'xhslink.com', 'xhslink.cn', 'kuaishou.com', 'gifshow.com', 'chenzhongtech.com']
            .some(domain => host === domain || host.endsWith('.' + domain));
          let kind = 'External';
          if (!['http:', 'https:'].includes(parsed.protocol)) { d.nonHTTPRequests++; kind = 'NonHTTP'; }
          else if (platform) { d.platformRequests++; kind = 'Platform'; }
          else d.externalRequests++;
          const path = parsed.pathname;
          if (path.includes('/aweme/') || path.includes('/feed') || path.includes('/iteminfo') || path.includes('/graphql') || path.includes('/photo/info')) d.requestDetail++;
          else if (path.includes('/api/') || path.includes('/rest/')) d.requestApi++;
          else d.requestOther++;
          return kind;
        } catch (_) { d.requestInvalid++; return 'Invalid'; }
      };
      const response = status => {
        if (status >= 200 && status < 300) d.response2xx++;
        else if (status >= 400 && status < 500) d.response4xx++;
        else if (status >= 500 && status < 600) d.response5xx++;
        else d.responseOther++;
      };
      window.addEventListener('error', event => {
        d.scriptErrors++;
        if (event.target && event.target !== window) {
          if (event.target.tagName === 'SCRIPT') d.scriptResourceErrors++;
          else d.otherResourceErrors++;
        } else d.jsRuntimeErrors++;
      }, true);
      window.addEventListener('unhandledrejection', () => { d.promiseErrors++; });
      document.addEventListener('load', e => { if (e.target && e.target.tagName === 'SCRIPT') d.scriptLoads++; }, true);
      document.addEventListener('DOMContentLoaded', () => { d.domContentLoaded++; });
      window.addEventListener('load', () => { d.windowLoad++; });
      const fetch = window.fetch;
      if (fetch) window.fetch = function(...args) {
        const kind = request(args[0]);
        const result = fetch.apply(this, args);
        result.then(value => response(value.status), error => {
          d.fetchRejected++;
          d['rejected' + kind]++;
          const name = error && error.name;
          if (name === 'AbortError') d.fetchAbort++;
          else if (name === 'TypeError') d.fetchType++;
          else if (name === 'NetworkError') d.fetchNetwork++;
          else if (name === 'TimeoutError') d.fetchTimeout++;
          else d.fetchOther++;
        });
        return result;
      };
      const open = XMLHttpRequest.prototype.open;
      const send = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.open = function(...args) {
        request(args[1]);
        return open.apply(this, args);
      };
      XMLHttpRequest.prototype.send = function(...args) {
        this.addEventListener('load', function() { response(this.status); });
        this.addEventListener('error', () => { d.xhrError++; });
        return send.apply(this, args);
      };
    })();
    """#
    #endif

    private static let observerScript = #"""
    (() => {
      const diagnostics = {fetch: 0, xhr: 0, detail: 0, eligible: 0, reported: 0};
      window.__videoScribeDiagnostics = diagnostics;
      const resolveURL = url => {
        try { return new URL(url, location.href).href; } catch (_) { return null; }
      };
      const matchHost = (host, list) => list.some(d => host === d || host.endsWith('.' + d));
      const isDetailForHost = (host, path) => {
        if (matchHost(host, ['douyin.com', 'iesdouyin.com', 'amemv.com'])) {
          return path.includes('/aweme/v1/web/aweme/detail') || path.includes('/iteminfo');
        }
        if (matchHost(host, ['xiaohongshu.com'])) {
          return path.includes('/api/sns/web/') && path.includes('/feed');
        }
        if (matchHost(host, ['kuaishou.com', 'gifshow.com', 'chenzhongtech.com'])) {
          return path.includes('/graphql') || path.includes('/photo/info') || path.includes('/rest/wd/') || path.includes('/rest/n/photo/');
        }
        return false;
      };
      const eligible = url => {
        try {
          const parsed = new URL(url, location.href);
          const host = parsed.hostname.toLowerCase();
          return parsed.protocol === 'https:' && isDetailForHost(host, parsed.pathname);
        } catch (_) { return false; }
      };
      const report = (url, status, text) => {
        const resolved = resolveURL(url);
        if (!resolved || !eligible(resolved) || typeof text !== 'string' || text.length > 3000000) return;
        diagnostics.reported++;
        try { window.webkit.messageHandlers.publicVideoState.postMessage({url: resolved, status, text,
          diagnostics: typeof window.__videoScribeDebugSnapshot === 'function' ? window.__videoScribeDebugSnapshot() : {}}); } catch (_) {}
      };
      const originalFetch = window.fetch;
      if (originalFetch) window.fetch = function(...args) {
        diagnostics.fetch++;
        return originalFetch.apply(this, args).then(response => {
          const rawURL = response.url || (args[0] && args[0].url ? args[0].url : args[0]);
          const resolved = resolveURL(rawURL);
          try {
            if (resolved) {
              const path = new URL(resolved).pathname;
              if (path.includes('/aweme/') || path.includes('/feed') || path.includes('/iteminfo') || path.includes('/graphql') || path.includes('/photo/info') || path.includes('/rest/')) diagnostics.detail++;
              if (eligible(resolved)) diagnostics.eligible++;
            }
          } catch (_) {}
          try {
            if (resolved && eligible(resolved)) {
              response.clone().text().then(text => report(resolved, response.status, text)).catch(() => {
                if (response.status === 401 || response.status === 403 || response.status === 429) {
                  report(resolved, response.status, '');
                }
              });
            }
          } catch (_) {}
          return response;
        });
      };
      const open = XMLHttpRequest.prototype.open;
      const send = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.open = function(...args) { this.__publicVideoURL = args[1]; return open.apply(this, args); };
      XMLHttpRequest.prototype.send = function(...args) {
        diagnostics.xhr++;
        this.addEventListener('load', function() {
          const rawURL = this.responseURL || this.__publicVideoURL;
          const resolved = resolveURL(rawURL);
          try {
            if (resolved) {
              const path = new URL(resolved).pathname;
              if (path.includes('/aweme/') || path.includes('/feed') || path.includes('/iteminfo') || path.includes('/graphql') || path.includes('/photo/info') || path.includes('/rest/')) diagnostics.detail++;
              if (eligible(resolved)) diagnostics.eligible++;
            }
          } catch (_) {}
          try {
            if (resolved && eligible(resolved)) {
              let text = null;
              if (!this.responseType || this.responseType === 'text') {
                text = this.responseText;
              } else if (this.responseType === 'json') {
                if (this.response !== null && this.response !== undefined) {
                  text = typeof this.response === 'string' ? this.response : JSON.stringify(this.response);
                } else if (this.status === 401 || this.status === 403 || this.status === 429) {
                  text = '';
                }
              }
              if (text !== null) report(resolved, this.status, text);
            }
          } catch (_) {}
        });
        return send.apply(this, args);
      };
    })();
    """#
}

private enum PageState {
    private struct Candidate {
        let url: URL
        let tier: Int
    }

    private static func stringID(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            return number.stringValue
        }
        return nil
    }

    private static func branchTier(forKey key: String, currentTier: Int) -> Int {
        let lower = key.lowercased()
        if lower.contains("h264") || lower.contains("avc") { return 0 }
        if lower.contains("h265") || lower.contains("hevc") || lower.contains("bytevc") { return 2 }
        if lower.contains("av1") || lower.contains("vp9") { return 3 }
        return currentTier
    }

    private static func isTruthyNumber(_ value: Any?) -> Bool {
        if let bool = value as? Bool { return bool }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return num.boolValue }
            return num.intValue != 0
        }
        return false
    }

    private static func hasToken(_ haystack: String, tokens: [String]) -> Bool {
        for token in tokens {
            if haystack.range(of: "(?<![a-z0-9])" + NSRegularExpression.escapedPattern(for: token) + "(?![a-z0-9])",
                              options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }

    private static func compatibilityTier(url: URL, map: [String: Any], key: String?, branchTier: Int) -> Int {
        let path = url.path.lowercased()
        let ext = url.pathExtension.lowercased()
        let query = (url.query ?? "").lowercased()
        if ["jpg", "jpeg", "png", "webp", "gif"].contains(ext) { return 5 }
        if ["m3u8", "flv", "mpd", "ts"].contains(ext) ||
            query.contains("format=m3u8") || query.contains("format=flv") || query.contains("mime_type=video/mp2t") {
            return 4
        }
        let codecHints = [
            key?.lowercased(),
            (map["videoCodec"] as? String)?.lowercased(),
            (map["codec"] as? String)?.lowercased(),
            (map["codec_type"] as? String)?.lowercased(),
            (map["format"] as? String)?.lowercased(),
            (map["gear_name"] as? String)?.lowercased()
        ].compactMap { $0 }.joined(separator: " ")
        let urlSignature = path + " " + query
        if isTruthyNumber(map["is_h265"]) || isTruthyNumber(map["is_bytevc1"]) ||
            hasToken(codecHints, tokens: ["h265", "hevc", "bytevc1", "bytevc2", "hvc1", "hev1"]) ||
            hasToken(urlSignature, tokens: ["h265", "hevc", "bytevc1", "bytevc2", "hvc1", "hev1"]) {
            return 2
        }
        if isTruthyNumber(map["is_av1"]) ||
            hasToken(codecHints, tokens: ["av1", "av01", "vp9", "vp09"]) ||
            hasToken(urlSignature, tokens: ["av1", "av01", "vp9", "vp09"]) {
            return 3
        }
        if hasToken(codecHints, tokens: ["h264", "avc", "avc1", "x264"]) ||
            hasToken(urlSignature, tokens: ["h264", "avc", "avc1", "x264"]) {
            return 0
        }
        return branchTier
    }

    static func mediaCandidates(page: String, id: String, platform: VideoPlatform) -> [URL] {
        let pattern = #"(?:window\.)?(?:INIT_STATE|__INITIAL_STATE__|__APOLLO_STATE__|__INITIAL_DATA__|__NEXT_DATA__|_SSR_DATA|_ROUTER_DATA|__ROUTER_DATA__)\s*=\s*"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        var results: [Candidate] = []
        let matches = regex.matches(in: page, range: NSRange(page.startIndex..., in: page)).prefix(12)
        for match in matches {
            guard let range = Range(match.range, in: page),
                  let json = balancedJSON(in: page, from: range.upperBound),
                  let object = try? JSONSerialization.jsonObject(with: json) else { continue }
            var queue: [(Any, Int)] = [(object, 0)]
            var visited = 0
            while let (node, depth) = queue.popLast(), visited < 15_000 {
                visited += 1
                if let map = node as? [String: Any] {
                    let exactField = ["id", "photoId", "photo_id", "aweme_id", "noteId", "note_id"].contains { stringID(map[$0]) == id }
                    // Mobile Kuaishou uses a numeric internal photoId. Its
                    // share_info maps that photo to the public URL's exact ID.
                    let shareInfo = map["share_info"] as? String ?? ""
                    let shareItems = URLComponents(string: "https://www.kuaishou.com/?" + shareInfo)?.queryItems ?? []
                    let exactShare = platform == .kuaishou && shareItems.contains { $0.name == "photoId" && $0.value == id }
                    let ownID = exactField || exactShare
                    if ownID { collectMedia(map, id: id, into: &results, platform: platform) }
                    // Xiaohongshu stores a note directly under a dictionary key equal to its ID.
                    if let exact = map[id] as? [String: Any] { collectMedia(exact, id: id, into: &results, platform: platform) }
                    if platform == .kuaishou, let exact = map["VisionVideoDetailPhoto:" + id] as? [String: Any] { collectMedia(exact, id: id, into: &results, platform: platform) }
                    if depth < 20 {
                        for key in map.keys.sorted().reversed() {
                            if let child = map[key] { queue.append((child, depth + 1)) }
                        }
                    }
                } else if let array = node as? [Any], depth < 20 {
                    queue.append(contentsOf: array.reversed().map { ($0, depth + 1) })
                }
            }
        }
        let sorted = results.enumerated()
            .filter { $0.element.tier < 4 }
            .sorted { ($0.element.tier, $0.offset) < ($1.element.tier, $1.offset) }
            .map(\.element.url)
        var unique = Set<String>()
        return sorted.filter { unique.insert($0.absoluteString).inserted }.prefix(3).map { $0 }
    }

    private static func collectMedia(_ root: [String: Any], id: String, into result: inout [Candidate], platform: VideoPlatform) {
        var queue: [(Any, Int, Int)] = [(root, 0, 1)]
        var visited = 0
        while let (node, depth, branchTier) = queue.popLast(), visited < 3_000 {
            visited += 1
            if let map = node as? [String: Any] {
                // A related/recommended note can itself appear inside a
                // matching note. Do not collect media from an explicitly
                // different embedded note or video.
                if depth > 0 && ["aweme_id", "noteId", "note_id", "photoId", "photo_id"].contains(where: {
                    guard let otherID = stringID(map[$0]) else { return false }
                    return otherID != id && !otherID.isEmpty
                }) { continue }
                if platform == .kuaishou, let directVideos = map["mainMvUrls"] as? [[String: Any]] {
                    for item in directVideos {
                        if let raw = item["url"] as? String, let url = platform.mediaURL(raw) {
                            result.append(Candidate(url: url, tier: compatibilityTier(url: url, map: item, key: "mainMvUrls", branchTier: branchTier)))
                        }
                    }
                }
                for key in ["playUrl", "play_url", "masterUrl", "master_url", "srcNoMark"] + (platform == .kuaishou ? ["photoUrl", "mp4Url"] : []) {
                    if let value = map[key] as? String, let url = platform.mediaURL(value) {
                        result.append(Candidate(url: url, tier: compatibilityTier(url: url, map: map, key: key, branchTier: branchTier)))
                    }
                }
                if map["masterUrl"] != nil || map["master_url"] != nil {
                    for backupKey in ["backupUrls", "backup_urls"] {
                        if let backups = map[backupKey] as? [String] {
                            for value in backups {
                                if let url = platform.mediaURL(value) {
                                    result.append(Candidate(url: url, tier: compatibilityTier(url: url, map: map, key: backupKey, branchTier: branchTier)))
                                }
                            }
                        }
                    }
                }
                for key in ["play_addr", "playAddr", "download_addr"] {
                    if let address = map[key] as? [String: Any] {
                        let keyTier = (key == "download_addr") ? (branchTier + 1) : branchTier
                        for value in (address["url_list"] as? [String] ?? address["urlList"] as? [String] ?? []) {
                            if let url = platform.mediaURL(value) {
                                result.append(Candidate(url: url, tier: compatibilityTier(url: url, map: map, key: key, branchTier: keyTier)))
                            }
                        }
                    }
                }
                if platform == .kuaishou {
                    if let representations = map["representation"] as? [[String: Any]] {
                        for item in representations {
                            if let raw = item["url"] as? String, let url = platform.mediaURL(raw) {
                                result.append(Candidate(url: url, tier: compatibilityTier(url: url, map: item, key: "representation", branchTier: branchTier)))
                            }
                        }
                    }
                    for key in ["manifest", "videoResource"] {
                        if let json = map[key] as? String, let bytes = json.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: bytes) {
                            queue.append((object, depth + 1, branchTier))
                        }
                    }
                }
                if depth < 16 {
                    for key in map.keys.sorted().reversed() {
                        if let child = map[key] {
                            queue.append((child, depth + 1, Self.branchTier(forKey: key, currentTier: branchTier)))
                        }
                    }
                }
            } else if let array = node as? [Any], depth < 16 {
                queue.append(contentsOf: array.reversed().map { ($0, depth + 1, branchTier) })
            }
        }
    }

    private static func balancedJSON(in page: String, from start: String.Index) -> Data? {
        var index = start
        while index < page.endIndex && page[index].isWhitespace { index = page.index(after: index) }
        guard index < page.endIndex, page[index] == "{" || page[index] == "[" else { return nil }
        let begin = index
        var stack: [Character] = []
        var inString = false
        var escaped = false
        while index < page.endIndex {
            let c = page[index]
            if inString {
                if escaped { escaped = false }
                else if c == "\\" { escaped = true }
                else if c == "\"" { inString = false }
            } else if c == "\"" { inString = true }
            else if c == "{" || c == "[" { stack.append(c) }
            else if c == "}" || c == "]" {
                guard let last = stack.popLast(), (last == "{" && c == "}") || (last == "[" && c == "]") else { return nil }
                if stack.isEmpty { return normalizeJavaScriptNulls(String(page[begin...index])).data(using: .utf8) }
            }
            index = page.index(after: index)
        }
        return nil
    }

    /// Public page state can contain the JavaScript literal `undefined`.
    /// Replace only literals outside quoted strings; never execute page scripts.
    private static func normalizeJavaScriptNulls(_ source: String) -> String {
        var output = String()
        output.reserveCapacity(source.utf8.count)
        var index = source.startIndex
        var inString = false
        var escaped = false
        while index < source.endIndex {
            let character = source[index]
            if inString {
                output.append(character)
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { inString = false }
                index = source.index(after: index)
                continue
            }
            if character == "\"" {
                inString = true
                output.append(character)
                index = source.index(after: index)
                continue
            }
            if source[index...].hasPrefix("undefined") {
                let end = source.index(index, offsetBy: 9)
                let next = source[end...].first(where: { !$0.isWhitespace })
                if next == "," || next == "]" || next == "}" {
                    output.append("null")
                    index = end
                    continue
                }
            }
            output.append(character)
            index = source.index(after: index)
        }
        return output
    }
}

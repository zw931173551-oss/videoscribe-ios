import CryptoKit
import CoreVideo

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withValue<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

private final class KuaishouMockProtocol: URLProtocol, @unchecked Sendable {
    enum Outcome {
        case response(status: Int, headers: [String: String], body: Data)
        case redirect(to: URL, status: Int)
        case failure(Error)
    }

    private static let lock = NSLock()
    private static var responder: ((URLRequest) -> Outcome)?

    static func setResponder(_ handler: ((URLRequest) -> Outcome)?) {
        lock.lock()
        responder = handler
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let handler = Self.responder
        Self.lock.unlock()
        guard let handler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        switch handler(request) {
        case .response(let status, let headers, let body):
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !body.isEmpty {
                client?.urlProtocol(self, didLoad: body)
            }
            client?.urlProtocolDidFinishLoading(self)
        case .redirect(let target, let status):
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Location": target.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
        case .failure(let error):
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@main struct KuaishouChecks {
    static func main() async throws {
        let url = URL(string: "https://www.kuaishou.com/short-video/3xabcdef123")!
        let share = try PublicShare.parse("测试分享 " + url.absoluteString)
        precondition(share.platform == .kuaishou)
        precondition(share.platform.videoID(url) == "3xabcdef123")
        let page = #"window.__APOLLO_STATE__ = {"defaultClient":{"VisionVideoDetailPhoto:3xabcdef123":{"photoUrl":"https://v1.kwaicdn.com/test.mp4"},"VisionVideoDetailPhoto:3xother567":{"photoUrl":"https://v1.kwaicdn.com/wrong.mp4"}}};"#
        let candidates = PageState.mediaCandidates(page: page, id: "3xabcdef123", platform: .kuaishou)
        precondition(candidates.map(\.lastPathComponent) == ["test.mp4"])
        let mobile = #"window.INIT_STATE = {"entry":{"photo":{"photoId":"1234567890123456789","mainMvUrls":[{"url":"https://txmov2.a.kwimgs.com/actual.mp4"}],"share_info":"userId=example&photoId=3xabcdef123","manifest":{"adaptationSet":[{"representation":[{"url":"https://v1-vod.kwaicdn.com/right.mp4"}]}]}}},"other":{"photo":{"photoId":"2222222222222222222","share_info":"photoId=3xother567","manifest":{"adaptationSet":[{"representation":[{"url":"https://v1-vod.kwaicdn.com/wrong.mp4"}]}]}}}};"#
        let mobileCandidates = PageState.mediaCandidates(page: mobile, id: "3xabcdef123", platform: .kuaishou)
        precondition(mobileCandidates.map(\.lastPathComponent) == ["actual.mp4", "right.mp4"])
        precondition(!share.platform.allowsMedia(URL(string: "https://kwaicdn.com.attacker.invalid/video.mp4")!))
        precondition(!share.platform.allowsPage(URL(string: "https://kuaishou.com.attacker.invalid/short-video/3xabcdef123")!))

        // Share text extraction: stop at Chinese chars & closing brackets, deduplicate identical URLs.
        let noSpaceShare = try PublicShare.parse("7.43 复制打开抖音，看看【某某】https://v.douyin.com/2DjnuTxID58/复制此链接，打开Dou音")
        precondition(noSpaceShare.platform == .douyin && noSpaceShare.url.absoluteString == "https://v.douyin.com/2DjnuTxID58/")
        let wrappedShare = try PublicShare.parse("看这个(https://xhslink.cn/o/12QoG22xZZy).")
        precondition(wrappedShare.platform == .xiaohongshu && wrappedShare.url.absoluteString == "https://xhslink.cn/o/12QoG22xZZy")
        let duplicateShare = try PublicShare.parse("快手 https://v.kuaishou.com/JlzUsGd8 快手 https://v.kuaishou.com/JlzUsGd8】")
        precondition(duplicateShare.platform == .kuaishou && duplicateShare.url.absoluteString == "https://v.kuaishou.com/JlzUsGd8")
        precondition((try? PublicShare.parse("https://v.douyin.com/a/ https://v.kuaishou.com/b")) == nil)
        for error in [LocalDownloadError.invalidShare, .unsupportedPlatform] {
            let text = error.errorDescription ?? ""
            precondition(text.contains("抖音") && text.contains("小红书") && text.contains("快手"))
        }

        // Xiaohongshu /user/profile/<uid>/<noteId> ID extraction.
        let profileNote = URL(string: "https://www.xiaohongshu.com/user/profile/5f1234abcd56789012345678/67123456000000001a2b3c4d?xsec_token=abc")!
        precondition(VideoPlatform.xiaohongshu.videoID(profileNote) == "67123456000000001a2b3c4d")

        // PageState: NSNumber numeric ID matching + deterministic codec compatibility sorting before prefix(3).
        let numericDouyin = #"window._ROUTER_DATA={"video":{"aweme_id":7412345678901234567,"play_addr":{"url_list":["https://media.douyinvod.com/ok.mp4"]},"related":{"aweme_id":9999999999999999999,"play_addr":{"url_list":["https://media.douyinvod.com/wrong.mp4"]}}}};"#
        precondition(PageState.mediaCandidates(page: numericDouyin, id: "7412345678901234567", platform: .douyin).map(\.lastPathComponent) == ["ok.mp4"])

        let codecXHS = #"window.__INITIAL_STATE__={"note":{"noteId":"67123456000000001a2b3c4d","video":{"media":{"stream":{"av1":[{"master_url":"https://sns-video-v4.xhscdn.com/av1.mp4"}],"h265":[{"master_url":"https://sns-video-v4.xhscdn.com/hevc.mp4"}],"h264":[{"master_url":"https://sns-video-v4.xhscdn.com/h264-a.mp4","backup_urls":["https://sns-video-v4.xhscdn.com/h264-b.mp4"]}],"hls":[{"master_url":"https://sns-video-v4.xhscdn.com/live.m3u8"}]}}}}};"#
        let orderedXHS = PageState.mediaCandidates(page: codecXHS, id: "67123456000000001a2b3c4d", platform: .xiaohongshu)
        precondition(orderedXHS.map(\.lastPathComponent) == ["h264-a.mp4", "h264-b.mp4", "hevc.mp4"])
        for _ in 0..<10 {
            precondition(PageState.mediaCandidates(page: codecXHS, id: "67123456000000001a2b3c4d", platform: .xiaohongshu) == orderedXHS)
        }

        // Tolerant HTML decoding fallbacks.
        let malformedUTF8 = Data("<html><body>ok".utf8) + Data([0xFF]) + Data("</body></html>".utf8)
        precondition(NativePlatformDownloader.decodeHTML(malformedUTF8, response: nil)?.contains("<body>ok") == true)
        let gbEncoding = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        let gbData = "<title>安全验证</title>".data(using: String.Encoding(rawValue: gbEncoding))!
        precondition(NativePlatformDownloader.decodeHTML(gbData, response: nil)?.contains("安全验证") == true)
        precondition(NativePlatformDownloader.decodeHTML(Data(), response: nil) == nil)

        // TransferGuard & Downloader network guard checks using MockURLProtocol.
        func mockConfig() -> URLSessionConfiguration {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [KuaishouMockProtocol.self]
            return config
        }
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("vs-kuaishou-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot); KuaishouMockProtocol.setResponder(nil) }
        let downloader = NativePlatformDownloader(destinationDirectory: tempRoot)

        // 1) Page redirect to media host (or untrusted host) must throw .unsafeRedirect, NOT HTTP 302.
        KuaishouMockProtocol.setResponder { _ in
            .redirect(to: URL(string: "https://media.douyinvod.com/not-a-page.mp4")!, status: 302)
        }
        do {
            _ = try await downloader.download(shareText: "https://www.douyin.com/video/1234567890123456789",
                                              sessionConfiguration: mockConfig(), progress: { _, _ in })
            preconditionFailure("page redirect to media host should be blocked")
        } catch let error as LocalDownloadError {
            guard case .unsafeRedirect = error else { preconditionFailure("expected unsafeRedirect, got \(error)") }
        }

        // 2) Media redirect to untrusted host must throw .unsafeRedirect, NOT HTTP 302.
        let htmlWithCandidate = #"<html><script>window.__INITIAL_STATE__={"aweme_id":"1234567890123456789","video":{"play_addr":{"url_list":["https://media.douyinvod.com/1.mp4"]}}};</script></html>"#
        KuaishouMockProtocol.setResponder { req in
            if req.url?.host == "www.douyin.com" {
                return .response(status: 200, headers: ["Content-Type": "text/html"], body: Data(htmlWithCandidate.utf8))
            }
            return .redirect(to: URL(string: "https://evil.example/hijack.mp4")!, status: 302)
        }
        do {
            _ = try await downloader.download(shareText: "https://www.douyin.com/video/1234567890123456789",
                                              sessionConfiguration: mockConfig(), progress: { _, _ in })
            preconditionFailure("media redirect to untrusted host should be blocked")
        } catch let error as LocalDownloadError {
            guard case .unsafeRedirect = error else { preconditionFailure("expected unsafeRedirect, got \(error)") }
        }

        // 3) >500MB Content-Length triggers didWriteData progress + cancel -> .tooLarge.
        let sawDownloadProgress = LockedBox(false)
        KuaishouMockProtocol.setResponder { req in
            if req.url?.host == "www.douyin.com" {
                return .response(status: 200, headers: ["Content-Type": "text/html"], body: Data(htmlWithCandidate.utf8))
            }
            return .response(status: 200, headers: ["Content-Type": "video/mp4", "Content-Length": "600000000"],
                             body: Data(repeating: 0x41, count: 4096))
        }
        do {
            _ = try await downloader.download(shareText: "https://www.douyin.com/video/1234567890123456789",
                                              sessionConfiguration: mockConfig()) { _, label in
                if label.contains("正在下载视频") {
                    sawDownloadProgress.withValue { $0 = true }
                }
            }
            preconditionFailure("oversized media should throw .tooLarge")
        } catch let error as LocalDownloadError {
            guard case .tooLarge = error else { preconditionFailure("expected tooLarge, got \(error)") }
        }
        precondition(sawDownloadProgress.withValue { $0 })

        // 4) Candidate CDN loop retries across timeout and 5xx rather than aborting on first candidate.
        let multiCandidateHTML = #"<html><script>window.__INITIAL_STATE__={"aweme_id":"1234567890123456789","video":{"play_addr":{"url_list":["https://cdn1.douyinvod.com/1.mp4","https://cdn2.douyinvod.com/2.mp4","https://cdn3.douyinvod.com/3.mp4"]}}};</script></html>"#
        let hitHosts = LockedBox<[String]>([])
        KuaishouMockProtocol.setResponder { req in
            let host = req.url?.host ?? ""
            if host == "www.douyin.com" {
                return .response(status: 200, headers: ["Content-Type": "text/html"], body: Data(multiCandidateHTML.utf8))
            }
            hitHosts.withValue { $0.append(host) }
            if host == "cdn1.douyinvod.com" { return .failure(URLError(.timedOut)) }
            if host == "cdn2.douyinvod.com" { return .response(status: 503, headers: [:], body: Data()) }
            return .response(status: 200, headers: ["Content-Type": "video/mp4", "Content-Length": "16"], body: Data("not-an-mp4-file!".utf8))
        }
        do {
            _ = try await downloader.download(shareText: "https://www.douyin.com/video/1234567890123456789",
                                              sessionConfiguration: mockConfig(), progress: { _, _ in })
            preconditionFailure("expected mediaUnavailable after non-mp4 fallback")
        } catch let error as LocalDownloadError {
            guard case .mediaUnavailable = error else { preconditionFailure("expected mediaUnavailable, got \(error)") }
        }
        precondition(hitHosts.withValue { $0 } == ["cdn1.douyinvod.com", "cdn2.douyinvod.com", "cdn3.douyinvod.com"])

        // 5) Task cancellation propagates CancellationError instead of disguising as .network.
        KuaishouMockProtocol.setResponder { _ in .failure(URLError(.cancelled)) }
        let cancelledTask = Task {
            try await downloader.download(shareText: "https://www.douyin.com/video/1234567890123456789",
                                          sessionConfiguration: mockConfig(), progress: { _, _ in })
        }
        cancelledTask.cancel()
        do {
            _ = try await cancelledTask.value
            preconditionFailure("cancelled task should throw")
        } catch is CancellationError {
            // Expected.
        } catch let urlError as URLError where urlError.code == .cancelled {
            // Also acceptable cancellation propagation.
        }

        // 6) End-to-end delegate download success with real MP4: 502 + timeout fallback, real didWriteData progress, and zero temp leaks.
        let sampleMP4URL = tempRoot.appendingPathComponent("tiny-sample.mp4")
        let writer = try AVAssetWriter(outputURL: sampleMP4URL, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: 64,
            AVVideoHeightKey: 64
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 64,
                kCVPixelBufferHeightKey as String: 64
            ]
        )
        writer.add(input)
        precondition(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var pixelBuffer: CVPixelBuffer?
        precondition(CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &pixelBuffer) == kCVReturnSuccess)
        if let pixelBuffer {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
            precondition(adaptor.append(pixelBuffer, withPresentationTime: .zero))
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
            precondition(adaptor.append(pixelBuffer, withPresentationTime: CMTime(value: 1, timescale: 10)))
        }
        input.markAsFinished()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            writer.finishWriting { cont.resume() }
        }
        precondition(writer.status == .completed)
        let mp4Bytes = try Data(contentsOf: sampleMP4URL)
        let beforeTemps = Set((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path))?
            .filter { $0.hasPrefix("vs-dl-") } ?? [])
        let fractions = LockedBox<[Double]>([])
        KuaishouMockProtocol.setResponder { req in
            switch req.url?.host {
            case "www.douyin.com":
                return .response(status: 200, headers: ["Content-Type": "text/html"], body: Data(multiCandidateHTML.utf8))
            case "cdn1.douyinvod.com":
                return .response(status: 502, headers: [:], body: Data("bad gateway".utf8))
            case "cdn2.douyinvod.com":
                return .failure(URLError(.timedOut))
            default:
                return .response(status: 200, headers: ["Content-Type": "video/mp4", "Content-Length": "\(mp4Bytes.count)"], body: mp4Bytes)
            }
        }
        let downloaded = try await downloader.download(
            shareText: "https://www.douyin.com/video/1234567890123456789",
            sessionConfiguration: mockConfig()
        ) { fraction, _ in
            if let fraction { fractions.withValue { $0.append(fraction) } }
        }
        let downloadedBytes = try Data(contentsOf: downloaded)
        precondition(downloadedBytes == mp4Bytes)
        precondition(fractions.withValue { !$0.isEmpty && ($0.last ?? 0) >= 0.99 })
        let afterTemps = Set((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path))?
            .filter { $0.hasPrefix("vs-dl-") } ?? [])
        precondition(afterTemps == beforeTemps)

        print("PASS: Kuaishou URL matching, share extraction, NSNumber/codec ranking, TransferGuard redirects/retries/cancellation")
    }
}

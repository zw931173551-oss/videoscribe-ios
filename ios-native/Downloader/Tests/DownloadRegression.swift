import CryptoKit
import AppKit

extension PageState {
    static func normalizeForRegression(_ value: String) -> String { normalizeJavaScriptNulls(value) }
}

private final class RegressionLockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withValue<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

private final class RegressionMockProtocol: URLProtocol, @unchecked Sendable {
    enum Outcome {
        case response(status: Int, headers: [String: String], body: Data)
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
        case .failure(let error):
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@main
struct DownloadRegression {
    @MainActor static func main() async throws {
        precondition(ForegroundWindowPolicy.firstActiveKeyIndex([]) == nil)
        precondition(ForegroundWindowPolicy.firstActiveKeyIndex([(false, true), (true, false)]) == nil)
        precondition(ForegroundWindowPolicy.firstActiveKeyIndex([(false, true), (true, true)]) == 1)
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 480),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let webView = WKWebView(frame: window.contentView!.bounds)
        window.contentView!.addSubview(webView)
        let attachment = WebViewAttachment(view: webView)
        precondition(webView.superview != nil)
        attachment.detach()
        precondition(webView.superview == nil)
        attachment.detach() // cleanup is safe when invoked again
        let id = "1234567890123456789"
        let valid = "https://media.douyinvod.com/video.mp4"
        let other = "https://other.example/video.mp4"
        let short = try PublicShare.parse("复制分享 http://xhslink.com/test-path")
        precondition(short.platform == .xiaohongshu && short.url.absoluteString == "https://xhslink.com/test-path")
        let shortCN = try PublicShare.parse("http://xhslink.cn/test-path")
        precondition(shortCN.url.absoluteString == "https://xhslink.cn/test-path")
        precondition((try? PublicShare.parse("http://sub.xhslink.com/test-path")) == nil)
        precondition((try? PublicShare.parse("http://xhslink.com.example/test-path")) == nil)
        precondition((try? PublicShare.parse("http://name@xhslink.com/test-path")) == nil)
        precondition((try? PublicShare.parse("http://xhslink.com:8080/test-path")) == nil)
        precondition((try? PublicShare.parse("http://douyin.com/video/1234567890123456789")) == nil)
        let js = #"{"key":undefined,"nested":[undefined,{"x":undefined}],"literal":"undefined","escaped":"quote: \"undefined\"","backslash":"\\undefined"}"#
        let normalized = #"{"key":null,"nested":[null,{"x":null}],"literal":"undefined","escaped":"quote: \"undefined\"","backslash":"\\undefined"}"#
        precondition(PageState.normalizeForRegression(js) == normalized)
        precondition((try? JSONSerialization.jsonObject(with: Data(normalized.utf8))) != nil)
        let xhsID = "1234567890abcdef12345678"
        let xhsState = #"window.__INITIAL_STATE__={"empty":undefined,"text":"undefined","root":{"noteData":{"data":{"noteData":{"noteId":"1234567890abcdef12345678","type":"video","video":{"media":{"masterUrl":"http://sns-video-v4.xhscdn.com/file.mp4"}},"related":{"noteId":"abcdef123456789012345678","video":{"masterUrl":"https://sns-video-v4.xhscdn.com/other.mp4"}}}}}}}};"#
        precondition(PageState.mediaCandidates(page: xhsState, id: xhsID, platform: .xiaohongshu).map(\.absoluteString) == ["https://sns-video-v4.xhscdn.com/file.mp4"])
        precondition(VideoPlatform.xiaohongshu.mediaURL("http://sns-video-v4.xhscdn.com/file.mp4")?.absoluteString == "https://sns-video-v4.xhscdn.com/file.mp4")
        precondition(VideoPlatform.xiaohongshu.mediaURL("http://xhscdn.com.attacker.example/file.mp4") == nil)
        precondition(VideoPlatform.xiaohongshu.mediaURL("http://name@xhscdn.com/file.mp4") == nil)
        precondition(VideoPlatform.xiaohongshu.mediaURL("http://xhscdn.com:8080/file.mp4") == nil)
        precondition(VideoPlatform.douyin.mediaURL("http://xhscdn.com/file.mp4") == nil)
        let page = #"window.__INITIAL_STATE__={"aweme_id":"1234567890123456789","video":{"play_addr":{"url_list":["https://media.douyinvod.com/video.mp4","https://other.example/video.mp4"]}}};"#
        let detail = #"window.__INITIAL_STATE__={"aweme_detail":{"aweme_id":"1234567890123456789","video":{"play_addr":{"url_list":["https://media.douyinvod.com/video.mp4"]}}}};"#
        precondition(PageState.mediaCandidates(page: page, id: id, platform: .douyin).map(\.absoluteString) == [valid])
        precondition(PageState.mediaCandidates(page: detail, id: id, platform: .douyin).map(\.absoluteString) == [valid])
        precondition(PageState.mediaCandidates(page: detail, id: "9999999999999999999", platform: .douyin).isEmpty)
        precondition(!VideoPlatform.douyin.allowsMedia(URL(string: other)!))
        let url = URL(string: "https://media.douyinvod.com/video.mp4")!
        func response(_ status: Int, _ headers: [String: String]) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        }
        precondition(MediaResponseVerifier.isComplete(response(200, ["Content-Length": "100"]), fileSize: 100))
        precondition(MediaResponseVerifier.isComplete(response(200, [:]), fileSize: 100))
        precondition(!MediaResponseVerifier.isComplete(response(200, ["Content-Length": "100"]), fileSize: 99))
        precondition(!MediaResponseVerifier.isComplete(response(200, ["Content-Range": "bytes 0-99/100"]), fileSize: 100))
        precondition(MediaResponseVerifier.isComplete(response(206, ["Content-Range": "bytes 0-99/100", "Content-Length": "100"]), fileSize: 100))
        precondition(!MediaResponseVerifier.isComplete(response(206, ["Content-Range": "bytes 0-49/100"]), fileSize: 50))
        precondition(!MediaResponseVerifier.isComplete(response(206, ["Content-Range": "bytes 1-99/100"]), fileSize: 99))
        precondition(!MediaResponseVerifier.isComplete(response(206, ["Content-Range": "bytes 0-99/*"]), fileSize: 100))
        precondition(!MediaResponseVerifier.isComplete(response(206, [:]), fileSize: 100))
        precondition(!MediaResponseVerifier.isComplete(response(206, ["Content-Range": "bytes 0-99/100", "Content-Encoding": "gzip"]), fileSize: 100))
        precondition(!MediaResponseVerifier.isComplete(response(204, [:]), fileSize: 1))
        let sample = URL(fileURLWithPath: CommandLine.arguments[1])
        let asset = AVURLAsset(url: sample)
        let duration = CMTimeGetSeconds(try await asset.load(.duration))
        let tracks = try await asset.loadTracks(withMediaType: .video)
        precondition(!tracks.isEmpty && abs(duration - 68.196) < 0.01)
        let data = try Data(contentsOf: sample, options: .mappedIfSafe)
        precondition(data.count == 4_670_151)
        precondition(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == "3fd5d09641ddea22d689e3f5807af32f8a93d1ba7788e62056f76d91884d7a8b")
        precondition(MediaResponseVerifier.isComplete(response(206, ["Content-Range": "bytes 0-4670150/4670151"]), fileSize: Int64(data.count)))
        precondition(!MediaResponseVerifier.isComplete(response(206, ["Content-Range": "bytes 0-1048575/4670151"]), fileSize: 1_048_576))

        // End-to-end delegate download regression: 502 + timeout fallback to valid MP4 with live progress & zero leaked temp files.
        let beforeTemps = Set((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path))?
            .filter { $0.hasPrefix("vs-dl-") } ?? [])
        let html = #"<html><script>window.__INITIAL_STATE__={"aweme_id":"1234567890123456789","video":{"play_addr":{"url_list":["https://cdn1.douyinvod.com/fail.mp4","https://cdn2.douyinvod.com/timeout.mp4","https://cdn3.douyinvod.com/ok.mp4"]}}};</script></html>"#
        RegressionMockProtocol.setResponder { req in
            switch req.url?.host {
            case "www.douyin.com":
                return .response(status: 200, headers: ["Content-Type": "text/html"], body: Data(html.utf8))
            case "cdn1.douyinvod.com":
                return .response(status: 502, headers: ["Content-Type": "text/plain"], body: Data("bad gateway".utf8))
            case "cdn2.douyinvod.com":
                return .failure(URLError(.timedOut))
            default:
                return .response(status: 200, headers: ["Content-Type": "video/mp4", "Content-Length": "\(data.count)"], body: data)
            }
        }
        defer { RegressionMockProtocol.setResponder(nil) }
        let outDir = FileManager.default.temporaryDirectory.appendingPathComponent("vs-dl-regression-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outDir) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RegressionMockProtocol.self]
        let fractions = RegressionLockedBox<[Double]>([])
        let downloaded = try await NativePlatformDownloader(destinationDirectory: outDir).download(
            shareText: "https://www.douyin.com/video/1234567890123456789",
            sessionConfiguration: config
        ) { fraction, _ in
            if let fraction {
                fractions.withValue { $0.append(fraction) }
            }
        }
        let downloadedData = try Data(contentsOf: downloaded, options: .mappedIfSafe)
        precondition(downloadedData == data)
        precondition(fractions.withValue { !$0.isEmpty && ($0.last ?? 0) >= 0.99 })
        let afterTemps = Set((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path))?
            .filter { $0.hasPrefix("vs-dl-") } ?? [])
        precondition(afterTemps == beforeTemps, "temporary download files leaked: \(afterTemps.subtracting(beforeTemps))")
        print("PASS foreground selection, view detachment, page/detail identity, HTTP completeness, public sample metadata, delegate download fallback")
    }
}

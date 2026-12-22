import UIKit
import UniformTypeIdentifiers

/// A standard share extension. The app reads its inbox on the next activation.
final class ShareViewController: UIViewController {
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let message = UILabel()
    private let closeButton = UIButton(type: .system)
    private var receiveTask: Task<Void, Never>?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        spinner.startAnimating()

        message.numberOfLines = 0
        message.textAlignment = .center
        message.font = .preferredFont(forTextStyle: .body)
        message.adjustsFontForContentSizeCategory = true
        message.text = "正在接收分享内容…"

        var buttonConfig = UIButton.Configuration.bordered()
        buttonConfig.title = "取消"
        closeButton.configuration = buttonConfig
        closeButton.isHidden = false
        closeButton.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [spinner, message, closeButton])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.widthAnchor, constant: -40)
        ])

        receiveTask = Task { await receive() }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        receiveTask?.cancel()
        receiveTask = nil
    }

    @objc private func closeTapped() {
        receiveTask?.cancel()
        receiveTask = nil
        extensionContext?.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
    }

    @MainActor private func receive() async {
        guard let root = GroupContainer.url() else {
            fail("共享容器不可用。请先复制链接，再打开自媒体助手粘贴。")
            return
        }
        let inbox = ShareInbox(root: root)
        var movieProviders: [NSItemProvider] = []
        var imageProviders: [NSItemProvider] = []
        var urlProviders: [NSItemProvider] = []
        var textProviders: [NSItemProvider] = []

        for input in extensionContext?.inputItems as? [NSExtensionItem] ?? [] {
            for provider in input.attachments ?? [] {
                if Task.isCancelled { return }
                if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                    movieProviders.append(provider)
                } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                    imageProviders.append(provider)
                }
                if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                    urlProviders.append(provider)
                }
                if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                    textProviders.append(provider)
                }
            }
        }

        if Task.isCancelled { return }

        var hadError = false
        var savedCount = 0

        for provider in movieProviders.prefix(10) {
            if Task.isCancelled { return }
            do {
                try await Self.enqueueFileRepresentation(from: provider, typeIdentifier: UTType.movie.identifier, timeoutSeconds: 90) { source, isCancelled in
                    try inbox.enqueueMovie(from: source, isCancelled: isCancelled)
                }
                savedCount += 1
            } catch is CancellationError {
                return
            } catch {
                hadError = true
            }
        }

        for provider in imageProviders.prefix(10) {
            if Task.isCancelled { return }
            do {
                try await Self.enqueueFileRepresentation(from: provider, typeIdentifier: UTType.image.identifier, timeoutSeconds: 30) { source, isCancelled in
                    try inbox.enqueueImage(from: source, isCancelled: isCancelled)
                }
                savedCount += 1
            } catch is CancellationError {
                return
            } catch {
                hadError = true
            }
        }

        if savedCount > 0 {
            await finish(count: savedCount, hadPartialFailure: hadError)
            return
        }

        for provider in urlProviders {
            if Task.isCancelled { return }
            do {
                let item = try await Self.loadItemWithTimeout(from: provider, typeIdentifier: UTType.url.identifier)
                if let url = Self.extractWebURL(from: item) {
                    try await Self.enqueueText(url.absoluteString, into: inbox)
                    await finish(hadPartialFailure: hadError)
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                hadError = true
            }
        }

        var loadedTexts: [String] = []
        for provider in textProviders {
            if Task.isCancelled { return }
            do {
                let item = try await Self.loadItemWithTimeout(from: provider, typeIdentifier: UTType.plainText.identifier)
                if let text = Self.extractPlainText(from: item) {
                    if Self.containsHTTPURL(text) {
                        try await Self.enqueueText(text, into: inbox)
                        await finish(hadPartialFailure: hadError)
                        return
                    }
                    if loadedTexts.count < 4 {
                        loadedTexts.append(text)
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                hadError = true
            }
        }

        for text in loadedTexts {
            if Task.isCancelled { return }
            do {
                try await Self.enqueueText(text, into: inbox)
                await finish(hadPartialFailure: hadError)
                return
            } catch is CancellationError {
                return
            } catch {
                hadError = true
            }
        }

        if hadError {
            fail("接收失败，请返回重试或复制分享链接。")
        } else {
            fail("未找到链接或视频，请在原应用复制分享链接。")
        }
    }

    @MainActor private func fail(_ text: String) {
        guard !Task.isCancelled else { return }
        spinner.stopAnimating()
        spinner.isHidden = true
        message.text = text
        var cfg = closeButton.configuration ?? UIButton.Configuration.bordered()
        cfg.title = "关闭"
        closeButton.configuration = cfg
        closeButton.isHidden = false
    }

    @MainActor private func finish(count: Int = 1, hadPartialFailure: Bool = false) async {
        guard !Task.isCancelled else { return }
        spinner.stopAnimating()
        spinner.isHidden = true
        closeButton.isHidden = true
        if hadPartialFailure {
            message.text = "已接收 \(count) 项内容（另有部分项目接收失败），请打开自媒体助手继续处理。"
        } else {
            message.text = count > 1
                ? "已接收 \(count) 项内容。请打开自媒体助手继续处理。"
                : "已接收。请打开自媒体助手继续处理。"
        }
        let delay: UInt64 = hadPartialFailure ? 1_200_000_000 : 450_000_000
        try? await Task.sleep(nanoseconds: delay)
        guard !Task.isCancelled else { return }
        extensionContext?.completeRequest(returningItems: nil)
    }

    private static func enqueueText(_ text: String, into inbox: ShareInbox) async throws {
        try Task.checkCancellation()
        try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            try inbox.enqueueText(text)
        }.value
    }

    private final class MovieLoadHandle: @unchecked Sendable {
        private let lock = NSLock()
        private var progress: Progress?
        private var cancelled = false

        func setProgress(_ progress: Progress?) {
            lock.lock()
            let shouldCancel = cancelled
            self.progress = progress
            lock.unlock()
            if shouldCancel { progress?.cancel() }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let current = progress
            lock.unlock()
            current?.cancel()
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled || Task.isCancelled
        }
    }

    private static func loadItemWithTimeout(from provider: NSItemProvider, typeIdentifier: String,
                                            timeoutSeconds: UInt64 = 20) async throws -> NSSecureCoding? {
        try Task.checkCancellation()
        final class ContinuationBox: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<NSSecureCoding?, Error>?
            private var timerTask: Task<Void, Never>?
            private var finished = false

            func store(_ cont: CheckedContinuation<NSSecureCoding?, Error>) {
                var immediateCancel = false
                lock.lock()
                if finished {
                    immediateCancel = true
                } else {
                    continuation = cont
                }
                lock.unlock()
                if immediateCancel {
                    cont.resume(throwing: CancellationError())
                }
            }

            func setTimer(_ task: Task<Void, Never>) {
                var cancelNow = false
                lock.lock()
                if finished {
                    cancelNow = true
                } else {
                    timerTask = task
                }
                lock.unlock()
                if cancelNow {
                    task.cancel()
                }
            }

            func finish(returning value: NSSecureCoding?) {
                lock.lock()
                let timer = timerTask
                timerTask = nil
                guard !finished, let cont = continuation else {
                    finished = true
                    lock.unlock()
                    timer?.cancel()
                    return
                }
                finished = true
                continuation = nil
                lock.unlock()
                timer?.cancel()
                cont.resume(returning: value)
            }

            func finish(throwing error: Error) {
                lock.lock()
                let timer = timerTask
                timerTask = nil
                guard !finished, let cont = continuation else {
                    finished = true
                    lock.unlock()
                    timer?.cancel()
                    return
                }
                finished = true
                continuation = nil
                lock.unlock()
                timer?.cancel()
                cont.resume(throwing: error)
            }
        }
        let box = ContinuationBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.store(continuation)
                let timer = Task {
                    try? await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
                    guard !Task.isCancelled else { return }
                    box.finish(throwing: CocoaError(.fileReadUnknown))
                }
                box.setTimer(timer)
                provider.loadItem(forTypeIdentifier: typeIdentifier, options: nil) { item, error in
                    timer.cancel()
                    if let error {
                        box.finish(throwing: error)
                    } else {
                        box.finish(returning: item)
                    }
                }
            }
        } onCancel: {
            box.finish(throwing: CancellationError())
        }
    }

    private static func enqueueFileRepresentation(
        from provider: NSItemProvider,
        typeIdentifier: String,
        timeoutSeconds: UInt64,
        enqueuer: @escaping @Sendable (URL, () -> Bool) throws -> Void
    ) async throws {
        try Task.checkCancellation()
        final class MovieContinuationBox: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Void, Error>?
            private var timerTask: Task<Void, Never>?
            private var finished = false

            func store(_ cont: CheckedContinuation<Void, Error>) {
                var immediateCancel = false
                lock.lock()
                if finished {
                    immediateCancel = true
                } else {
                    continuation = cont
                }
                lock.unlock()
                if immediateCancel {
                    cont.resume(throwing: CancellationError())
                }
            }

            func setTimer(_ task: Task<Void, Never>) {
                var cancelNow = false
                lock.lock()
                if finished {
                    cancelNow = true
                } else {
                    timerTask = task
                }
                lock.unlock()
                if cancelNow {
                    task.cancel()
                }
            }

            func finish(returning _: Void) {
                lock.lock()
                let timer = timerTask
                timerTask = nil
                guard !finished, let cont = continuation else {
                    finished = true
                    lock.unlock()
                    timer?.cancel()
                    return
                }
                finished = true
                continuation = nil
                lock.unlock()
                timer?.cancel()
                cont.resume()
            }

            func finish(throwing error: Error) {
                lock.lock()
                let timer = timerTask
                timerTask = nil
                guard !finished, let cont = continuation else {
                    finished = true
                    lock.unlock()
                    timer?.cancel()
                    return
                }
                finished = true
                continuation = nil
                lock.unlock()
                timer?.cancel()
                cont.resume(throwing: error)
            }
        }
        let handle = MovieLoadHandle()
        let box = MovieContinuationBox()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                box.store(continuation)
                let timer = Task {
                    try? await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
                    guard !Task.isCancelled else { return }
                    handle.cancel()
                    box.finish(throwing: CocoaError(.fileReadUnknown))
                }
                box.setTimer(timer)
                let progress = provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { source, error in
                    timer.cancel()
                    do {
                        if handle.isCancelled { throw CancellationError() }
                        guard let source else { throw error ?? CocoaError(.fileReadUnknown) }
                        try enqueuer(source, { handle.isCancelled })
                        box.finish(returning: ())
                    } catch {
                        box.finish(throwing: error)
                    }
                }
                handle.setProgress(progress)
            }
        } onCancel: {
            handle.cancel()
            box.finish(throwing: CancellationError())
        }
    }

    private static func extractWebURL(from item: NSSecureCoding?) -> URL? {
        if let url = item as? URL {
            return isWebURL(url) ? url : nil
        }
        if let text = item as? String {
            return text.utf8.count <= 65_536 ? parseWebURL(from: text) : nil
        }
        if let data = item as? Data, data.count <= 65_536 {
            if let url = URL(dataRepresentation: data, relativeTo: nil, isAbsolute: true), isWebURL(url) {
                return url
            }
            if let text = String(data: data, encoding: .utf8) {
                return parseWebURL(from: text)
            }
        }
        return nil
    }

    private static func extractPlainText(from item: NSSecureCoding?) -> String? {
        let raw: String?
        if let text = item as? String {
            raw = text
        } else if let attributed = item as? NSAttributedString {
            raw = attributed.string
        } else if let data = item as? Data, data.count <= 65_536 {
            raw = String(data: data, encoding: .utf8)
        } else {
            raw = nil
        }
        guard let text = raw,
              text.utf8.count <= 8192,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return text
    }

    private static func isWebURL(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        return ["https", "http"].contains(scheme) && !(url.host?.isEmpty ?? true)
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

    private static func parseWebURL(from text: String) -> URL? {
        let trimmed = stripTrailingPunctuation(text.trimmingCharacters(in: .whitespacesAndNewlines))
        if let direct = URL(string: trimmed), isWebURL(direct) {
            return direct
        }
        guard let regex = try? NSRegularExpression(pattern: #"https?://[A-Za-z0-9\-._~:/?#\[\]@!$&'()*+,;=%]+"#, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text),
              let url = URL(string: stripTrailingPunctuation(String(text[range]))),
              isWebURL(url) else {
            return nil
        }
        return url
    }

    private static func containsHTTPURL(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("https://") || lower.contains("http://")
    }
}

import SwiftUI
import WebKit
import CryptoKit
import AVFoundation
import ImageIO
#if os(iOS)
import UIKit

@MainActor
private final class BriefKeepAlive {
    private static var activeCount = 0
    private final class Token: @unchecked Sendable {
        private let lock = NSLock()
        private var taskID: UIBackgroundTaskIdentifier = .invalid
        private var expired = false
        private var released = false

        func store(_ id: UIBackgroundTaskIdentifier) {
            var obsolete: UIBackgroundTaskIdentifier = .invalid
            lock.lock()
            if expired { obsolete = id } else { taskID = id }
            lock.unlock()
            if obsolete != .invalid { UIApplication.shared.endBackgroundTask(obsolete) }
        }

        func takeTaskID() -> UIBackgroundTaskIdentifier {
            lock.lock()
            expired = true
            let id = taskID
            taskID = .invalid
            lock.unlock()
            return id
        }

        func markReleased() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !released else { return false }
            released = true
            return true
        }
    }

    private let token = Token()

    static func begin(name: String) -> BriefKeepAlive { BriefKeepAlive(name: name) }

    private init(name: String) {
        let token = self.token
        Self.activeCount += 1
        UIApplication.shared.isIdleTimerDisabled = true
        let id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            let expiredID = token.takeTaskID()
            if expiredID != .invalid { UIApplication.shared.endBackgroundTask(expiredID) }
            Task { @MainActor [weak self] in self?.releaseIdleAndCounter(using: token) }
        }
        token.store(id)
    }

    func end() {
        let id = token.takeTaskID()
        if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
        releaseIdleAndCounter(using: token)
    }

    private func releaseIdleAndCounter(using token: Token) {
        guard token.markReleased() else { return }
        if Self.activeCount > 0 {
            Self.activeCount -= 1
            if Self.activeCount == 0 { UIApplication.shared.isIdleTimerDisabled = false }
        }
    }
}
#endif

private let briefAllowedDomains = ["feishu.cn", "larkoffice.com", "feishu.net"]

private func isBriefHostAllowed(_ host: String) -> Bool {
    briefAllowedDomains.contains { host == $0 || host.hasSuffix("." + $0) }
}

func isAllowedBriefDocumentURL(_ url: URL) -> Bool {
    guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
          parts.scheme?.lowercased() == "https",
          parts.user == nil,
          parts.password == nil,
          parts.port == nil || parts.port == 443,
          let host = parts.host?.lowercased(),
          !host.isEmpty,
          !host.hasSuffix("."),
          isBriefHostAllowed(host) else {
        return false
    }
    return ["wiki", "docx", "docs"].contains(url.pathComponents.dropFirst().first ?? "")
        && url.pathComponents.count >= 3
}

private func isAllowedBriefNavigationURL(_ url: URL) -> Bool {
    guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
          parts.scheme?.lowercased() == "https",
          parts.user == nil,
          parts.password == nil,
          parts.port == nil || parts.port == 443,
          let host = parts.host?.lowercased(),
          !host.isEmpty,
          !host.hasSuffix(".") else {
        return false
    }
    return isBriefHostAllowed(host)
}

func briefURL(_ text: String) -> URL? {
    guard let regex = try? NSRegularExpression(pattern: #"https?://[A-Za-z0-9._~:/?#\[\]@!$&'()*+,;=%-]+"#, options: [.caseInsensitive]) else {
        return nil
    }
    let range = NSRange(text.startIndex..., in: text)
    let trimSet = CharacterSet(charactersIn: ".,;:!?)']}>\"'")
    for match in regex.matches(in: text, range: range) {
        guard let r = Range(match.range, in: text) else { continue }
        var token = String(text[r])
        while let last = token.unicodeScalars.last, trimSet.contains(last) {
            token.removeLast()
        }
        if let url = URL(string: token), isAllowedBriefDocumentURL(url) {
            return url
        }
    }
    return nil
}

struct BriefReaderView: View {
    @State private var input = ""
    @State private var entry: BriefEntry?
    @State private var invalid = false
    var body: some View {
        Form {
            Section { NavigationLink("已保存的 BF 文字和清单") { SavedBriefs() }; NavigationLink("离线商单资料库") { OfflineBriefs() } }
            Section("商家分享的飞书文档") {
                TextField("粘贴 BF 链接或分享内容", text: $input, axis: .vertical)
                    .accessibilityIdentifier("briefInput")
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("读取商单") {
                    guard let url = briefURL(input) else { invalid = true; return }
                    invalid = false
                    entry = BriefEntry(url: url)
                }
                if invalid { Text("请粘贴包含飞书文档地址的分享内容。").foregroundStyle(.red) }
            }
        }
        .navigationTitle("商单 BF")
        .sheet(item: $entry) { BriefDocument(entry: $0) }
    }
}

struct BriefEntry: Identifiable {
    let id = UUID()
    let url: URL
}

struct BriefDocument: View {
    let entry: BriefEntry
    @Environment(\.dismiss) private var dismiss
    @State private var status = "正在打开飞书原页…"
    @State private var saveMessage = ""
    @State private var paragraphs: [String] = []
    @State private var showText = false
    @State private var checklist: BriefChecklistInput?
    @State private var documentURL: URL?
    @State private var refresh = 0
    @State private var inspect = 0
    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 8) {
                Text(status).font(.footnote).accessibilityIdentifier("briefStatus")
                Text("核对范围为当前可见文档。折叠内容、原件一致性和外链内容待核实。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("重新读取") { saveMessage = ""; inspect += 1 }
                    Spacer()
                    Button("拍摄清单") {
                        if let documentURL { checklist = BriefChecklistInput(url: documentURL, lines: paragraphs, verification: status) }
                    }.disabled(paragraphs.isEmpty || documentURL == nil)
                    Spacer()
                    Button("查看提取文字") { showText = true }.disabled(paragraphs.isEmpty)
                }.font(.subheadline)
                if let documentURL, !paragraphs.isEmpty {
                    Button("保存文字与清单到资料库") {
                        do { try SavedBriefs.save(url: documentURL, lines: paragraphs, summary: status); saveMessage = "已保存到资料库。" } catch { saveMessage = "保存失败：" + error.localizedDescription }
                    }.font(.caption)
                    if !saveMessage.isEmpty { Text(saveMessage).font(.caption) }
                }
                Divider()
                BriefPage(url: entry.url, refresh: refresh, inspect: inspect, status: $status, paragraphs: $paragraphs, documentURL: $documentURL)
            }.padding(.horizontal)
            .navigationTitle("BF 原页").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { Button("重新打开") { saveMessage = ""; refresh += 1 } }
            }
            .sheet(item: $checklist) { BriefChecklist(input: $0) }
            .sheet(isPresented: $showText) {
                NavigationStack {
                    ScrollView { Text(paragraphs.joined(separator: "\n\n")).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding() }
                        .navigationTitle("提取文字").navigationBarTitleDisplayMode(.inline)
                        .toolbar { Button("完成") { showText = false } }
                }
            }
        }
    }
}

private struct BriefPage: UIViewRepresentable {
    let url: URL
    let refresh: Int
    let inspect: Int
    @Binding var status: String
    @Binding var paragraphs: [String]
    @Binding var documentURL: URL?
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        config.defaultWebpagePreferences.preferredContentMode = .desktop
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        if isAllowedBriefNavigationURL(url) {
            view.load(URLRequest(url: url))
        }
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {
        let c = context.coordinator
        c.parent = self
        if c.lastRefresh != refresh {
            c.lastRefresh = refresh
            if isAllowedBriefNavigationURL(url) {
                view.load(URLRequest(url: url))
            }
        } else if c.lastInspect != inspect {
            c.lastInspect = inspect
            DispatchQueue.main.async { [weak c, weak view] in
                guard let c, let view else { return }
                c.read(view)
            }
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var parent: BriefPage
        var lastRefresh = 0
        var lastInspect = 0
        var generation = 0
        init(_ parent: BriefPage) { self.parent = parent }
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil,
               let target = navigationAction.request.url,
               isAllowedBriefNavigationURL(target) {
                webView.load(navigationAction.request)
            }
            return nil
        }
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let target = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            if navigationAction.targetFrame?.isMainFrame == false {
                if target.absoluteString == "about:blank" {
                    decisionHandler(.allow)
                    return
                }
                if let parts = URLComponents(url: target, resolvingAgainstBaseURL: false),
                   parts.scheme?.lowercased() == "https",
                   parts.user == nil,
                   parts.password == nil,
                   parts.port == nil || parts.port == 443 {
                    decisionHandler(.allow)
                } else {
                    decisionHandler(.cancel)
                }
                return
            }
            guard isAllowedBriefNavigationURL(target) else {
                parent.status = "已拦截非飞书域外链跳转，当前文档内容已保留。"
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
        func webView(_ view: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            generation += 1
            parent.paragraphs = []
            parent.status = "正在打开页面…"
        }
        func webView(_ view: WKWebView, didCommit navigation: WKNavigation!) { read(view) }
        func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) { read(view) }
        func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }
        func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            generation += 1
            parent.status = "页面渲染中断，正在自动刷新…"
            if isAllowedBriefNavigationURL(parent.url) {
                webView.load(URLRequest(url: parent.url))
            }
        }
        private func failed(_ error: Error) {
            guard (error as NSError).code != NSURLErrorCancelled else { return }
            generation += 1
            parent.paragraphs = []
            parent.status = "页面读取失败，请检查网络后重新打开。"
        }
        func read(_ view: WKWebView, attempt: Int = 0) {
            generation += 1
            let token = generation
            guard let current = view.url, isAllowedBriefDocumentURL(current) else {
                parent.paragraphs = []
                parent.status = "等待打开飞书文档。如需登录，请在原页完成。"
                return
            }
            view.evaluateJavaScript(Self.script) { [weak self, weak view] value, _ in
                guard let self, let view, self.generation == token else { return }
                guard let data = value as? [String: Any], let lines = data["lines"] as? [String], !lines.isEmpty,
                      let tables = data["tables"] as? Int, let images = data["images"] as? Int, let files = data["files"] as? Int else {
                    self.parent.paragraphs = []
                    self.parent.status = "尚未读到文档结构。请确认原页已打开且有查看权限。"
                    if attempt < 12 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self, weak view] in
                            guard let self, let view, self.generation == token else { return }
                            self.read(view, attempt: attempt + 1)
                        }
                    }
                    return
                }
                self.parent.documentURL = current
                self.parent.paragraphs = lines
                self.parent.status = "当前读到文字块 \(lines.count) 个、表格 \(tables) 张、图片 \(images) 处、附件 \(files) 个。完整性待核实。"
                let cells = data["cells"] as? Int ?? 0
                let folds = data["folds"] as? Int ?? 0
                self.parent.status += "\n单元格 \(cells) 个，检测到折叠标记 \(folds) 处。采集于 " + Date().formatted(date: .abbreviated, time: .shortened) + "；文档版本及最后编辑时间未核实。"
            }
        }
        static let script = """
        (() => {
          const root = window.PageMain?.blockManager?.rootBlockModel;
          if (!root?.children?.length) return null;
          const out = {lines: [], tables: 0, images: 0, files: 0, cells: 0, folds: 0};
          function visit(node) {
            const type = node.snapshot?.type || node.type;
            const text = node.zoneState?.allText;
            if (typeof text === 'string' && text.trim()) out.lines.push(text);
            if (type === 'table_cell') out.cells++;
            if (node.snapshot?.folded === true || node.snapshot?.collapsed === true) out.folds++;
            if (type === 'table') out.tables++;
            if (type === 'image') out.images++;
            if (type === 'file') out.files++;
            for (const child of node.children || []) visit(child);
          }
          visit(root);
          return out;
        })()
        """
    }
}

private struct BriefChecklistInput: Identifiable {
    let id = UUID()
    let url: URL
    let lines: [String]
    var verification = "原件完整性待核实。"
}

private enum BriefCategory: String, CaseIterable {
    case restrictions = "红线提示", shots = "拍摄要求", speech = "口播要求", other = "其余原文"

    static func classify(_ text: String) -> Self {
        if BriefRuleSettings.matches(text, category: .restrictions) { return .restrictions }
        if ["不要", "不能", "禁止", "不得", "切勿", "严禁", "避免"].contains(where: text.contains) { return .restrictions }
        if BriefRuleSettings.matches(text, category: .speech) { return .speech }
        if ["必提", "口播", "话术", "要说", "必须提"].contains(where: text.contains) { return .speech }
        if BriefRuleSettings.matches(text, category: .shots) { return .shots }
        if ["必拍", "画面", "入镜", "镜头", "拍摄", "构图", "特写"].contains(where: text.contains) { return .shots }
        return .other
    }
}

private struct BriefChecklist: View {
    struct Row: Identifiable {
        let id: String
        let text: String
        let index: Int
        let category: BriefCategory
    }
    @Environment(\.dismiss) private var dismiss
    @State private var source: Row?
    @State private var checked: Set<String>
    private let key: String
    private let verification: String
    private let original: [String]
    private let rows: [Row]
    private let embedded: Bool

    init(input: BriefChecklistInput, embedded: Bool = false) {
        self.embedded = embedded
        key = "brief-checklist.v1." + (input.url.host?.lowercased() ?? "") + input.url.path
        var occurrences = [String: Int]()
        verification = input.verification
        original = input.lines
        rows = input.lines.enumerated().flatMap { index, text -> [Row] in
            let hash = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
            occurrences[hash, default: 0] += 1
            let id = hash + "-" + String(occurrences[hash]!)
            let parts = text.components(separatedBy: CharacterSet(charactersIn: "，,；;。")).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            let categories = parts.map(BriefCategory.classify)
            let distinct = Set(categories.filter { $0 != .other })
            guard distinct.count > 1 else {
                return [Row(id: id, text: text, index: index, category: .classify(text))]
            }
            return parts.enumerated().map { n, part in
                Row(id: id + "-" + String(n), text: part, index: index, category: categories[n])
            }
        }
        _checked = State(initialValue: Set(UserDefaults.standard.stringArray(forKey: key) ?? []))
    }

    var body: some View {
        if embedded {
            checklistContent
        } else {
            NavigationStack {
                checklistContent
                    .toolbar { Button("完成") { dismiss() } }
            }
        }
    }

    private var checklistContent: some View {
        List {
            Text(verification).foregroundStyle(.orange)
            Text("按原文关键词整理，参考话术和示例也可能入选。可在“其余原文”逐段核对。")
                .font(.footnote).foregroundStyle(.secondary)
            NavigationLink("登记此商单账款") { LedgerView(projectName: rows.first?.text) }
            NavigationLink("生成拍摄指南与分镜") {
                let selected = rows.filter { $0.category != .other }
                let guide = selected.map { $0.category.rawValue + " · " + $0.text }.joined(separator: "\n")
                let shots = selected.compactMap { row -> Shot? in
                    guard row.category == .shots || row.category == .speech else { return nil }
                    let text = row.text
                    if text.range(of: #"^\s*(?:[一二三四五六七八九十0-9]+[、.．）)]\s*)?(?:拍摄内容要求|拍摄要求|开头话术参考|结尾话术参考|口播要求|副片形式参考)[：:。]?\s*$"#, options: .regularExpression) != nil { return nil }
                    if text.contains("指定购买"), !["同框","合拍","入镜","展示","特写"].contains(where: text.contains) { return nil }
                    return Shot(frame: row.category == .shots ? row.text : "", speech: row.category == .speech ? row.text : "", scale: ShotScene(frame: row.category == .shots ? text : "", speech: row.category == .speech ? text : "").scale)
                }
                ShotLibrary(seed: ShotPlan(title: rows.first?.text ?? "商单拍摄", shots: shots, guide: guide, verification: verification))
            }
            ForEach(BriefCategory.allCases, id: \.self) { category in
                let items = rows.filter { $0.category == category }
                if !items.isEmpty {
                    Section(category.rawValue) {
                        ForEach(items) { row in
                            HStack(alignment: .top) {
                                Button {
                                    if !checked.insert(row.id).inserted { checked.remove(row.id) }
                                    UserDefaults.standard.set(Array(checked), forKey: key)
                                } label: {
                                    Image(systemName: checked.contains(row.id) ? "checkmark.circle.fill" : "circle")
                                        .frame(width: 44, height: 44)
                                }
                                .buttonStyle(.borderless)
                                .accessibilityIdentifier("brief-check-" + String(row.index))
                                .accessibilityLabel("核对第\(row.index + 1)段")
                                .accessibilityValue(checked.contains(row.id) ? "已核对" : "待核对")
                                Button { source = row } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(row.text).foregroundStyle(.primary)
                                        Text("查看原文第\(row.index + 1)段").font(.caption)
                                    }
                                }.buttonStyle(.borderless)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("拍摄清单").navigationBarTitleDisplayMode(.inline)
        .sheet(item: $source) { row in
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(max(0, row.index - 1)...min(original.count - 1, row.index + 1), id: \.self) { index in
                            VStack(alignment: .leading) {
                                Text("原文第\(index + 1)段").font(.caption)
                                Text(original[index]).textSelection(.enabled)
                            }.padding(8).background(index == row.index ? Color.yellow.opacity(0.18) : .clear)
                        }
                    }.padding()
                }.navigationTitle("原文上下文").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("返回清单") { source = nil } }
            }
        }
    }
}

struct BriefRuleSettings: View {
    @AppStorage("bf.rules.url") private var address = ""
    @State private var message = ""
    @State private var updating = false
    fileprivate static func matches(_ text: String, category: BriefCategory) -> Bool {
        let terms = UserDefaults.standard.dictionary(forKey: "bf.rules.terms")?[category.rawValue] as? [String] ?? []
        return terms.contains(where: text.contains)
    }
    var body: some View {
        Form {
            Section("自定义 BF 分类规则") {
                TextField("规则 JSON 的 HTTPS 地址", text: $address).textInputAutocapitalization(.never).autocorrectionDisabled()
                Text("以红线提示、拍摄要求、口播要求为键，每项填写关键词数组。读取成功后保存在本机。").font(.caption)
                Button(updating ? "正在更新规则…" : "更新云端规则") {
                    guard !updating else { return }
                    updating = true
                    Task {
                        defer { updating = false }
                        await update()
                    }
                }.disabled(updating)
                Button("清除自定义规则", role: .destructive) {
                    UserDefaults.standard.removeObject(forKey: "bf.rules.url")
                    UserDefaults.standard.removeObject(forKey: "bf.rules.terms")
                    address = ""
                    message = "已恢复本机默认规则。"
                }.disabled(updating)
                if !message.isEmpty { Text(message) }
            }
        }.navigationTitle("解析规则")
    }
    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private func update() async {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: trimmed),
              parts.scheme?.lowercased() == "https",
              parts.user == nil,
              parts.password == nil,
              parts.port == nil || parts.port == 443,
              let host = parts.host, !host.isEmpty,
              let url = parts.url else {
            message = "请填写无凭据的标准 HTTPS 地址"
            return
        }
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        do {
            let maxBytes = 65_536
            var request = URLRequest(url: url)
            request.timeoutInterval = 15
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse,
                  http.statusCode == 200,
                  http.url?.scheme?.lowercased() == "https",
                  http.expectedContentLength <= Int64(maxBytes) else {
                throw CocoaError(.fileReadUnknown)
            }
            var data = Data()
            data.reserveCapacity(min(Int(max(0, http.expectedContentLength)), maxBytes))
            for try await byte in bytes {
                data.append(byte)
                if data.count > maxBytes {
                    throw CocoaError(.fileReadUnknown)
                }
            }
            let rules = try JSONDecoder().decode([String:[String]].self, from: data)
            let allowed = Set([BriefCategory.restrictions, .shots, .speech].map(\.rawValue))
            guard !rules.isEmpty, Set(rules.keys).isSubset(of: allowed), rules.values.allSatisfy({ $0.count <= 200 && $0.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.count <= 80 } }) else { throw CocoaError(.fileReadCorruptFile) }
            UserDefaults.standard.set(rules, forKey: "bf.rules.terms"); message = "规则已更新，重新打开拍摄清单后生效。"
        } catch { message = "更新失败，继续使用本机规则。" }
    }
}

private struct OfflineManifest: Codable {
    struct Asset: Codable { let name: String; let sha256: String; let bytes: Int? }
    let title: String
    let files: [Asset]
}
private struct ArchivedBrief: Identifiable {
    let id: URL
    let title: String
}
struct OfflineBriefs: View {
    @State private var choosing = false
    @State private var folderMode = false
    @State private var rows: [ArchivedBrief] = []
    @State private var active: ArchivedBrief?
    @State private var busy = false
    @State private var message = ""
    nonisolated private static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("OfflineBriefs")
    }
    var body: some View {
        List {
            Button("导入离线 BF 资料包") { folderMode = false; choosing = true }.disabled(busy)
            Button("从文件导入离线 BF 文件夹") { folderMode = true; choosing = true }.disabled(busy)
            Text("导入含 manifest.json 的资料包。文件指纹只核对包内完整性，外链和商家原件仍需另行核实。").font(.caption)
            if busy { ProgressView("正在核对文件…") }
            if !message.isEmpty { Text(message) }
            ForEach(rows) { row in Button(row.title) { active = row } }
                .onDelete(perform: deleteBriefs)
        }.navigationTitle("离线商单资料库").onAppear { reload() }
        .fileImporter(isPresented: $choosing, allowedContentTypes: folderMode ? [.folder] : [.data]) { result in
            switch result {
            case .success(let folder):
                guard !busy else { return }
                busy = true
                Task {
                    #if os(iOS)
                    let keepAlive = BriefKeepAlive.begin(name: "VideoScribeOfflineBriefImport")
                    defer {
                        keepAlive.end()
                        busy = false
                    }
                    #else
                    defer { busy = false }
                    #endif
                    do { try await Task.detached(priority: .utility) { try Self.store(folder) }.value; reload(); message = "已校验并保存到本机" }
                    catch is CancellationError { reload() }
                    catch { message = "导入失败：" + error.localizedDescription }
                }
            case .failure(let error):
                guard (error as NSError).code != NSUserCancelledError else { return }
                message = "选择文件失败：" + error.localizedDescription
            }
        }.sheet(item: $active) { row in NavigationStack { OfflineAuditReader(folder: row.id).navigationTitle(row.title).navigationBarTitleDisplayMode(.inline).toolbar { Button("完成") { active = nil } } } }
    }
    private func deleteBriefs(at offsets: IndexSet) {
        guard !busy else { return }
        for index in offsets {
            let dir = rows[index].id
            try? FileManager.default.removeItem(at: dir)
            if active?.id == dir { active = nil }
        }
        reload()
    }
    private func reload() {
        let fm = FileManager.default
        if !busy, let entries = try? fm.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: nil, options: [.skipsSubdirectoryDescendants]) {
            for entry in entries {
                let name = entry.lastPathComponent
                if name.hasPrefix(".") && UUID(uuidString: String(name.dropFirst())) != nil {
                    try? fm.removeItem(at: entry)
                }
            }
        }
        let dirs = (try? fm.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        rows = dirs.compactMap { dir in
            guard let bytes = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")), let m = try? JSONDecoder().decode(OfflineManifest.self, from: bytes) else { return nil }
            return ArchivedBrief(id: dir, title: m.title)
        }.sorted { $0.title < $1.title }
    }
    nonisolated private static func store(_ folder: URL) throws {
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let maxFileBytes = 500 * 1024 * 1024
        let maxTotalBytes = 1024 * 1024 * 1024
        var totalBytes = 0
        let directory = try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
        let handle = directory ? nil : try FileHandle(forReadingFrom: folder)
        defer { try? handle?.close() }
        let manifestURL = folder.appendingPathComponent("manifest.json")
        let data: Data
        if let handle {
            guard try handle.read(upToCount: 8) == Data("BFPACK01".utf8), let prefix = try handle.read(upToCount: 4), prefix.count == 4 else { throw CocoaError(.fileReadCorruptFile) }
            let size = prefix.reduce(0) { $0 * 256 + Int($1) }
            guard size > 0, size <= 1048576, let bytes = try handle.read(upToCount:size), bytes.count == size else { throw CocoaError(.fileReadCorruptFile) }
            data = bytes
        } else {
            guard try manifestURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw CocoaError(.fileReadCorruptFile) }
            data = try Data(contentsOf: manifestURL)
        }
        guard data.count <= 1048576 else { throw CocoaError(.fileReadCorruptFile) }
        let m = try JSONDecoder().decode(OfflineManifest.self, from: data)
        let names = m.files.map(\.name)
        guard !m.title.isEmpty, names.contains("index.html"), Set(names).count == names.count else { throw CocoaError(.fileReadCorruptFile) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let tmp = root.appendingPathComponent("." + UUID().uuidString)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: tmp) }
        for f in m.files {
            try Task.checkCancellation()
            guard f.name == "index.html" || f.name.range(of: #"^[0-9]+\.(png|mp4)$"#, options: .regularExpression) != nil else { throw CocoaError(.fileReadCorruptFile) }
            let expectedHash = f.sha256.lowercased()
            guard expectedHash.count == 64 else { throw CocoaError(.fileReadCorruptFile) }
            let src = folder.appendingPathComponent(f.name), dst = tmp.appendingPathComponent(f.name)
            if let handle {
                guard var remaining = f.bytes, remaining >= 0, remaining <= maxFileBytes, totalBytes + remaining <= maxTotalBytes else { throw CocoaError(.fileReadCorruptFile) }
                totalBytes += remaining
                guard fm.createFile(atPath:dst.path,contents:nil) else { throw CocoaError(.fileWriteUnknown) }
                let output = try FileHandle(forWritingTo:dst)
                defer { try? output.close() }
                while remaining > 0 {
                    try Task.checkCancellation()
                    guard let chunk = try handle.read(upToCount:min(remaining,1048576)), !chunk.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                    try output.write(contentsOf:chunk); remaining -= chunk.count
                }
            } else {
                let flags = try src.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
                guard flags.isRegularFile == true, flags.isSymbolicLink != true,
                      let size = flags.fileSize, size >= 0, size <= maxFileBytes, totalBytes + size <= maxTotalBytes else { throw CocoaError(.fileReadCorruptFile) }
                totalBytes += size
                try fm.copyItem(at: src, to: dst)
            }
            let checkHandle = try FileHandle(forReadingFrom: dst)
            defer { try? checkHandle.close() }
            var hasher = SHA256()
            var hashedBytes = 0
            while let chunk = try checkHandle.read(upToCount: 1_048_576), !chunk.isEmpty {
                try Task.checkCancellation()
                hashedBytes += chunk.count
                if hashedBytes > maxFileBytes { throw CocoaError(.fileReadCorruptFile) }
                hasher.update(data: chunk)
            }
            let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            guard digest == expectedHash else { throw CocoaError(.fileReadCorruptFile) }
        }
        if let handle, let tail = try handle.read(upToCount:1), !tail.isEmpty { throw CocoaError(.fileReadCorruptFile) }
        try data.write(to: tmp.appendingPathComponent("manifest.json"))
        let target = root.appendingPathComponent(SHA256.hash(data: data).map { String(format:"%02x",$0) }.joined())
        if !fm.fileExists(atPath: target.path) { try fm.moveItem(at: tmp, to: target) }
    }
}
private struct OfflineDocument: UIViewRepresentable {
    let folder: URL
    let onError: (String) -> Void
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "OfflineBriefNoNetwork",
            encodedContentRuleList: #"[{"trigger":{"url-filter":"^https?:"},"action":{"type":"block"}}]"#
        ) { rule, error in
            DispatchQueue.main.async {
                if let rule {
                    view.configuration.userContentController.add(rule)
                    context.coordinator.rulesReady = true
                    context.coordinator.loadIndex(in: view)
                } else {
                    context.coordinator.onError("离线安全规则初始化失败：" + (error?.localizedDescription ?? "未知错误"))
                }
            }
        }
        return view
    }
    func makeCoordinator() -> Delegate { Delegate(folder: folder, onError: onError) }
    final class Delegate: NSObject, WKNavigationDelegate {
        var folder: URL
        var onError: (String) -> Void
        var rulesReady = false
        init(folder: URL, onError: @escaping (String) -> Void) {
            self.folder = folder
            self.onError = onError
        }
        func loadIndex(in view: WKWebView) {
            let indexURL = folder.appendingPathComponent("index.html")
            guard FileManager.default.fileExists(atPath: indexURL.path) else {
                onError("未找到离线文档入口 index.html")
                return
            }
            view.loadFileURL(indexURL, allowingReadAccessTo: folder)
        }
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let target = action.request.url, target.isFileURL else {
                decisionHandler(.cancel)
                return
            }
            let rootPath = folder.standardizedFileURL.resolvingSymlinksInPath().path
            let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
            let targetPath = target.standardizedFileURL.resolvingSymlinksInPath().path
            decisionHandler((targetPath == rootPath || targetPath.hasPrefix(rootPrefix)) ? .allow : .cancel)
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            if rulesReady {
                loadIndex(in: webView)
            }
        }
    }
    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.onError = onError
        if context.coordinator.folder != folder {
            context.coordinator.folder = folder
            if context.coordinator.rulesReady {
                context.coordinator.loadIndex(in: view)
            }
        }
    }
}

private struct SavedBrief: Identifiable, Codable {
    let url: URL
    let lines: [String]
    let summary: String
    let date: Date
    var id: String { url.absoluteString + String(date.timeIntervalSinceReferenceDate) }
}
struct SavedBriefs: View {
    @State private var rows: [SavedBrief] = []
    @State private var error = ""
    private static var file: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("brief-text-v1.json")
    }
    private static func load() throws -> [SavedBrief] {
        guard FileManager.default.fileExists(atPath:file.path) else { return [] }
        return try JSONDecoder().decode([SavedBrief].self, from: Data(contentsOf:file))
    }
    private static func write(_ rows: [SavedBrief]) throws {
        try FileManager.default.createDirectory(at:file.deletingLastPathComponent(), withIntermediateDirectories:true)
        try JSONEncoder().encode(rows).write(to:file, options:[.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
    static func save(url: URL, lines: [String], summary: String) throws {
        let item = SavedBrief(url: url, lines: lines, summary: summary, date: Date())
        var existing = try load()
        existing.removeAll { $0.url == url && $0.lines == lines }
        try write([item] + existing)
    }
    var body: some View {
        List {
            if rows.isEmpty { Text(error.isEmpty ? "读取商单后，可将文字与清单保存到本机。" : error) }
            else if !error.isEmpty { Text(error).font(.footnote).foregroundStyle(.red) }
            ForEach(rows) { row in
                NavigationLink { BriefChecklist(input:BriefChecklistInput(url:row.url,lines:row.lines,verification:row.summary), embedded: true) } label: {
                    VStack(alignment:.leading) {
                        Text(row.lines.first ?? "商单 BF").lineLimit(2)
                        Text(row.date.formatted() + " · 本机文字快照").font(.caption)
                        Text(row.summary).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }.onDelete(perform: deleteRows)
        }.navigationTitle("商单记录").onAppear {
            do { rows = try Self.load(); error = "" } catch let e { error = e.localizedDescription }
        }
    }
    private func deleteRows(at offsets: IndexSet) {
        guard error.isEmpty else { return }
        var updated = rows
        updated.remove(atOffsets: offsets)
        do {
            try Self.write(updated)
            rows = updated
        } catch let e {
            error = e.localizedDescription
        }
    }
}

private struct OfflineAuditReader: View {
    let folder: URL
    @State private var status = ""
    @State private var running = false
    @State private var job: Task<Void, Never>?
    var body: some View {
        VStack(alignment: .leading) {
            Button(running ? "正在逐项核对…" : "检查离线图片和视频") {
                guard !running else { return }
                job = Task { await inspect() }
            }.disabled(running).padding(.horizontal)
            if !status.isEmpty { Text(status).font(.caption).padding(.horizontal).accessibilityIdentifier("offlineAudit") }
            OfflineDocument(folder: folder) { ruleError in
                status = ruleError
            }
        }.onDisappear { job?.cancel() }
    }
    private func inspect() async {
        status = ""
        running = true
        #if os(iOS)
        let keepAlive = BriefKeepAlive.begin(name: "VideoScribeOfflineBriefAudit")
        defer {
            keepAlive.end()
            running = false
        }
        #else
        defer { running = false }
        #endif
        do {
            let manifest = try JSONDecoder().decode(OfflineManifest.self, from: Data(contentsOf: folder.appendingPathComponent("manifest.json")))
            let png = manifest.files.filter { $0.name.hasSuffix(".png") }
            let videos = manifest.files.filter { $0.name.hasSuffix(".mp4") }
            var pictures = 0, readable = 0, failed = [String]()
            for f in png + videos {
                try Task.checkCancellation()
                let url = folder.appendingPathComponent(f.name)
                if f.name.hasSuffix(".png") {
                    let ok = await Task.detached(priority: .utility) {
                        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
                        return CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) != nil
                    }.value
                    try Task.checkCancellation()
                    if ok { pictures += 1 } else { failed.append(f.name) }
                } else {
                    do { try await Self.decodeMedia(url); readable += 1 } catch is CancellationError { throw CancellationError() } catch { failed.append(f.name) }
                }
                status = "图片 \(pictures)/\(png.count)，视频 \(readable)/\(videos.count)"
            }
            status += failed.isEmpty ? "。文件读取完成，原件一致性见逐项记录。" : "。未通过：" + failed.joined(separator:"、")
        } catch is CancellationError { } catch { status = "核验失败：" + error.localizedDescription }
    }
    nonisolated private static func decodeMedia(_ url: URL) async throws {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.load(.tracks).filter { $0.mediaType == .video || $0.mediaType == .audio }
        guard tracks.contains(where: { $0.mediaType == .video }) else { throw CocoaError(.fileReadCorruptFile) }
        for track in tracks {
            let span = try await track.load(.timeRange)
            let reader = try AVAssetReader(asset:asset)
            let settings: [String:Any] = track.mediaType == .audio ? [AVFormatIDKey:kAudioFormatLinearPCM] : [kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            let output = AVAssetReaderTrackOutput(track:track,outputSettings:settings)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { throw CocoaError(.fileReadCorruptFile) }
            reader.add(output)
            guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
            var end = -Double.infinity
            while let sample = output.copyNextSampleBuffer() {
                if Task.isCancelled { reader.cancelReading(); throw CancellationError() }
                let duration = CMSampleBufferGetDuration(sample).seconds
                end = max(end,CMSampleBufferGetPresentationTimeStamp(sample).seconds + (duration.isFinite ? duration : 0))
            }
            guard reader.status == .completed, end.isFinite, span.end.seconds.isFinite, end >= span.end.seconds - 0.12 else { throw CocoaError(.fileReadCorruptFile) }
        }
    }
}

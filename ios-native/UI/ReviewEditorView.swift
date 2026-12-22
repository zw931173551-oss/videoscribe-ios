import AVFoundation
import AVKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ReviewPlayback: ObservableObject {
    @Published private(set) var time = 0.0
    @Published private(set) var duration = 0.0
    @Published private(set) var playing = false
    @Published private(set) var player: AVPlayer?
    private var observation: ReviewTimeObservation?
    nonisolated(unsafe) private var endObserver: NSObjectProtocol?
    private var seeking = false
    private var seekGeneration = 0
    private var atEnd = false
    private var source: URL?

    deinit {
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
    }

    func load(_ url: URL?) {
        if source == url { return }
        observation = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        seekGeneration += 1; seeking = false; atEnd = false
        player?.pause(); source = url; time = 0; duration = 0; playing = false
        guard let url else { player = nil; return }
        let new = AVPlayer(url: url); player = new
        if let item = new.currentItem {
            endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.source == url else { return }
                    self.playing = false
                    self.atEnd = true
                    if self.duration > 0 { self.time = self.duration }
                }
            }
        }
        observation = ReviewTimeObservation(player: new) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.source == url, !self.seeking else { return }
                let isPlaying = new.rate > 0
                self.playing = isPlaying
                guard isPlaying else { return }
                let seconds = time.seconds
                if seconds.isFinite {
                    self.time = max(0, seconds)
                    self.atEnd = self.duration > 0 && self.time >= self.duration - 0.05
                }
            }
        }
        Task {
            if let value = try? await new.currentItem?.asset.load(.duration), source == url, value.seconds.isFinite { duration = max(0, value.seconds) }
        }
    }
    private func activateAudioSession() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
    }
    func syncCurrentTime() {
        guard let player else { return }
        let seconds = player.currentTime().seconds
        if seconds.isFinite {
            time = min(max(0, seconds), duration > 0 ? duration : max(0, seconds))
            atEnd = duration > 0 && time >= duration - 0.05
        }
        playing = player.rate > 0
    }
    func seek(_ seconds: Double, play: Bool? = nil) {
        guard let player else { return }
        let target = min(max(0, seconds), duration > 0 ? duration : max(0, seconds))
        time = target
        atEnd = duration > 0 && target >= duration - 0.05 && play != true
        seeking = true
        seekGeneration += 1
        let generation = seekGeneration
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in if self?.seekGeneration == generation { self?.seeking = false } }
        }
        if let play {
            if play {
                activateAudioSession()
                atEnd = false
                player.play()
            } else {
                player.pause()
            }
            playing = play
        }
    }
    func toggle() {
        guard let player else { return }
        if playing {
            player.pause()
            playing = false
        } else if atEnd || (duration > 0 && time >= duration - 0.05) {
            seek(0, play: true)
        } else {
            activateAudioSession()
            player.play()
            playing = true
        }
    }
    func pause() { player?.pause(); playing = false }

}

private final class ReviewTimeObservation {
    let player: AVPlayer
    let token: Any
    init(player: AVPlayer, callback: @escaping @Sendable (CMTime) -> Void) {
        self.player = player
        token = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main, using: callback)
    }
    deinit { player.removeTimeObserver(token) }
}

struct ReviewEditorView: View {
    @ObservedObject var model: VideoToolModel
    @ObservedObject var library: TranscriptLibrary
    let save: (TranscriptResult) -> Void
    let saveTextOnly: (TranscriptResult) -> Void
    let export: (String, String) -> Void
    let selectMedia: () -> Void
    let frameAction: (Double) -> Void
    let subtitleAction: () -> Void
    let audioAction: () -> Void
    var rewriteAction: ((String) -> Void)? = nil
    var teleprompterAction: ((String) -> Void)? = nil
    @State private var searching = false
    @State private var searchText = ""
    @State private var searchIndex = 0
    @FocusState private var searchFocused: Bool
    private var compactControls: Bool { editing != nil || searchFocused }
    @StateObject private var playback = ReviewPlayback()
    @State private var editing: TranscriptSegment?
    @State private var editingTranscriptID: UUID?
    @State private var editingChanged = false
    @State private var editingText = ""
    @State private var editDebounceTask: Task<Void, Never>?
    @State private var retryTask: Task<Void, Never>?
    @State private var showingBrandLexicon = false
    @FocusState private var focusedEditor: UUID?
    @State private var selected: UUID?
    @State private var scrubbing = false
    @State private var scrubTime = 0.0
    @State private var fullscreen = false
    @State private var showInlineVideo = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var textSize
    private let coral = Color(red: 0.21, green: 0.23, blue: 0.55)
    private var segments: [TranscriptSegment] { model.result?.segments ?? [] }
    private var current: UUID? { selected ?? ReviewTimeline.activeID(at: playback.time, segments: segments) }
    private var currentSegment: TranscriptSegment? { segments.first { $0.id == current } }
    private var matches: [TranscriptSegment] {
        searchText.isEmpty ? [] : segments.filter { $0.text.localizedStandardContains(searchText) }
    }
    private var plainLines: [String] {
        guard segments.isEmpty, let text = model.result?.transcript else { return [] }
        return text.components(separatedBy: .newlines)
    }
    private var plainMatches: [Int] {
        guard !searchText.isEmpty else { return [] }
        let lines = plainLines
        return lines.indices.filter { lines[$0].localizedStandardContains(searchText) }
    }
    private var matchCount: Int { segments.isEmpty ? plainMatches.count : matches.count }

    var body: some View {
        VStack(spacing: compactControls ? 4 : 10) {
            if let result = model.result {
                if !compactControls, let player = playback.player {
                    VStack(spacing: 0) {
                        if let url = model.videoURL, UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) != true,
                           !textSize.isAccessibilitySize || showInlineVideo {
                            ReviewVideoSurface(player: player).frame(height: textSize.isAccessibilitySize ? 88 : 175).clipped()
                        }
                        HStack(spacing: 9) {
                            Button { playback.toggle() } label: {
                                Image(systemName: playback.playing ? "pause.fill" : "play.fill")
                                    .frame(width: 44, height: 44)
                            }
                                .accessibilityLabel(playback.playing ? "暂停" : "播放")
                            Text(clock(scrubbing ? scrubTime : playback.time)).font(.caption.monospacedDigit()).accessibilityIdentifier("playbackTime")
                            ReviewScrubber(value: Binding(get: { scrubbing ? scrubTime : playback.time }, set: { scrubTime = $0 }), duration: max(playback.duration, 0.001), onEditingChanged: { changing, seconds in
                                if changing { scrubTime = seconds; scrubbing = true }
                                else { scrubbing = false; selected = nil; playback.seek(seconds) }
                            }).accessibilityIdentifier("playbackSlider").accessibilityLabel("视频进度")
                            Text(clock(playback.duration)).font(.caption.monospacedDigit()).accessibilityIdentifier("playbackDuration")
                            if let url = model.videoURL, UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) != true {
                            Button { fullscreen = true } label: {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .frame(width: 44, height: 44)
                            }.accessibilityLabel("全屏播放")
                            }
                        }.padding(.horizontal, 8).foregroundStyle(.white).tint(.white).background(.black.opacity(0.88))
                    }.clipShape(RoundedRectangle(cornerRadius: 14))
                } else if compactControls {
                    HStack {
                        Image(systemName: "pause.circle")
                        Text(clock(playback.time) + " / " + clock(playback.duration)).monospacedDigit()
                        Spacer()
                        Text("逐段校对")
                    }.font(.caption).foregroundStyle(.secondary)
                } else if editing == nil {
                    Button { selectMedia() } label: { Label("关联原视频，启用时间定位", systemImage: "video.badge.plus").frame(maxWidth: .infinity).padding(18) }
                        .background(.white, in: RoundedRectangle(cornerRadius: 14))
                }
                if !compactControls {
                HStack {
                    if textSize.isAccessibilitySize {
                        Image(systemName: "square.and.pencil").accessibilityLabel("全文 · 逐段校对")
                    } else {
                        Label("全文 · 逐段校对", systemImage: "square.and.pencil").font(.headline)
                    }
                    Spacer()
                        Button {
                            searching.toggle()
                            if searching {
                                finishEditing()
                                playback.pause()
                                searchText = ""
                                searchIndex = 0
                                searchFocused = true
                            } else {
                                searchFocused = false
                                searchText = ""
                                searchIndex = 0
                            }
                        } label: { Image(systemName: "magnifyingglass").frame(minWidth: 44, minHeight: 44) }
                            .accessibilityLabel("搜索全文")
                        if let url = model.videoURL, UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true {
                            Menu {
                                if textSize.isAccessibilitySize {
                                    Button(showInlineVideo ? "收起画面" : "显示画面") { showInlineVideo.toggle() }
                                }
                                Button("识别当前帧") { playback.pause(); frameAction(playback.time) }
                                Button("视频去字幕") { playback.pause(); subtitleAction() }
                                Button("提取视频音频") { playback.pause(); audioAction() }
                            } label: { Image(systemName: "film.stack").frame(minWidth: 44, minHeight: 44) }.accessibilityLabel("处理原视频")
                        }
                    VStack(spacing: 2) {
                        Text("\(segments.count) 个片段").font(.caption).accessibilityIdentifier("segmentCount")
                        Text("\(result.transcript.count) 字").font(.caption2).foregroundStyle(.secondary).accessibilityIdentifier("transcriptCharacterCount")
                    }.padding(7).background(coral.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                }
                }
                if model.isBusy { ProgressView(value: model.progress); Text(model.status).font(.caption) }
                if let error = model.draftError {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(error).font(.caption).foregroundStyle(.red).accessibilityIdentifier("reviewDraftError")
                        HStack(spacing: 12) {
                            Button("重试保存") {
                                commitPendingEdit()
                                save(model.result ?? result)
                            }
                            .font(.caption.weight(.semibold))
                            .disabled(model.isBusy)
                            if model.isMediaArchiveError {
                                Button("仅保存文字（不保留原视频）") {
                                    commitPendingEdit()
                                    saveTextOnly(model.result ?? result)
                                }
                                .font(.caption.weight(.semibold))
                                .disabled(model.isBusy)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !compactControls, let id = model.transcriptID, library.drafts[id] != nil {
                    HStack {
                        if model.draftError == nil {
                            Text("已保存到本机草稿").font(.caption).foregroundStyle(.secondary)
                                .accessibilityIdentifier("reviewDraftStatus")
                        }
                        Spacer()
                        Button("保存文稿") {
                            commitPendingEdit()
                            save(model.result ?? result)
                        }.disabled(model.isBusy)
                    }
                }
                ScrollViewReader { proxy in
                    let clampedIndex = matchCount > 0 ? min(searchIndex, matchCount - 1) : 0
                    VStack(spacing: 4) {
                    if searching && editing == nil {
                        HStack {
                            TextField("搜索全文", text: $searchText).textFieldStyle(.roundedBorder).focused($searchFocused).onSubmit { searchFocused = false }
                            if !searchText.isEmpty {
                                Text(matchCount == 0 ? "0" : "\(clampedIndex + 1)/\(matchCount)").font(.caption).accessibilityIdentifier("searchPosition")
                                Button {
                                    let count = max(matchCount, 1)
                                    searchIndex = (clampedIndex + 1) % count
                                    jumpToMatch(proxy)
                                } label: {
                                    Image(systemName: "chevron.down").frame(minWidth: 36, minHeight: 36)
                                }.disabled(matchCount == 0).accessibilityLabel("下一个匹配")
                            }
                            if searchFocused { Button("完成搜索") { searchFocused = false } }
                            else {
                                Button {
                                    searching = false
                                    searchText = ""
                                    searchIndex = 0
                                } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                }
                                .accessibilityLabel("关闭搜索")
                            }
                        }
                        .onChange(of: searchText) { _ in
                            searchIndex = 0
                            jumpToMatch(proxy)
                        }
                        .onChange(of: matchCount) { count in
                            searchIndex = count > 0 ? min(searchIndex, count - 1) : 0
                        }
                    }
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            if segments.isEmpty {
                                let indices = plainMatches
                                let selectedLine = indices.indices.contains(clampedIndex) ? indices[clampedIndex] : nil
                                ForEach(Array(plainLines.enumerated()), id: \.offset) { index, line in
                                    Text(line).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                                        .padding(.horizontal, 12).padding(.vertical, 3)
                                        .background(selectedLine == index ? coral.opacity(0.12) : .clear)
                                        .id(index)
                                }
                                Text("该记录没有时间片段；重新识别原视频后可使用联动校对。 ").font(.caption).foregroundStyle(.secondary).padding()
                            }
                            ForEach(Array(segments.enumerated()), id: \.element.id) { index, segment in
                                HStack(alignment: .top, spacing: 10) {
                                    if editing?.id == segment.id {
                                        Text(clock(segment.start)).font(.caption.bold().monospacedDigit()).padding(6).background(coral.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                                        VStack(alignment: .leading, spacing: 7) {
                                            TextField("片段文案", text: Binding(get: { editingText }, set: updateEditingText), axis: .vertical)
                                                .font(.subheadline).lineSpacing(2).lineLimit(1...3)
                                                .focused($focusedEditor, equals: segment.id)
                                                .accessibilityIdentifier("segmentEditor")
                                            Button {
                                                focusedEditor = nil
                                                showingBrandLexicon = true
                                            } label: {
                                                Label("品牌词库", systemImage: "text.book.closed")
                                                    .font(.subheadline)
                                                    .padding(.vertical, 5)
                                            }.buttonStyle(.plain)
                                        }
                                    } else {
                                    Button {
                                        finishEditing()
                                        selected = segment.id
                                        playback.seek(segment.start, play: true)
                                    } label: {
                                        HStack(alignment: .top, spacing: 10) {
                                            Text(clock(segment.start)).font(.caption.bold().monospacedDigit()).padding(6).background(coral.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                                            Text(segment.text.isEmpty ? "此段未识别出文字，可重试" : segment.text).font(.subheadline).lineSpacing(2).lineLimit(editing == nil ? nil : 2).foregroundColor(.primary).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                    }.buttonStyle(.plain).accessibilityIdentifier("segment-\(index)")
                                        .accessibilityValue(current == segment.id ? "当前片段" : "未选中")
                                    }
                                    Button {
                                        if editing?.id == segment.id { finishEditing() }
                                        else {
                                            finishEditing()
                                            playback.pause(); selected = segment.id
                                            editingTranscriptID = model.transcriptID
                                            editingText = segment.text; editing = segment; focusedEditor = segment.id
                                        }
                                    } label: {
                                        Image(systemName: editing?.id == segment.id ? "checkmark" : "pencil")
                                            .frame(minWidth: 44, minHeight: 44)
                                    }
                                        .accessibilityLabel(editing?.id == segment.id ? "完成编辑" : "编辑第\(index + 1)段").accessibilityIdentifier("edit-segment-\(index)").disabled(model.isBusy || retryTask != nil)
                                }
                                .padding(.horizontal, 12).padding(.vertical, editing == nil ? 12 : 7)
                                .background(current == segment.id ? coral.opacity(0.09) : Color.white)
                                .overlay(alignment: .bottom) { Divider().padding(.horizontal, 12) }
                                .id(segment.id)
                            }
                        }
                    }.background(.white, in: RoundedRectangle(cornerRadius: 14)).clipShape(RoundedRectangle(cornerRadius: 14))
                    .accessibilityIdentifier("timedTranscriptList")
                    .onChange(of: current) { id in
                            if let id {
                                if reduceMotion { proxy.scrollTo(id, anchor: .center) }
                                else { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id, anchor: .center) } }
                            }
                        }
                    }
                    .onChange(of: focusedEditor) { id in
                        if let id { proxy.scrollTo(id, anchor: .center) }
                    }
                }
                if !compactControls, textSize.isAccessibilitySize {
                    Menu {
                        Button("播放对应片段") { if let segment = currentSegment { playback.seek(segment.start, play: true) } }
                            .disabled(currentSegment == nil || playback.player == nil)
                        Button("重试此片段") { retryCurrent() }
                            .disabled(currentSegment == nil || playback.player == nil || model.isBusy || retryTask != nil)
                        Button("复制全文") { UIPasteboard.general.string = result.transcript }
                        Button("导出纯文字") { export(result.transcript, "txt") }
                        Button("导出带时间字幕") { export(result.subtitleText(), "srt") }.disabled(segments.isEmpty)
                        if let rewriteAction {
                            Button("文案二创") {
                                playback.pause()
                                finishEditing()
                                rewriteAction(model.result?.transcript ?? result.transcript)
                            }
                        }
                        if let teleprompterAction {
                            Button("送进提词器") {
                                playback.pause()
                                finishEditing()
                                teleprompterAction(model.result?.transcript ?? result.transcript)
                            }
                        }
                        ForEach(Array(result.warnings.enumerated()), id: \.offset) { _, warning in
                            Text(warning)
                        }
                    } label: { Label("校对工具", systemImage: "ellipsis.circle").frame(maxWidth: .infinity) }
                        .buttonStyle(UpgradeActionStyle(primary: false))
                } else if !compactControls {
                if !result.warnings.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(result.warnings.enumerated()), id: \.offset) { _, warning in
                                Text(warning)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: 68, alignment: .leading)
                }
                HStack {
                    Button { if let segment = currentSegment { playback.seek(segment.start, play: true) } } label: { Label("播放对应片段", systemImage: "play").frame(maxWidth: .infinity) }.disabled(currentSegment == nil || playback.player == nil)
                    Spacer()
                    Button { retryCurrent() } label: { Label("重试此片段", systemImage: "arrow.clockwise").frame(maxWidth: .infinity) }.disabled(currentSegment == nil || playback.player == nil || model.isBusy || retryTask != nil)
                }.font(.subheadline).buttonStyle(UpgradeActionStyle(primary: false))
                HStack {
                    Button { UIPasteboard.general.string = result.transcript } label: { Label("复制全文", systemImage: "doc.on.doc").frame(maxWidth: .infinity) }
                    Spacer()
                    Menu {
                        Button("导出纯文字") { export(result.transcript, "txt") }
                        Button("导出带时间字幕") { export(result.subtitleText(), "srt") }.disabled(segments.isEmpty)
                    } label: { Label("导出文稿或字幕", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity) }.accessibilityIdentifier("exportMenu")
                }.font(.subheadline).buttonStyle(UpgradeActionStyle(primary: false))
                if rewriteAction != nil || teleprompterAction != nil {
                    HStack {
                        if let rewriteAction {
                            Button {
                                playback.pause()
                                finishEditing()
                                rewriteAction(model.result?.transcript ?? result.transcript)
                            } label: { Label("文案二创", systemImage: "sparkles").frame(maxWidth: .infinity) }
                        }
                        if rewriteAction != nil && teleprompterAction != nil {
                            Spacer()
                        }
                        if let teleprompterAction {
                            Button {
                                playback.pause()
                                finishEditing()
                                teleprompterAction(model.result?.transcript ?? result.transcript)
                            } label: { Label("送进提词器", systemImage: "text.viewfinder").frame(maxWidth: .infinity) }
                        }
                    }.font(.subheadline).buttonStyle(UpgradeActionStyle(primary: false))
                }
                }
            } else {
                Spacer(); Image(systemName: "doc.text").font(.largeTitle).foregroundStyle(coral)
                Text("尚无文案").font(.headline)
                Text("从首页提取文案，或打开历史记录。 ").foregroundStyle(.secondary); Spacer()
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .background(AppBackground())
        .onAppear { playback.load(model.videoURL); selected = ReviewTimeline.activeID(at: playback.time, segments: segments) ?? segments.first?.id }
        .onChange(of: model.videoURL) { url in playback.load(url); selected = segments.first?.id }
        .onChange(of: playback.time) { _ in if !scrubbing && playback.playing { selected = nil } }
        .onChange(of: scenePhase) { value in
            if value != .active {
                playback.pause()
                commitPendingEdit()
            }
        }
        .onDisappear {
            finishEditing()
            playback.pause()
            retryTask?.cancel()
            retryTask = nil
            model.discardSegmentRetry()
        }
        .onChange(of: searchFocused) { focused in
            if focused { playback.pause() }
        }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                if searchFocused {
                    Button("完成") {
                        searchFocused = false
                    }
                } else {
                    Button("完成编辑") { finishEditing() }
                }
            }
        }
        .sheet(isPresented: $showingBrandLexicon) {
            BrandReviewSheet(text: editingText) { match in
                if editing != nil, let revised = match.applying(to: editingText) {
                    updateEditingText(revised, immediate: true)
                }
            }
        }
        .sheet(isPresented: Binding(get: { model.retryCandidate != nil }, set: { if !$0 { model.discardSegmentRetry() } })) {
            if let candidate = model.retryCandidate {
                NavigationStack {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            retryText("当前文案", text: candidate.original.text)
                            retryText("重新识别的文案", text: candidate.text)
                            ForEach(Array(candidate.warnings.enumerated()), id: \.offset) { _, warning in
                                Text(warning).font(.footnote).foregroundStyle(.secondary)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding()
                    }
                    .navigationTitle("比较片段文案").navigationBarTitleDisplayMode(.inline)
                    .safeAreaInset(edge: .bottom) {
                        VStack(spacing: 10) {
                            Button {
                                if model.adoptSegmentRetry(in: library), let revised = model.result {
                                    Task { @MainActor in
                                        await Task.yield()
                                        try? await Task.sleep(nanoseconds: 250_000_000)
                                        save(revised)
                                    }
                                }
                            } label: { Text("采用重新识别的文案").frame(maxWidth: .infinity) }
                                .buttonStyle(.borderedProminent).accessibilityIdentifier("adoptSegmentRetry")
                            Button("保留当前文案") { model.discardSegmentRetry() }
                                .accessibilityIdentifier("discardSegmentRetry")
                        }.padding().frame(maxWidth: .infinity).background(.regularMaterial)
                    }
                }
            }
        }
        .fullScreenCover(isPresented: $fullscreen, onDismiss: { playback.syncCurrentTime() }) {
            if let player = playback.player {
                ZStack(alignment: .topTrailing) {
                    Color.black.ignoresSafeArea()
                    VideoPlayer(player: player).ignoresSafeArea(edges: .bottom)
                    Button("完成") { fullscreen = false }.padding().foregroundStyle(.white).background(.black.opacity(0.6), in: Capsule()).padding()
                }
            }
        }
    }
    private func jumpToMatch(_ proxy: ScrollViewProxy) {
        if segments.isEmpty {
            let count = plainMatches.count
            guard count > 0 else { return }
            let clamped = min(searchIndex, count - 1)
            proxy.scrollTo(plainMatches[clamped], anchor: .center)
            return
        }
        let count = matches.count
        guard count > 0 else { return }
        let clamped = min(searchIndex, count - 1)
        let segment = matches[clamped]
        playback.pause()
        selected = segment.id
        proxy.scrollTo(segment.id, anchor: .center)
    }
    private func retryText(_ title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            Text(text.isEmpty ? "此段没有文字" : text).textSelection(.enabled)
        }
    }

    private func retryCurrent() {
        guard retryTask == nil, !model.isBusy, let segment = currentSegment else { return }
        finishEditing()
        playback.pause()
        retryTask = Task {
            defer { retryTask = nil }
            await model.retrySegment(segment)
        }
    }

    private func updateEditingText(_ text: String) {
        updateEditingText(text, immediate: false)
    }

    private func updateEditingText(_ text: String, immediate: Bool) {
        guard editing != nil, editingTranscriptID == model.transcriptID, text != editingText else { return }
        editingText = text
        editingChanged = true
        editDebounceTask?.cancel()
        editDebounceTask = nil
        if immediate {
            commitPendingEdit()
        } else {
            editDebounceTask = Task {
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled else { return }
                commitPendingEdit()
            }
        }
    }

    private func commitPendingEdit() {
        editDebounceTask?.cancel()
        editDebounceTask = nil
        guard let segment = editing, editingTranscriptID == model.transcriptID else { return }
        model.editSegment(segment.id, text: editingText, in: library, keyPoints: SystemSpeechTranscriber.extractSentences)
    }

    private func finishEditing() {
        commitPendingEdit()
        let shouldSave = editingChanged && editingTranscriptID == model.transcriptID && model.draftError == nil
        editing = nil; focusedEditor = nil
        editingTranscriptID = nil; editingChanged = false
        if shouldSave, let result = model.result { save(result) }
    }
    private func clock(_ time: Double) -> String { let n = time.isFinite ? max(0, Int(time)) : 0; return String(format: "%02d:%02d", n / 60, n % 60) }
}

private struct BrandReviewSheet: View {
    let text: String
    let apply: (BrandLexicon.Match) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var matches: [BrandLexicon.Match] = []
    @State private var loading = true
    @State private var searchResults: [BrandLexicon.Entry] = []
    @State private var searchingLexicon = false
    @State private var copied: String?

    var body: some View {
        NavigationStack {
            List {
                TextField("搜索中文或英文品牌名", text: $query)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("brandLexiconSearch")
                if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Section("本段候选") {
                        if loading {
                            ProgressView("正在匹配")
                        } else if matches.isEmpty {
                            Text("未找到相近的品牌写法。可搜索词库。").foregroundStyle(.secondary)
                        } else {
                            ForEach(matches) { match in
                                Button {
                                    apply(match)
                                    dismiss()
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("将「\(match.original)」改为「\(match.entry.name)」")
                                        if let brand = match.entry.brand { Text(brand).font(.caption).foregroundStyle(.secondary) }
                                    }
                                }
                            }
                        }
                    }
                } else {
                    Section("搜索结果") {
                        if searchingLexicon {
                            ProgressView("正在搜索词库")
                        } else if searchResults.isEmpty {
                            Text("未找到品牌").foregroundStyle(.secondary)
                        }
                        ForEach(searchResults) { entry in
                            Button {
                                UIPasteboard.general.string = entry.name
                                copied = entry.name
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(entry.name)
                                        if let brand = entry.brand { Text(brand).font(.caption).foregroundStyle(.secondary) }
                                    }
                                    Spacer()
                                    Image(systemName: copied == entry.name ? "checkmark" : "doc.on.doc")
                                }
                            }.accessibilityLabel(copied == entry.name ? "已复制\(entry.name)" : "复制\(entry.name)")
                        }
                    }
                }
            }
            .navigationTitle("品牌词库")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
            .task {
                let draft = text
                matches = await Task.detached(priority: .userInitiated) {
                    BrandLexicon.bundled.suggestions(for: draft)
                }.value
                loading = false
            }
            .task(id: query) {
                let currentQuery = query
                if currentQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    searchResults = []
                    searchingLexicon = false
                    return
                }
                searchingLexicon = true
                let entries = await Task.detached(priority: .userInitiated) {
                    BrandLexicon.bundled.search(currentQuery)
                }.value
                guard !Task.isCancelled else { return }
                searchResults = entries
                searchingLexicon = false
            }
        }
    }
}

private struct ReviewVideoSurface: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> PlayerSurface { let view = PlayerSurface(); view.backgroundColor = .black; return view }
    func updateUIView(_ view: PlayerSurface, context: Context) { (view.layer as? AVPlayerLayer)?.player = player }
    final class PlayerSurface: UIView { override class var layerClass: AnyClass { AVPlayerLayer.self } }
}
private struct ReviewScrubber: UIViewRepresentable {
    @Binding var value: Double
    let duration: Double
    let onEditingChanged: (Bool, Double) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UISlider {
        let slider = UISlider()
        slider.minimumTrackTintColor = UIColor(red: 0.21, green: 0.23, blue: 0.55, alpha: 1)
        slider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.25)
        let thumb = UIGraphicsImageRenderer(size: CGSize(width: 14, height: 14)).image { _ in UIColor.white.setFill(); UIBezierPath(ovalIn: CGRect(x: 0, y: 0, width: 14, height: 14)).fill() }
        slider.setThumbImage(thumb, for: .normal)
        slider.accessibilityIdentifier = "playbackSlider"
        slider.accessibilityLabel = "视频进度"
        slider.addTarget(context.coordinator, action: #selector(Coordinator.begin(_:)), for: .touchDown)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.change(_:)), for: .valueChanged)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.end(_:)), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        return slider
    }
    func updateUIView(_ slider: UISlider, context: Context) {
        context.coordinator.parent = self
        slider.minimumValue = 0; slider.maximumValue = Float(max(duration, 0.001))
        if !slider.isTracking { slider.value = Float(min(max(0, value), duration)) }
    }
    final class Coordinator: NSObject {
        var parent: ReviewScrubber
        init(_ parent: ReviewScrubber) { self.parent = parent }
        @objc func begin(_ slider: UISlider) { parent.onEditingChanged(true, Double(slider.value)) }
        @objc func change(_ slider: UISlider) {
            if slider.isTracking { parent.value = Double(slider.value) }
            else { parent.onEditingChanged(false, Double(slider.value)) }
        }
        @objc func end(_ slider: UISlider) { parent.onEditingChanged(false, Double(slider.value)) }
    }
}

import CoreImage
import Foundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit

enum PhotoStudioMode: String, CaseIterable, Identifiable {
    case erase = "图片擦除"
    case cutout = "一键抠图"

    var id: String { rawValue }
}

private struct CheckerboardBackdrop: View {
    let squareSize: CGFloat = 12

    var body: some View {
        Canvas { context, size in
            let light = Color.white
            let dark = Color(white: 0.90)
            let cols = Int(ceil(size.width / squareSize))
            let rows = Int(ceil(size.height / squareSize))
            for r in 0..<rows {
                for c in 0..<cols {
                    let rect = CGRect(
                        x: CGFloat(c) * squareSize,
                        y: CGFloat(r) * squareSize,
                        width: squareSize,
                        height: squareSize
                    )
                    context.fill(Path(rect), with: .color(((r + c) % 2 == 0) ? light : dark))
                }
            }
        }
    }
}

private enum SwatchOption: String, CaseIterable, Identifiable {
    case transparent = "透明 PNG"
    case white = "纯白"
    case lightGray = "浅灰"
    case cream = "奶杏"
    case dark = "高级黑"
    case morandiBlue = "莫兰迪蓝"
    case warmYellow = "暖黄"
    case customPhoto = "自选背景"

    var id: String { rawValue }

    var previewColor: Color {
        switch self {
        case .transparent: return .clear
        case .white: return .white
        case .lightGray: return Color(red: 0.92, green: 0.93, blue: 0.95)
        case .cream: return Color(red: 0.98, green: 0.95, blue: 0.89)
        case .dark: return Color(red: 0.11, green: 0.12, blue: 0.15)
        case .morandiBlue: return Color(red: 0.45, green: 0.58, blue: 0.72)
        case .warmYellow: return Color(red: 1.0, green: 0.88, blue: 0.45)
        case .customPhoto: return Color.blue.opacity(0.15)
        }
    }

    var cutoutBackdrop: PhotoCutoutEngine.CutoutBackdrop {
        switch self {
        case .transparent: return .transparent
        case .white: return .solid(r: 1, g: 1, b: 1)
        case .lightGray: return .solid(r: 0.92, g: 0.93, b: 0.95)
        case .cream: return .solid(r: 0.98, g: 0.95, b: 0.89)
        case .dark: return .solid(r: 0.11, g: 0.12, b: 0.15)
        case .morandiBlue: return .solid(r: 0.45, g: 0.58, b: 0.72)
        case .warmYellow: return .solid(r: 1.0, g: 0.88, b: 0.45)
        case .customPhoto: return .transparent
        }
    }
}

struct PhotoStudioView: View {
    var initialMode: PhotoStudioMode = .erase
    var initialImageURL: URL? = nil
    var onBusyChange: ((Bool) -> Void)? = nil
    let onSaveRecord: (URL, String, String) throws -> Void

    @Environment(\.openURL) private var openURL
    @State private var mode: PhotoStudioMode = .erase
    @State private var pickerPhoto: PhotosPickerItem?
    @State private var fileImporter = false
    @State private var sourceName = ""

    @State private var originalImage: CGImage?
    @State private var eraseWorkingImage: CGImage?
    @State private var eraseUndoStack: [CGImage] = []
    @State private var strokes: [PhotoBrushStroke] = []
    @State private var activeStroke: PhotoBrushStroke?
    @State private var autoTextRects: [CGRect] = []
    @State private var brushWidthPt: Double = 28
    @State private var isDrawingOnCanvas = false
    @GestureState private var isCanvasDragActive = false
    @GestureState private var comparingOriginal = false

    @State private var cutoutMask: CIImage?
    @State private var cutoutInstanceCount = 0
    @State private var cutoutComposed: CGImage?
    @State private var cutoutPNGData: Data?
    @State private var cachedErasePNGData: Data?
    @State private var selectedSwatch: SwatchOption = .transparent
    @State private var customBackdropItem: PhotosPickerItem?
    @State private var customBackdropCG: CGImage?
    @State private var stickerStrokeEnabled = false
    @State private var stickerStrokeWidth: Double = 10

    @State private var processing = false
    @State private var eraseProgress: Double = 0
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var permissionDenied = false
    @State private var savingToPhotos = false
    @State private var exportURL: URL?
    @State private var savedToRecord = false
    @State private var workerTask: Task<Void, Never>?
    @State private var workerGeneration: UInt64 = 0
    @State private var loadTask: Task<Void, Never>?
    @State private var loadGeneration: UInt64 = 0
    @State private var backdropLoadTask: Task<Void, Never>?
    @State private var backdropGeneration: UInt64 = 0
    @State private var exportTask: Task<Void, Never>?
    @State private var exportGeneration: UInt64 = 0

    private let accent = Color(red: 0.0, green: 0.478, blue: 1.0)

    init(
        initialMode: PhotoStudioMode = .erase,
        initialImageURL: URL? = nil,
        onBusyChange: ((Bool) -> Void)? = nil,
        onSaveRecord: @escaping (URL, String, String) throws -> Void
    ) {
        self.initialMode = initialMode
        self.initialImageURL = initialImageURL
        self.onBusyChange = onBusyChange
        self.onSaveRecord = onSaveRecord
        _mode = State(initialValue: initialMode)
    }

    private var currentDisplayImage: CGImage? {
        switch mode {
        case .erase:
            return comparingOriginal ? originalImage : (eraseWorkingImage ?? originalImage)
        case .cutout:
            return comparingOriginal ? originalImage : (cutoutComposed ?? originalImage)
        }
    }

    private var hasModifiedOutput: Bool {
        switch mode {
        case .erase: return !eraseUndoStack.isEmpty
        case .cutout: return cutoutComposed != nil && cutoutPNGData != nil
        }
    }

    private var hasExportableOutput: Bool {
        switch mode {
        case .erase: return cachedErasePNGData != nil
        case .cutout: return cutoutPNGData != nil
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Picker("功能模式", selection: $mode) {
                    ForEach(PhotoStudioMode.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(processing)

                sourcePickerCard

                if let displayCG = currentDisplayImage {
                    canvasCard(cgImage: displayCG)
                    if mode == .erase {
                        eraseControlsCard
                    } else {
                        cutoutControlsCard
                    }
                    exportBarCard
                } else {
                    emptyStateCard
                }

                if processing {
                    VStack(alignment: .leading, spacing: 8) {
                        if mode == .erase && eraseProgress > 0 {
                            ProgressView(value: eraseProgress)
                            Text("正在纯本机无痕修补（\(Int(eraseProgress * 100))%）…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ProgressView(mode == .erase ? "正在本机分析画面…" : "正在本机识别前景主体…")
                        }
                        Button("取消当前处理", role: .cancel) {
                            workerGeneration &+= 1
                            workerTask?.cancel()
                            workerTask = nil
                            processing = false
                            eraseProgress = 0
                            statusMessage = "已取消当前处理。"
                        }
                        .font(.caption.weight(.semibold))
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.white.opacity(0.94), in: RoundedRectangle(cornerRadius: 16))
                }

                if let errorMessage {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                        if permissionDenied {
                            Button("前往系统设置允许添加照片") {
                                if let url = URL(string: UIApplication.openSettingsURLString) {
                                    openURL(url)
                                }
                            }
                            .font(.caption.weight(.semibold))
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.white.opacity(0.94), in: RoundedRectangle(cornerRadius: 14))
                } else if let statusMessage {
                    Text(statusMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 14))
                }
            }
            .padding()
        }
        .scrollDisabled(isDrawingOnCanvas)
        .onChange(of: processing || savingToPhotos) { _, busy in
            onBusyChange?(busy)
        }
        .onChange(of: isCanvasDragActive) { _, active in
            if !active {
                isDrawingOnCanvas = false
                activeStroke = nil
            }
        }
        .onChange(of: mode) { _, newMode in
            activeStroke = nil
            isDrawingOnCanvas = false
            errorMessage = nil
            statusMessage = nil
            savedToRecord = false
            if newMode == .cutout, (eraseWorkingImage ?? originalImage) != nil, cutoutMask == nil {
                clearExportArtifact()
                runCutoutExtraction()
            } else {
                refreshExportFile()
            }
        }
        .onChange(of: pickerPhoto) { _, item in
            guard let item else { return }
            pickerPhoto = nil
            loadPickedPhoto(item)
        }
        .onChange(of: customBackdropItem) { _, item in
            guard let item else { return }
            customBackdropItem = nil
            loadCustomBackdrop(item)
        }
        .fileImporter(isPresented: $fileImporter, allowedContentTypes: [.image]) { res in
            switch res {
            case .success(let url):
                loadImageFromURL(url, label: url.lastPathComponent)
            case .failure(let error):
                guard (error as NSError).code != NSUserCancelledError else { return }
                errorMessage = error.localizedDescription
            }
        }
        .task(id: initialImageURL) {
            if let initialImageURL, originalImage == nil {
                loadImageFromURL(initialImageURL, label: initialImageURL.lastPathComponent)
            }
        }
        .onDisappear {
            workerGeneration &+= 1
            loadGeneration &+= 1
            backdropGeneration &+= 1
            exportGeneration &+= 1
            workerTask?.cancel()
            workerTask = nil
            loadTask?.cancel()
            loadTask = nil
            backdropLoadTask?.cancel()
            backdropLoadTask = nil
            exportTask?.cancel()
            exportTask = nil
            activeStroke = nil
            isDrawingOnCanvas = false
            processing = false
            onBusyChange?(false)
            if let old = exportURL {
                try? FileManager.default.removeItem(at: old)
                exportURL = nil
            }
        }
    }

    private var sourcePickerCard: some View {
        HStack(spacing: 10) {
            PhotosPicker(selection: $pickerPhoto, matching: .images) {
                Label("相册选图", systemImage: "photo.on.rectangle")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 42)
                    .background(accent.opacity(0.11), in: RoundedRectangle(cornerRadius: 12))
            }
            .disabled(processing)

            Button {
                fileImporter = true
            } label: {
                Label("文件选图", systemImage: "folder")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 42)
                    .background(Color(red: 0.94, green: 0.96, blue: 0.99), in: RoundedRectangle(cornerRadius: 12))
            }
            .disabled(processing)
        }
        .padding(12)
        .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.black.opacity(0.06), lineWidth: 1))
    }

    private var emptyStateCard: some View {
        VStack(spacing: 10) {
            Image(systemName: mode == .erase ? "eraser.line.dashed" : "person.crop.rectangle")
                .font(.system(size: 38))
                .foregroundStyle(accent)
            Text(mode == .erase ? "纯本机 AI 无痕去水印 / 擦路人" : "零算力费用一键主体抠图")
                .font(.headline)
            Text("全部在你的 iPhone 本地离线完成：支持自动框选画面文字、涂抹擦除杂物，以及导出透明 PNG 或白边贴纸。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(28)
        .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.black.opacity(0.06), lineWidth: 1))
    }

    private func canvasCard(cgImage: CGImage) -> some View {
        let aspect = CGFloat(cgImage.width) / CGFloat(max(1, cgImage.height))
        let maxCanvasHeight: CGFloat = 390
        return VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                let fitRect = aspectFitRect(imageSize: CGSize(width: cgImage.width, height: cgImage.height), in: geo.size)
                ZStack(alignment: .topLeading) {
                    if mode == .cutout && selectedSwatch == .transparent && !comparingOriginal {
                        CheckerboardBackdrop()
                            .frame(width: fitRect.width, height: fitRect.height)
                            .position(x: fitRect.midX, y: fitRect.midY)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }

                    Image(decorative: cgImage, scale: 1.0, orientation: .up)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: fitRect.width, height: fitRect.height)
                        .position(x: fitRect.midX, y: fitRect.midY)
                        .clipShape(RoundedRectangle(cornerRadius: 10))

                    if mode == .erase && !comparingOriginal {
                        Canvas { ctx, _ in
                            for rect in autoTextRects {
                                let px = CGRect(
                                    x: fitRect.minX + rect.origin.x * fitRect.width,
                                    y: fitRect.minY + rect.origin.y * fitRect.height,
                                    width: rect.width * fitRect.width,
                                    height: rect.height * fitRect.height
                                )
                                ctx.fill(Path(roundedRect: px, cornerRadius: 4), with: .color(.red.opacity(0.28)))
                                ctx.stroke(Path(roundedRect: px, cornerRadius: 4), with: .color(.red.opacity(0.85)), lineWidth: 1.5)
                            }
                            let allStrokes = strokes + (activeStroke.map { [$0] } ?? [])
                            for stroke in allStrokes where !stroke.points.isEmpty {
                                let w = max(4, stroke.normalizedRadius * fitRect.width * 2.0)
                                var p = Path()
                                for (i, pt) in stroke.points.enumerated() {
                                    let cp = CGPoint(
                                        x: fitRect.minX + pt.x * fitRect.width,
                                        y: fitRect.minY + pt.y * fitRect.height
                                    )
                                    if i == 0 {
                                        if stroke.points.count == 1 {
                                            ctx.fill(Path(ellipseIn: CGRect(x: cp.x - w * 0.5, y: cp.y - w * 0.5, width: w, height: w)), with: .color(.red.opacity(0.42)))
                                        }
                                        p.move(to: cp)
                                    } else {
                                        p.addLine(to: cp)
                                    }
                                }
                                if stroke.points.count > 1 {
                                    ctx.stroke(p, with: .color(.red.opacity(0.42)), style: StrokeStyle(lineWidth: w, lineCap: .round, lineJoin: .round))
                                }
                            }
                        }
                        .allowsHitTesting(false)
                    }
                }
                .contentShape(Rectangle())
                .highPriorityGesture(
                    DragGesture(minimumDistance: 0)
                        .updating($isCanvasDragActive) { _, state, _ in
                            state = true
                        }
                        .onChanged { value in
                            guard mode == .erase, !processing, !comparingOriginal,
                                  fitRect.width > 10, fitRect.height > 10 else { return }
                            isDrawingOnCanvas = true
                            let nx = min(1, max(0, (value.location.x - fitRect.minX) / fitRect.width))
                            let ny = min(1, max(0, (value.location.y - fitRect.minY) / fitRect.height))
                            let pt = CGPoint(x: nx, y: ny)
                            if var current = activeStroke {
                                current.points.append(pt)
                                activeStroke = current
                            } else {
                                let normRadius = CGFloat(brushWidthPt * 0.5) / max(1, fitRect.width)
                                activeStroke = PhotoBrushStroke(points: [pt], normalizedRadius: normRadius)
                            }
                        }
                        .onEnded { value in
                            defer {
                                isDrawingOnCanvas = false
                                activeStroke = nil
                            }
                            guard mode == .erase, !processing, !comparingOriginal else { return }
                            if let finished = activeStroke {
                                // Check tap on an auto-detected box to toggle-remove it.
                                if finished.points.count <= 2,
                                   hypot(value.translation.width, value.translation.height) < 5,
                                   let firstPt = finished.points.first,
                                   let hitIdx = autoTextRects.firstIndex(where: { $0.contains(firstPt) }) {
                                    autoTextRects.remove(at: hitIdx)
                                } else {
                                    strokes.append(finished)
                                }
                            }
                        },
                    including: (mode == .erase && !processing && !comparingOriginal) ? .all : .subviews
                )
            }
            .frame(height: min(maxCanvasHeight, max(220, 340 / max(0.55, aspect))))

            HStack {
                Text("\(cgImage.width)×\(cgImage.height) px")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if mode == .erase {
                    Text("在图上涂抹水印/杂物；轻点红框可取消选中")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else if cutoutInstanceCount > 0 {
                    Text("已分离 \(cutoutInstanceCount) 个主体")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.green)
                }
                Spacer()
                if hasModifiedOutput {
                    Text(comparingOriginal ? "原图" : "长按对比原图")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.08), in: Capsule())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .updating($comparingOriginal) { _, state, _ in
                                    state = true
                                }
                        )
                }
            }
        }
        .padding(12)
        .background(.white.opacity(0.94), in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.black.opacity(0.06), lineWidth: 1))
    }

    private var eraseControlsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("画笔粗细")
                    Spacer()
                    Text("\(Int(brushWidthPt)) pt").monospacedDigit().foregroundStyle(.secondary)
                }
                .font(.caption.weight(.semibold))
                Slider(value: $brushWidthPt, in: 12...72, step: 2)
            }

            HStack(spacing: 8) {
                Button {
                    detectTextBoxes()
                } label: {
                    Label("自动框选文字", systemImage: "text.viewfinder")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 38)
                }
                .buttonStyle(.bordered)
                .disabled(processing || eraseWorkingImage == nil)

                Button {
                    if !strokes.isEmpty { strokes.removeLast() }
                    else if !autoTextRects.isEmpty { autoTextRects.removeLast() }
                } label: {
                    Label("撤销笔迹", systemImage: "arrow.uturn.backward")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 38)
                }
                .buttonStyle(.bordered)
                .disabled(processing || (strokes.isEmpty && autoTextRects.isEmpty))
            }

            HStack(spacing: 8) {
                Button {
                    strokes.removeAll()
                    autoTextRects.removeAll()
                    activeStroke = nil
                    isDrawingOnCanvas = false
                } label: {
                    Text("清空标记").font(.caption.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 38)
                }
                .buttonStyle(.bordered)
                .disabled(processing || (strokes.isEmpty && autoTextRects.isEmpty))

                Button {
                    if let prev = eraseUndoStack.popLast() {
                        eraseWorkingImage = prev
                        cutoutMask = nil
                        cutoutInstanceCount = 0
                        cutoutComposed = nil
                        cutoutPNGData = nil
                        savedToRecord = false
                        refreshExportFile()
                    }
                } label: {
                    Text("撤销擦除").font(.caption.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 38)
                }
                .buttonStyle(.bordered)
                .disabled(processing || eraseUndoStack.isEmpty)
            }

            let isEraseDisabled = (strokes.isEmpty && autoTextRects.isEmpty) || processing
            Button {
                runErase()
            } label: {
                Label("一键无痕擦除", systemImage: "eraser.fill")
                    .font(.subheadline.bold())
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .foregroundStyle(.white)
                    .background {
                        if isEraseDisabled {
                            RoundedRectangle(cornerRadius: 12)
                                .fill(accent.opacity(0.45))
                        } else {
                            PhotoActionSheenBackground(tint: accent, cornerRadius: 12)
                        }
                    }
            }
            .disabled(isEraseDisabled)
        }
        .padding(14)
        .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.black.opacity(0.06), lineWidth: 1))
    }

    private var cutoutControlsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("背景替换")
                    .font(.subheadline.weight(.bold))
                Spacer()
                Button("重新识别主体") {
                    runCutoutExtraction()
                }
                .font(.caption.weight(.semibold))
                .disabled(processing)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(SwatchOption.allCases) { swatch in
                        let selected = selectedSwatch == swatch
                        if swatch == .customPhoto {
                            PhotosPicker(selection: $customBackdropItem, matching: .images) {
                                VStack(spacing: 4) {
                                    Image(systemName: "photo.badge.plus")
                                        .frame(width: 40, height: 40)
                                        .background(swatch.previewColor, in: RoundedRectangle(cornerRadius: 10))
                                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(selected ? accent : Color.black.opacity(0.15), lineWidth: selected ? 2 : 1))
                                    Text(swatch.rawValue).font(.caption2)
                                }
                            }
                            .disabled(processing)
                        } else {
                            Button {
                                selectedSwatch = swatch
                                recomposeCutout()
                            } label: {
                                VStack(spacing: 4) {
                                    Group {
                                        if swatch == .transparent {
                                            CheckerboardBackdrop()
                                        } else {
                                            swatch.previewColor
                                        }
                                    }
                                    .frame(width: 40, height: 40)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(selected ? accent : Color.black.opacity(0.15), lineWidth: selected ? 2 : 1))
                                    Text(swatch.rawValue).font(.caption2).foregroundStyle(.primary)
                                }
                            }
                            .buttonStyle(.plain)
                            .disabled(processing)
                        }
                    }
                }
            }

            Toggle("开启贴纸白边", isOn: $stickerStrokeEnabled)
                .font(.subheadline)
                .tint(accent)
                .disabled(processing)
                .onChange(of: stickerStrokeEnabled) { _, _ in recomposeCutout() }

            if stickerStrokeEnabled {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("白边宽度")
                        Spacer()
                        Text("\(Int(stickerStrokeWidth)) px").monospacedDigit().foregroundStyle(.secondary)
                    }.font(.caption)
                    Slider(value: $stickerStrokeWidth, in: 4...18, step: 1) { editing in
                        if !editing { recomposeCutout() }
                    }
                    .disabled(processing)
                }
            }
        }
        .padding(14)
        .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.black.opacity(0.06), lineWidth: 1))
    }

    private var exportBarCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    saveOutputToPhotos()
                } label: {
                    Label(
                        savingToPhotos ? "正在保存到相册…" : (mode == .cutout && selectedSwatch == .transparent ? "保存透明 PNG 到相册" : "保存到相册"),
                        systemImage: "square.and.arrow.down"
                    )
                    .font(.subheadline.bold())
                    .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(processing || savingToPhotos || !hasExportableOutput)
            }

            HStack(spacing: 10) {
                Button {
                    saveOutputToRecord()
                } label: {
                    Label(savedToRecord ? "已存入记录" : "存入记录", systemImage: savedToRecord ? "checkmark.circle.fill" : "tray.and.arrow.down")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 40)
                }
                .buttonStyle(.bordered)
                .disabled(processing || savingToPhotos || savedToRecord || exportURL == nil)

                if let exportURL {
                    ShareLink(item: exportURL) {
                        Label("分享 / 导出文件", systemImage: "square.and.arrow.up")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 40)
                    }
                    .buttonStyle(.bordered)
                    .disabled(processing || savingToPhotos)
                }
            }
        }
        .padding(14)
        .background(.white.opacity(0.92), in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.black.opacity(0.06), lineWidth: 1))
    }

    private func aspectFitRect(imageSize: CGSize, in containerSize: CGSize) -> CGRect {
        let scale = min(containerSize.width / max(1, imageSize.width), containerSize.height / max(1, imageSize.height))
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(
            x: (containerSize.width - w) * 0.5,
            y: (containerSize.height - h) * 0.5,
            width: w,
            height: h
        )
    }

    private func loadPickedPhoto(_ item: PhotosPickerItem) {
        loadTask?.cancel()
        loadGeneration &+= 1
        let gen = loadGeneration
        errorMessage = nil
        statusMessage = "正在读取图片…"
        loadTask = Task {
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else {
                    throw PhotoStudioError.unreadableImage
                }
                try Task.checkCancellation()
                let work = Task.detached(priority: .userInitiated) {
                    try PhotoImageLoader.loadNormalizedCGImage(from: data, maxLongEdge: 2048)
                }
                let cg = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                guard !Task.isCancelled, loadGeneration == gen else { return }
                applyLoadedImage(cg, label: "相册图片")
            } catch is CancellationError {
            } catch {
                guard loadGeneration == gen else { return }
                errorMessage = error.localizedDescription
                statusMessage = nil
            }
        }
    }

    private func loadImageFromURL(_ url: URL, label: String) {
        loadTask?.cancel()
        loadGeneration &+= 1
        let gen = loadGeneration
        errorMessage = nil
        statusMessage = "正在读取图片…"
        loadTask = Task {
            do {
                let work = Task.detached(priority: .userInitiated) {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    return try PhotoImageLoader.loadNormalizedCGImage(from: url, maxLongEdge: 2048)
                }
                let cg = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                guard !Task.isCancelled, loadGeneration == gen else { return }
                applyLoadedImage(cg, label: label)
            } catch is CancellationError {
            } catch {
                guard loadGeneration == gen else { return }
                errorMessage = error.localizedDescription
                statusMessage = nil
            }
        }
    }

    private func loadCustomBackdrop(_ item: PhotosPickerItem) {
        backdropLoadTask?.cancel()
        backdropGeneration &+= 1
        let gen = backdropGeneration
        backdropLoadTask = Task {
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else {
                    throw PhotoStudioError.unreadableImage
                }
                try Task.checkCancellation()
                let work = Task.detached(priority: .userInitiated) {
                    try PhotoImageLoader.loadNormalizedCGImage(from: data, maxLongEdge: 2048)
                }
                let cg = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                guard !Task.isCancelled, backdropGeneration == gen else { return }
                customBackdropCG = cg
                selectedSwatch = .customPhoto
                recomposeCutout()
            } catch is CancellationError {
            } catch {
                guard backdropGeneration == gen else { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    private func applyLoadedImage(_ cg: CGImage, label: String) {
        workerGeneration &+= 1
        workerTask?.cancel()
        workerTask = nil
        processing = false
        eraseProgress = 0
        activeStroke = nil
        isDrawingOnCanvas = false
        originalImage = cg
        eraseWorkingImage = cg
        eraseUndoStack.removeAll()
        strokes.removeAll()
        autoTextRects.removeAll()
        cutoutMask = nil
        cutoutInstanceCount = 0
        cutoutComposed = nil
        cutoutPNGData = nil
        clearExportArtifact()
        sourceName = label
        savedToRecord = false
        statusMessage = nil
        errorMessage = nil
        if mode == .cutout {
            runCutoutExtraction()
        } else {
            refreshExportFile()
        }
    }

    private func detectTextBoxes() {
        guard let target = eraseWorkingImage, !processing else { return }
        workerTask?.cancel()
        workerGeneration &+= 1
        let generation = workerGeneration
        errorMessage = nil
        statusMessage = nil
        processing = true
        workerTask = Task {
            let keepAlive = AppKeepAlive.begin(name: "VideoScribePhotoTextDetect")
            defer {
                keepAlive.end()
                if workerGeneration == generation {
                    processing = false
                    workerTask = nil
                }
            }
            do {
                let boxes = try await PhotoEraseEngine.detectTextRects(in: target)
                guard !Task.isCancelled, workerGeneration == generation else { return }
                autoTextRects = boxes
                statusMessage = boxes.isEmpty ? "未识别出明显文字，可用手指直接涂抹擦除区域。" : "已自动框选 \(boxes.count) 处文字区域，点击可取消误选。"
            } catch is CancellationError {
            } catch {
                if workerGeneration == generation {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func runErase() {
        guard let target = eraseWorkingImage, (!strokes.isEmpty || !autoTextRects.isEmpty), !processing else { return }
        workerTask?.cancel()
        workerGeneration &+= 1
        let generation = workerGeneration
        errorMessage = nil
        statusMessage = nil
        eraseProgress = 0.02
        processing = true
        let curStrokes = strokes
        let curRects = autoTextRects
        workerTask = Task {
            let keepAlive = AppKeepAlive.begin(name: "VideoScribePhotoErase")
            defer {
                keepAlive.end()
                if workerGeneration == generation {
                    processing = false
                    workerTask = nil
                }
            }
            do {
                let work = Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    let mask = PhotoEraseEngine.rasterizeMask(
                        width: target.width,
                        height: target.height,
                        strokes: curStrokes,
                        rects: curRects,
                        dilatePx: 4
                    )
                    return try PhotoEraseEngine.erase(cgImage: target, mask: mask) { pct in
                        Task { @MainActor in
                            if workerGeneration == generation && processing {
                                eraseProgress = pct
                            }
                        }
                    }
                }
                let outputCG = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                guard !Task.isCancelled, workerGeneration == generation else { return }
                if eraseUndoStack.count >= 8 {
                    eraseUndoStack.removeFirst(eraseUndoStack.count - 7)
                }
                eraseUndoStack.append(target)
                eraseWorkingImage = outputCG
                cachedErasePNGData = nil
                cutoutMask = nil
                cutoutInstanceCount = 0
                cutoutComposed = nil
                cutoutPNGData = nil
                strokes.removeAll()
                autoTextRects.removeAll()
                activeStroke = nil
                savedToRecord = false
                refreshExportFile()
                statusMessage = "已在本机完成无痕擦除。"
            } catch is CancellationError {
            } catch {
                if workerGeneration == generation {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func runCutoutExtraction() {
        guard let target = (eraseWorkingImage ?? originalImage) else { return }
        clearExportArtifact()
        workerTask?.cancel()
        workerGeneration &+= 1
        let generation = workerGeneration
        errorMessage = nil
        statusMessage = nil
        processing = true
        let swatch = selectedSwatch
        let customBG = customBackdropCG
        let strokePx = stickerStrokeEnabled ? Float(stickerStrokeWidth) : 0
        workerTask = Task {
            let keepAlive = AppKeepAlive.begin(name: "VideoScribePhotoCutout")
            defer {
                keepAlive.end()
                if workerGeneration == generation {
                    processing = false
                    workerTask = nil
                }
            }
            do {
                let extracted = try await PhotoCutoutEngine.extractForegroundMask(from: target)
                guard !Task.isCancelled, workerGeneration == generation else { return }
                let backdrop: PhotoCutoutEngine.CutoutBackdrop = (swatch == .customPhoto && customBG != nil)
                    ? .custom(customBG!)
                    : swatch.cutoutBackdrop
                let work = Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    return try PhotoCutoutEngine.compose(
                        subject: target,
                        mask: extracted.mask,
                        backdrop: backdrop,
                        whiteStickerStrokePx: strokePx
                    )
                }
                let composed = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                guard !Task.isCancelled, workerGeneration == generation else { return }
                cutoutMask = extracted.mask
                cutoutInstanceCount = extracted.instanceCount
                cutoutComposed = composed.image
                cutoutPNGData = composed.pngData
                savedToRecord = false
                refreshExportFile()
                statusMessage = "已在本地完成主体分离（共 \(extracted.instanceCount) 个主体）。"
            } catch is CancellationError {
            } catch {
                if workerGeneration == generation {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func recomposeCutout() {
        guard let subject = (eraseWorkingImage ?? originalImage), let mask = cutoutMask else { return }
        workerTask?.cancel()
        workerGeneration &+= 1
        let generation = workerGeneration
        let swatch = selectedSwatch
        let customBG = customBackdropCG
        let strokePx = stickerStrokeEnabled ? Float(stickerStrokeWidth) : 0
        processing = true
        workerTask = Task {
            defer {
                if workerGeneration == generation {
                    processing = false
                    workerTask = nil
                }
            }
            do {
                let backdrop: PhotoCutoutEngine.CutoutBackdrop = (swatch == .customPhoto && customBG != nil)
                    ? .custom(customBG!)
                    : swatch.cutoutBackdrop
                let work = Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    return try PhotoCutoutEngine.compose(
                        subject: subject,
                        mask: mask,
                        backdrop: backdrop,
                        whiteStickerStrokePx: strokePx
                    )
                }
                let composed = try await withTaskCancellationHandler {
                    try await work.value
                } onCancel: {
                    work.cancel()
                }
                guard !Task.isCancelled, workerGeneration == generation else { return }
                cutoutComposed = composed.image
                cutoutPNGData = composed.pngData
                savedToRecord = false
                refreshExportFile()
            } catch is CancellationError {
            } catch {
                if workerGeneration == generation {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func clearExportArtifact() {
        exportTask?.cancel()
        exportTask = nil
        exportGeneration &+= 1
        cachedErasePNGData = nil
        if let old = exportURL {
            try? FileManager.default.removeItem(at: old)
            exportURL = nil
        }
    }

    private func refreshExportFile() {
        clearExportArtifact()
        let generation = exportGeneration

        let currentMode = mode
        let eraseCG = eraseWorkingImage
        let existingCutoutPNG = cutoutPNGData
        if currentMode == .erase {
            cachedErasePNGData = nil
            guard eraseCG != nil else { return }
        } else {
            guard existingCutoutPNG != nil else { return }
        }

        let prefix = currentMode == .erase ? "图片擦除-" : "一键抠图-"
        exportTask = Task {
            let work = Task.detached(priority: .userInitiated) { () -> (Data, URL)? in
                try Task.checkCancellation()
                let data: Data
                if currentMode == .erase {
                    guard let cg = eraseCG else { return nil }
                    data = try PhotoImageLoader.encodePNG(cg)
                } else {
                    guard let png = existingCutoutPNG else { return nil }
                    data = png
                }
                try Task.checkCancellation()
                let url = FileManager.default.temporaryDirectory.appendingPathComponent(prefix + UUID().uuidString + ".png")
                try data.write(to: url, options: .atomic)
                return (data, url)
            }
            let result = try? await withTaskCancellationHandler {
                try await work.value
            } onCancel: {
                work.cancel()
            }
            guard !Task.isCancelled, exportGeneration == generation, let (data, url) = result else {
                if let url = result?.1 {
                    try? FileManager.default.removeItem(at: url)
                }
                return
            }
            if currentMode == .erase {
                cachedErasePNGData = data
            }
            if let old = exportURL, old != url {
                try? FileManager.default.removeItem(at: old)
            }
            exportURL = url
        }
    }

    private func saveOutputToPhotos() {
        let png: Data? = (mode == .erase) ? cachedErasePNGData : cutoutPNGData
        guard let png, !savingToPhotos, !processing else { return }
        savingToPhotos = true
        errorMessage = nil
        permissionDenied = false
        Task {
            defer { savingToPhotos = false }
            do {
                try await PhotoLibraryImageSaver.savePNG(png)
                statusMessage = mode == .cutout && selectedSwatch == .transparent
                    ? "已保存透明背景 PNG 到系统相册。"
                    : "已保存到系统相册。"
            } catch {
                permissionDenied = PhotoLibraryImageSaver.isPermissionDenied(error)
                errorMessage = error.localizedDescription
            }
        }
    }

    private func saveOutputToRecord() {
        guard let exportURL else { return }
        do {
            let title = mode == .erase ? "图片擦除" : "一键抠图"
            try onSaveRecord(exportURL, title, sourceName)
            savedToRecord = true
            statusMessage = "已保存到本机「记录」。"
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct PhotoActionSheenBackground: View {
    let tint: Color
    var cornerRadius: CGFloat = 12
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sweepProgress: CGFloat = -1.15

    var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius)
            .fill(
                LinearGradient(
                    colors: [
                        Color(red: 0.05, green: 0.51, blue: 0.99),
                        tint,
                        Color(red: 0.0, green: 0.37, blue: 0.88)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay {
                if !reduceMotion {
                    GeometryReader { proxy in
                        let w = max(proxy.size.width, 120)
                        let h = max(proxy.size.height, 44)
                        LinearGradient(
                            colors: [.clear, .white.opacity(0.20), .white.opacity(0.08), .clear],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: max(46, w * 0.32), height: h * 2.4)
                        .rotationEffect(.degrees(22))
                        .position(x: w * 0.5 + sweepProgress * w * 0.85, y: h * 0.5)
                    }
                    .clipped()
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius)
                    .stroke(
                        LinearGradient(
                            colors: [.white.opacity(0.42), .white.opacity(0.06)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.8
                    )
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear {
                guard !reduceMotion else { return }
                sweepProgress = -1.15
                withAnimation(.easeInOut(duration: 3.8).repeatForever(autoreverses: false)) {
                    sweepProgress = 1.15
                }
            }
    }
}
#endif

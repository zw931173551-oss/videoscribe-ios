import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

enum PhotoStudioError: LocalizedError {
    case unreadableImage
    case imageTooSmall
    case emptyMask
    case noForegroundSubject
    case unsupportedSystemVersion
    case exportFailed

    var errorDescription: String? {
        switch self {
        case .unreadableImage:
            return "无法读取所选图片，请换一张常见格式（JPG / PNG / HEIC）图片重试。"
        case .imageTooSmall:
            return "图片尺寸过小，无法进行 AI 修补。"
        case .emptyMask:
            return "请先涂抹或自动框选需要擦除的文字/水印区域。"
        case .noForegroundSubject:
            return "未从当前图片中识别出可分离的主体，请换一张主体更清晰的照片试试。"
        case .unsupportedSystemVersion:
            return "当前功能需要 iOS 18.1 或更高版本系统。"
        case .exportFailed:
            return "图片导出编码失败，请重试。"
        }
    }
}

struct PhotoBrushStroke: Identifiable, Sendable, Equatable {
    let id: UUID
    var points: [CGPoint] // Normalized [0, 1] top-left coordinates
    var normalizedRadius: CGFloat // Relative to image width

    init(id: UUID = UUID(), points: [CGPoint], normalizedRadius: CGFloat) {
        self.id = id
        self.points = points
        self.normalizedRadius = normalizedRadius
    }
}

enum PhotoImageLoader {
    /// Decodes image bytes into an orientation-normalized sRGB CGImage capped at `maxLongEdge`.
    static func loadNormalizedCGImage(from data: Data, maxLongEdge: Int = 2048) throws -> CGImage {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            throw PhotoStudioError.unreadableImage
        }
        return try createThumbnail(from: source, maxLongEdge: maxLongEdge)
    }

    static func loadNormalizedCGImage(from url: URL, maxLongEdge: Int = 2048) throws -> CGImage {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
            throw PhotoStudioError.unreadableImage
        }
        return try createThumbnail(from: source, maxLongEdge: maxLongEdge)
    }

    private static func createThumbnail(from source: CGImageSource, maxLongEdge: Int) throws -> CGImage {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, maxLongEdge)
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              cg.width > 0, cg.height > 0 else {
            throw PhotoStudioError.unreadableImage
        }
        return cg
    }

    static func encodePNG(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw PhotoStudioError.exportFailed
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw PhotoStudioError.exportFailed
        }
        return data as Data
    }

    static func writePNG(_ image: CGImage, to url: URL) throws -> Data {
        let pngData = try encodePNG(image)
        try pngData.write(to: url, options: .atomic)
        return pngData
    }
}

enum PhotoEraseEngine {
    /// Detects text blocks on-device using Vision OCR and returns top-left normalized rects.
    static func detectTextRects(in cgImage: CGImage) async throws -> [CGRect] {
        try Task.checkCancellation()
        let work = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            request.usesLanguageCorrection = true
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try handler.perform([request])
            try Task.checkCancellation()

            var rects: [CGRect] = []
            for obs in request.results ?? [] {
                guard let candidate = obs.topCandidates(1).first,
                      !candidate.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    continue
                }
                let bb = obs.boundingBox
                let padX: CGFloat = 0.008
                let padY: CGFloat = 0.008
                let x = max(0, bb.origin.x - padX)
                let y = max(0, (1.0 - bb.origin.y - bb.height) - padY)
                let w = min(1.0 - x, bb.width + padX * 2)
                let h = min(1.0 - y, bb.height + padY * 2)
                if w > 0.004, h > 0.004 {
                    rects.append(CGRect(x: x, y: y, width: w, height: h))
                }
            }
            return rects
        }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    /// Rasterizes user brush strokes and auto-detected text boxes into a pixel mask dilated by `dilatePx`.
    static func rasterizeMask(width: Int, height: Int, strokes: [PhotoBrushStroke], rects: [CGRect], dilatePx: Int = 4) -> [Bool] {
        guard width > 0, height > 0 else { return [] }
        let count = width * height
        if strokes.isEmpty && rects.isEmpty {
            return [Bool](repeating: false, count: count)
        }

        var gray = [UInt8](repeating: 0, count: count)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        gray.withUnsafeMutableBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: ptr,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  ) else { return }
            ctx.setFillColor(gray: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

            // Convert top-left normalized coordinates to CGContext bottom-left pixel coordinates.
            ctx.translateBy(x: 0, y: CGFloat(height))
            ctx.scaleBy(x: 1, y: -1)

            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.setStrokeColor(gray: 1, alpha: 1)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)

            for r in rects {
                let pr = CGRect(
                    x: r.origin.x * CGFloat(width),
                    y: r.origin.y * CGFloat(height),
                    width: r.size.width * CGFloat(width),
                    height: r.size.height * CGFloat(height)
                )
                ctx.fill(pr)
            }

            for stroke in strokes where !stroke.points.isEmpty {
                let radiusPx = max(2.0, stroke.normalizedRadius * CGFloat(width))
                let lineW = radiusPx * 2.0
                ctx.setLineWidth(lineW)
                if stroke.points.count == 1 {
                    let p = stroke.points[0]
                    let cx = p.x * CGFloat(width)
                    let cy = p.y * CGFloat(height)
                    ctx.fillEllipse(in: CGRect(x: cx - radiusPx, y: cy - radiusPx, width: lineW, height: lineW))
                } else {
                    ctx.beginPath()
                    for (idx, pt) in stroke.points.enumerated() {
                        let px = pt.x * CGFloat(width)
                        let py = pt.y * CGFloat(height)
                        if idx == 0 {
                            ctx.move(to: CGPoint(x: px, y: py))
                        } else {
                            ctx.addLine(to: CGPoint(x: px, y: py))
                        }
                    }
                    ctx.strokePath()
                }
            }
        }

        let base = gray.map { $0 >= 128 }
        return dilateMask(base, width: width, height: height, radius: dilatePx)
    }

    private static func dilateMask(_ mask: [Bool], width: Int, height: Int, radius: Int) -> [Bool] {
        guard radius > 0 else { return mask }
        // Separable 1D horizontal + vertical dilation keeps cost O(W * H).
        var hOut = [Bool](repeating: false, count: width * height)
        for y in 0..<height {
            let row = y * width
            var run = 0
            for x in 0..<min(radius, width) {
                if mask[row + x] { run += 1 }
            }
            for x in 0..<width {
                let addX = x + radius
                if addX < width, mask[row + addX] { run += 1 }
                let remX = x - radius - 1
                if remX >= 0, mask[row + remX] { run -= 1 }
                if run > 0 { hOut[row + x] = true }
            }
        }
        var vOut = [Bool](repeating: false, count: width * height)
        for x in 0..<width {
            var run = 0
            for y in 0..<min(radius, height) {
                if hOut[y * width + x] { run += 1 }
            }
            for y in 0..<height {
                let addY = y + radius
                if addY < height, hOut[addY * width + x] { run += 1 }
                let remY = y - radius - 1
                if remY >= 0, hOut[remY * width + x] { run -= 1 }
                if run > 0 { vOut[y * width + x] = true }
            }
        }
        return vOut
    }

    /// Runs on-device MI-GAN CoreML inpainting over masked pixels while leaving unmasked background untouched.
    static func erase(cgImage: CGImage, mask: [Bool], progress: (@Sendable (Double) -> Void)? = nil) throws -> CGImage {
        let W = cgImage.width
        let H = cgImage.height
        guard W >= 32, H >= 32 else { throw PhotoStudioError.imageTooSmall }
        guard mask.count == W * H else { throw PhotoStudioError.emptyMask }

        let (origRGB, origAlpha, hasTransparency) = try extractRGBA(from: cgImage, width: W, height: H)
        var resRGB = origRGB

        let components = extractConnectedComponents(mask: mask, width: W, height: H)
        guard !components.isEmpty else { throw PhotoStudioError.emptyMask }

        let engine = try SubtitleAutoV9Engine.MiganCoreMLEngine()
        var weightCache: [Int: [Float]] = [:]

        for (compIdx, comp) in components.enumerated() {
            try Task.checkCancellation()
            let compROI = comp.roi
            let T = SubtitleAutoV9Engine.adaptiveTileSize(
                holeW: compROI.w,
                holeH: compROI.h,
                imgW: W,
                imgH: H
            )
            let margin = max(24, T / 4)
            let xsList = SubtitleAutoV9Engine.makeEvenStarts(compROI.x0, compROI.x1, limit: W, tsz: T, margin: margin)
            let ysList = SubtitleAutoV9Engine.makeEvenStarts(compROI.y0, compROI.y1, limit: H, tsz: T, margin: margin)
            guard let ux0 = xsList.first, let xsLast = xsList.last,
                  let uy0 = ysList.first, let ysLast = ysList.last else {
                continue
            }
            let ux1 = xsLast + T
            let uy1 = ysLast + T
            let uw = ux1 - ux0
            let uh = uy1 - uy0
            let w2d: [Float]
            if let cached = weightCache[T] {
                w2d = cached
            } else {
                let built = SubtitleAutoV9Engine.makeTileWeight(T)
                weightCache[T] = built
                w2d = built
            }

            var acc = [Float](repeating: 0, count: uw * uh * 3)
            var wacc = [Float](repeating: 0, count: uw * uh)

            let rw = compROI.w, rh = compROI.h
            var compMaskROI = [Bool](repeating: false, count: rw * rh)
            for ly in 0..<rh {
                let gy = compROI.y0 + ly
                for lx in 0..<rw {
                    let gx = compROI.x0 + lx
                    if comp.labels[gy * W + gx] == comp.labelID {
                        compMaskROI[ly * rw + lx] = true
                    }
                }
            }

            let totalTiles = max(1, xsList.count * ysList.count)
            var doneTiles = 0

            for ty0 in ysList {
                for tx0 in xsList {
                    try Task.checkCancellation()
                    var hasHole = false
                    var thole = [Bool](repeating: false, count: T * T)
                    for y in 0..<T {
                        let gy = ty0 + y
                        let gRow = gy * W
                        let dRow = y * T
                        for x in 0..<T {
                            let gx = tx0 + x
                            if mask[gRow + gx] {
                                thole[dRow + x] = true
                                if comp.labels[gRow + gx] == comp.labelID {
                                    hasHole = true
                                }
                            }
                        }
                    }
                    if hasHole {
                        var patchRGB = [UInt8](repeating: 0, count: T * T * 3)
                        origRGB.withUnsafeBufferPointer { srcBuf in
                            patchRGB.withUnsafeMutableBufferPointer { dstBuf in
                                guard let srcBase = srcBuf.baseAddress, let dstBase = dstBuf.baseAddress else { return }
                                for y in 0..<T {
                                    let sOff = ((ty0 + y) * W + tx0) * 3
                                    _ = memcpy(dstBase + y * T * 3, srcBase + sOff, T * 3)
                                }
                            }
                        }
                        let pred = try engine.runTile(rgbPatch: patchRGB, hole: thole, tileSize: T, rot180: false)
                        for y in 0..<T {
                            let uy = ty0 + y - uy0
                            let aRow = uy * uw + (tx0 - ux0)
                            let pRow = y * T
                            for x in 0..<T {
                                let w = w2d[pRow + x]
                                let aIdx = aRow + x
                                let pIdx = (pRow + x) * 3
                                acc[aIdx * 3] += pred[pIdx] * w
                                acc[aIdx * 3 + 1] += pred[pIdx + 1] * w
                                acc[aIdx * 3 + 2] += pred[pIdx + 2] * w
                                wacc[aIdx] += w
                            }
                        }
                    }
                    doneTiles += 1
                    let fraction = (Double(compIdx) + Double(doneTiles) / Double(totalTiles)) / Double(components.count)
                    progress?(min(0.99, max(0.02, fraction)))
                }
            }

            SubtitleAutoV9Engine.blendFeatheredPatch(
                resRGB: &resRGB,
                origRGB: origRGB,
                imgW: W,
                imgH: H,
                compMaskLocal: compMaskROI,
                roi: compROI,
                acc: acc,
                wacc: wacc,
                ux0: ux0,
                uy0: uy0,
                uw: uw,
                uh: uh,
                featherPx: 4,
                outwardThinBlend: false
            )
        }

        var outAlpha: [UInt8]?
        if hasTransparency {
            var composedAlpha = origAlpha
            for p in 0..<(W * H) where mask[p] {
                composedAlpha[p] = 255
            }
            outAlpha = composedAlpha
        }
        progress?(1.0)
        return try makeCGImage(fromRGB: resRGB, alpha: outAlpha, hasTransparency: hasTransparency, width: W, height: H)
    }

    private struct MaskComponent {
        let labelID: Int32
        let roi: SubtitleAutoV9Engine.ROI
        let labels: [Int32]
    }

    private static func extractConnectedComponents(mask: [Bool], width: Int, height: Int) -> [MaskComponent] {
        // Group spatially close brush strokes/boxes (gap <= 24px) into shared components so context tiles align cleanly.
        var labels = [Int32](repeating: 0, count: width * height)
        var components: [(id: Int32, x0: Int, y0: Int, x1: Int, y1: Int)] = []
        var nextID: Int32 = 1
        var stack: [Int] = []
        stack.reserveCapacity(4096)

        for startIdx in 0..<(width * height) {
            guard mask[startIdx], labels[startIdx] == 0 else { continue }
            let cid = nextID
            nextID += 1
            labels[startIdx] = cid
            stack.removeAll(keepingCapacity: true)
            stack.append(startIdx)
            let sy = startIdx / width, sx = startIdx - sy * width
            var minX = sx, maxX = sx, minY = sy, maxY = sy

            while let p = stack.popLast() {
                let y = p / width, x = p - y * width
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }

                let yLo = max(0, y - 1), yHi = min(height - 1, y + 1)
                let xLo = max(0, x - 1), xHi = min(width - 1, x + 1)
                for ny in yLo...yHi {
                    let row = ny * width
                    for nx in xLo...xHi {
                        let np = row + nx
                        if mask[np], labels[np] == 0 {
                            labels[np] = cid
                            stack.append(np)
                        }
                    }
                }
            }
            components.append((cid, minX, minY, maxX + 1, maxY + 1))
        }

        guard !components.isEmpty else { return [] }
        // Merge components whose bounding boxes are within 36px of each other to avoid redundant overlapping inference.
        var parent = Array(0..<components.count)
        func find(_ x: Int) -> Int {
            var v = x
            while parent[v] != v {
                parent[v] = parent[parent[v]]
                v = parent[v]
            }
            return v
        }
        let mergeGap = 36
        for i in 0..<components.count {
            for j in (i + 1)..<components.count {
                let a = components[i], b = components[j]
                if a.x0 - mergeGap <= b.x1 && b.x0 - mergeGap <= a.x1 &&
                    a.y0 - mergeGap <= b.y1 && b.y0 - mergeGap <= a.y1 {
                    let ra = find(i), rb = find(j)
                    if ra != rb { parent[rb] = ra }
                }
            }
        }
        var rootMap: [Int: (id: Int32, x0: Int, y0: Int, x1: Int, y1: Int)] = [:]
        var remapLabel = [Int32](repeating: 0, count: Int(nextID))
        for i in 0..<components.count {
            let root = find(i)
            let c = components[i]
            if let existing = rootMap[root] {
                rootMap[root] = (
                    existing.id,
                    min(existing.x0, c.x0),
                    min(existing.y0, c.y0),
                    max(existing.x1, c.x1),
                    max(existing.y1, c.y1)
                )
            } else {
                rootMap[root] = c
            }
            remapLabel[Int(c.id)] = rootMap[root]!.id
        }
        if rootMap.count < components.count {
            for i in 0..<labels.count where labels[i] > 0 {
                labels[i] = remapLabel[Int(labels[i])]
            }
        }
        return rootMap.values
            .sorted { ($0.y0, $0.x0) < ($1.y0, $1.x0) }
            .map {
                MaskComponent(
                    labelID: $0.id,
                    roi: SubtitleAutoV9Engine.ROI.clamped(x0: $0.x0, y0: $0.y0, x1: $0.x1, y1: $0.y1, width: width, height: height),
                    labels: labels
                )
            }
    }

    private static func extractRGBA(from cgImage: CGImage, width: Int, height: Int) throws -> (rgb: [UInt8], alpha: [UInt8], hasTransparency: Bool) {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ok = rgba.withUnsafeMutableBytes { buf -> Bool in
            guard let ptr = buf.baseAddress,
                  let ctx = CGContext(
                      data: ptr,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width * 4,
                      space: cs,
                      bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return false }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard ok else { throw PhotoStudioError.unreadableImage }
        let pixelCount = width * height
        var rgb = [UInt8](repeating: 0, count: pixelCount * 3)
        var alpha = [UInt8](repeating: 255, count: pixelCount)
        var hasTransparency = false
        for p in 0..<pixelCount {
            let so = p * 4
            let do_ = p * 3
            rgb[do_] = rgba[so]
            rgb[do_ + 1] = rgba[so + 1]
            rgb[do_ + 2] = rgba[so + 2]
            let a = rgba[so + 3]
            alpha[p] = a
            if a < 255 { hasTransparency = true }
        }
        return (rgb, alpha, hasTransparency)
    }

    private static func makeCGImage(fromRGB rgb: [UInt8], alpha: [UInt8]?, hasTransparency: Bool, width: Int, height: Int) throws -> CGImage {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for p in 0..<(width * height) {
            let so = p * 3
            let do_ = p * 4
            rgba[do_] = rgb[so]
            rgba[do_ + 1] = rgb[so + 1]
            rgba[do_ + 2] = rgb[so + 2]
            if hasTransparency, let alpha {
                rgba[do_ + 3] = alpha[p]
            }
        }
        let data = Data(rgba)
        guard let provider = CGDataProvider(data: data as CFData) else {
            throw PhotoStudioError.exportFailed
        }
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let alphaInfo: CGImageAlphaInfo = hasTransparency ? .premultipliedLast : .noneSkipLast
        guard let cg = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | alphaInfo.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else {
            throw PhotoStudioError.exportFailed
        }
        return cg
    }
}

enum PhotoCutoutEngine {
    enum CutoutBackdrop {
        case transparent
        case solid(r: CGFloat, g: CGFloat, b: CGFloat)
        case custom(CGImage)
    }

    private static let sharedCIContext = CIContext(options: [.useSoftwareRenderer: false])

    /// Segments foreground subject(s) on-device using Vision (iOS 17+ / macOS 14+, 0 MB extra model).
    static func extractForegroundMask(from cgImage: CGImage) async throws -> (mask: CIImage, instanceCount: Int) {
        try Task.checkCancellation()
        let work = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let request = VNGenerateForegroundInstanceMaskRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try handler.perform([request])
            try Task.checkCancellation()
            guard let observation = request.results?.first, !observation.allInstances.isEmpty else {
                throw PhotoStudioError.noForegroundSubject
            }
            let maskBuffer = try observation.generateScaledMaskForImage(
                forInstances: observation.allInstances,
                from: handler
            )
            return (CIImage(cvPixelBuffer: maskBuffer), observation.allInstances.count)
        }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    /// Composites the segmented foreground onto transparent/solid/custom backdrop with optional white sticker stroke.
    static func compose(subject: CGImage, mask: CIImage, backdrop: CutoutBackdrop, whiteStickerStrokePx: Float = 0) throws -> (image: CGImage, pngData: Data) {
        let subjectCI = CIImage(cgImage: subject)
        let extent = subjectCI.extent
        let alignedMask: CIImage
        if mask.extent.size != extent.size {
            let sx = extent.width / max(1, mask.extent.width)
            let sy = extent.height / max(1, mask.extent.height)
            alignedMask = mask
                .transformed(by: CGAffineTransform(translationX: -mask.extent.origin.x, y: -mask.extent.origin.y))
                .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                .cropped(to: extent)
        } else {
            alignedMask = mask.cropped(to: extent)
        }

        let backgroundCI: CIImage
        switch backdrop {
        case .transparent:
            backgroundCI = CIImage.clear.cropped(to: extent)
        case .solid(let r, let g, let b):
            backgroundCI = CIImage(color: CIColor(red: r, green: g, blue: b, alpha: 1)).cropped(to: extent)
        case .custom(let bgCG):
            let rawBG = CIImage(cgImage: bgCG)
            let scale = max(extent.width / max(1, rawBG.extent.width), extent.height / max(1, rawBG.extent.height))
            let scaled = rawBG
                .transformed(by: CGAffineTransform(translationX: -rawBG.extent.origin.x, y: -rawBG.extent.origin.y))
                .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let dx = (extent.width - scaled.extent.width) * 0.5
            let dy = (extent.height - scaled.extent.height) * 0.5
            backgroundCI = scaled.transformed(by: CGAffineTransform(translationX: dx, y: dy)).cropped(to: extent)
        }

        var intermediateBG = backgroundCI
        if whiteStickerStrokePx > 0.5,
           let morph = CIFilter(name: "CIMorphologyMaximum", parameters: [
               kCIInputImageKey: alignedMask,
               kCIInputRadiusKey: whiteStickerStrokePx
           ]),
           let dilated = morph.outputImage?.cropped(to: extent) {
            let whiteFill = CIImage(color: CIColor.white).cropped(to: extent)
            if let strokeBlend = CIFilter(name: "CIBlendWithMask", parameters: [
                kCIInputImageKey: whiteFill,
                kCIInputBackgroundImageKey: intermediateBG,
                kCIInputMaskImageKey: dilated
            ]),
               let withStroke = strokeBlend.outputImage?.cropped(to: extent) {
                intermediateBG = withStroke
            }
        }

        guard let finalBlend = CIFilter(name: "CIBlendWithMask", parameters: [
            kCIInputImageKey: subjectCI,
            kCIInputBackgroundImageKey: intermediateBG,
            kCIInputMaskImageKey: alignedMask
        ]),
              let composed = finalBlend.outputImage?.cropped(to: extent),
              let rendered = sharedCIContext.createCGImage(composed, from: extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else {
            throw PhotoStudioError.exportFailed
        }

        let pngData = try PhotoImageLoader.encodePNG(rendered)
        return (rendered, pngData)
    }
}

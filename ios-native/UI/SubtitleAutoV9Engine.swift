import Foundation
import AVFoundation
import Accelerate
import CoreGraphics
import CoreImage
import CoreML
import Vision

/// On-device V9 zero-box subtitle, backing-plate, and watermark removal engine backed by
/// halo-windowed mmap storage, adaptive-context CoreML MI-GAN, and feathered blending.
enum SubtitleAutoV9Engine {
    enum QualityTier: String, CaseIterable, Sendable, Equatable {
        case balanced
        case seamless
    }

    /// Configuration toggles for automatic on-device subtitle, title, watermark removal,
    /// quality tier selection, and middle-screen UI card protection.
    struct AutoOptions: Sendable, Equatable {
        var removeBottomSubtitles: Bool = true
        var removeMidSubtitles: Bool = true
        var removeTopTitles: Bool = true
        var removeWatermarks: Bool = true
        var protectMidScreenUI: Bool = true
        var qualityTier: QualityTier = .balanced

        var hasAnyRemovalTarget: Bool {
            removeBottomSubtitles || removeMidSubtitles || removeTopTitles || removeWatermarks
        }

        static let `default` = AutoOptions()
    }

    /// Normalized overlay preview bounding box (top-left origin, 0...1 coordinates)
    /// used by the UI preview frame to visualize removal vs protected regions.
    struct PreviewOverlayBox: Sendable, Equatable, Identifiable {
        enum Kind: Sendable, Equatable {
            case bottomSubtitle
            case midSubtitle
            case topTitle
            case watermark
            case protectedUI
        }

        let id: String
        let rect: CGRect
        let kind: Kind
    }

    static var supportsNeuralInpainting: Bool {
        if #available(iOS 18.1, macOS 15.0, *) { return true }
        return false
    }

    struct Error: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    struct OCRDet {
        var frame: Int
        var x0: Double
        var y0: Double
        var x1: Double
        var y1: Double
        var cx: Double { 0.5 * (x0 + x1) }
        var cy: Double { 0.5 * (y0 + y1) }
        var w: Double { x1 - x0 }
        var h: Double { y1 - y0 }
        var text: String
        var score: Float
        var angle: Double
    }

    private struct OverlayTrack {
        var text: String
        var items: [OCRDet]
    }

    private struct StaticRegion {
        var x0: Double
        var y0: Double
        var x1: Double
        var y1: Double
        var items: [OCRDet]
    }

    struct ROI: Sendable {
        let x0: Int
        let y0: Int
        let x1: Int
        let y1: Int
        var w: Int { max(0, x1 - x0) }
        var h: Int { max(0, y1 - y0) }
        var isEmpty: Bool { x1 <= x0 || y1 <= y0 }

        static func clamped(x0: Int, y0: Int, x1: Int, y1: Int, width: Int, height: Int) -> ROI {
            let cx0 = max(0, min(width, x0))
            let cy0 = max(0, min(height, y0))
            let cx1 = max(cx0, min(width, x1))
            let cy1 = max(cy0, min(height, y1))
            return ROI(x0: cx0, y0: cy0, x1: cx1, y1: cy1)
        }
    }

    private struct Mat3 {
        // Row-major 3x3 homography
        var m: (Double, Double, Double, Double, Double, Double, Double, Double, Double)

        static let identity = Mat3(m: (1, 0, 0, 0, 1, 0, 0, 0, 1))

        func mul(_ o: Mat3) -> Mat3 {
            let a = m, b = o.m
            return Mat3(m: (
                a.0 * b.0 + a.1 * b.3 + a.2 * b.6, a.0 * b.1 + a.1 * b.4 + a.2 * b.7, a.0 * b.2 + a.1 * b.5 + a.2 * b.8,
                a.3 * b.0 + a.4 * b.3 + a.5 * b.6, a.3 * b.1 + a.4 * b.4 + a.5 * b.7, a.3 * b.2 + a.4 * b.5 + a.5 * b.8,
                a.6 * b.0 + a.7 * b.3 + a.8 * b.6, a.6 * b.1 + a.7 * b.4 + a.8 * b.7, a.6 * b.2 + a.7 * b.5 + a.8 * b.8
            ))
        }

        func inv() -> Mat3? {
            let (a, b, c, d, e, f, g, h, i) = m
            let A = e * i - f * h, B = -(d * i - f * g), C = d * h - e * g
            let D = -(b * i - c * h), E = a * i - c * g, F = -(a * h - b * g)
            let G = b * f - c * e, H = -(a * f - c * d), I = a * e - b * d
            let det = a * A + b * B + c * C
            guard abs(det) > 1e-12 else { return nil }
            let invDet = 1.0 / det
            return Mat3(m: (A * invDet, D * invDet, G * invDet,
                            B * invDet, E * invDet, H * invDet,
                            C * invDet, F * invDet, I * invDet))
        }

        @inline(__always)
        func apply(_ x: Double, _ y: Double) -> (Double, Double) {
            let w = m.6 * x + m.7 * y + m.8
            let iw = abs(w) > 1e-9 ? (1.0 / w) : 1.0
            return ((m.0 * x + m.1 * y + m.2) * iw, (m.3 * x + m.4 * y + m.5) * iw)
        }
    }

    // MARK: - Temp Export Registry & Orphan Cleanup

    private final class ExportRegistry: @unchecked Sendable {
        static let shared = ExportRegistry()
        private let lock = NSLock()
        private var activeCount = 0

        func beginExport() {
            let shouldSweepAll: Bool
            lock.lock()
            shouldSweepAll = (activeCount == 0)
            activeCount += 1
            lock.unlock()
            sweepOrphanTempFiles(sweepAllV9: shouldSweepAll)
        }

        func endExport() {
            lock.lock()
            activeCount = max(0, activeCount - 1)
            lock.unlock()
        }

        private func sweepOrphanTempFiles(sweepAllV9: Bool) {
            let tmp = FileManager.default.temporaryDirectory
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: tmp, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]
            ) else { return }
            let cutoff = Date().addingTimeInterval(-7200)
            for url in items {
                let name = url.lastPathComponent
                let isV9 = name.hasPrefix("v9-rgb-") || name.hasPrefix("v9-m-") || name.hasPrefix("v9-carry-") || name.hasPrefix("v9-bank-")
                let isSubTemp = name.hasPrefix("subtitle-auto-") || name.hasPrefix("subtitle-picture-") ||
                    name.hasPrefix("subtitle-source-") || name.hasPrefix("subtitle-reference-")
                guard isV9 || isSubTemp else { continue }
                if isV9 && sweepAllV9 {
                    try? FileManager.default.removeItem(at: url)
                } else if let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                          mtime < cutoff {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    private final class MonotonicProgress: @unchecked Sendable {
        private let lock = NSLock()
        private var highWater: Double = 0.0
        private let sink: @Sendable (Double, String) -> Void

        init(_ sink: @escaping @Sendable (Double, String) -> Void) {
            self.sink = sink
        }

        func report(_ value: Double, _ message: String) {
            let clamped = min(1.0, max(0.0, value.isFinite ? value : 0.0))
            let monotonic: Double
            lock.lock()
            highWater = max(highWater, clamped)
            monotonic = highWater
            lock.unlock()
            sink(monotonic, message)
        }
    }

    // MARK: - Memory-Mapped Windowed Store

    final class MappedFrameStore: @unchecked Sendable {
        let width: Int
        let height: Int
        let frameCount: Int
        let bytesPerFrame: Int
        let ptsList: [CMTime]
        private let fileURL: URL
        private var mappedData: Data?
        private var cleaned = false

        init(width: Int, height: Int, ptsList: [CMTime], rgbFileURL: URL) throws {
            self.width = width
            self.height = height
            self.frameCount = ptsList.count
            self.bytesPerFrame = width * height * 3
            self.ptsList = ptsList
            self.fileURL = rgbFileURL
            self.mappedData = try Data(contentsOf: rgbFileURL, options: [.alwaysMapped])
        }

        func release() {
            if !cleaned {
                cleaned = true
                mappedData = nil
                try? FileManager.default.removeItem(at: fileURL)
            }
        }

        deinit {
            release()
        }

        @discardableResult
        func withFrameBytes(_ index: Int, _ body: (UnsafePointer<UInt8>) throws -> Void) rethrows -> Bool {
            let safeIdx = max(0, min(frameCount - 1, index))
            let offset = safeIdx * bytesPerFrame
            guard !cleaned, let data = mappedData else { return false }
            return try data.withUnsafeBytes { raw in
                guard let baseAddr = raw.baseAddress, offset + bytesPerFrame <= raw.count else { return false }
                let base = baseAddr.assumingMemoryBound(to: UInt8.self).advanced(by: offset)
                try body(base)
                return true
            }
        }

        func withFrameBytesOrNil<R>(_ index: Int, _ body: (UnsafePointer<UInt8>) throws -> R) rethrows -> R? {
            let safeIdx = max(0, min(frameCount - 1, index))
            let offset = safeIdx * bytesPerFrame
            guard !cleaned, let data = mappedData else { return nil }
            return try data.withUnsafeBytes { raw in
                guard let baseAddr = raw.baseAddress, offset + bytesPerFrame <= raw.count else { return nil }
                let base = baseAddr.assumingMemoryBound(to: UInt8.self).advanced(by: offset)
                return try body(base)
            }
        }

        func withAllFrameBytes(_ body: (UnsafePointer<UInt8>, Int) throws -> Void) throws {
            guard !cleaned, let data = mappedData else {
                throw SubtitleAutoV9Engine.Error("内部帧缓存已释放，请重试导出。")
            }
            try data.withUnsafeBytes { raw in
                guard let baseAddr = raw.baseAddress else {
                    throw SubtitleAutoV9Engine.Error("内部帧缓存地址无效，请重试导出。")
                }
                let base = baseAddr.assumingMemoryBound(to: UInt8.self)
                try body(base, bytesPerFrame)
            }
        }

        func readRGBPatch(frame index: Int, roi: ROI) -> [UInt8] {
            let c = ROI.clamped(x0: roi.x0, y0: roi.y0, x1: roi.x1, y1: roi.y1, width: width, height: height)
            guard !c.isEmpty else { return [] }
            var out = [UInt8](repeating: 0, count: c.w * c.h * 3)
            let ok = withFrameBytes(index) { ptr in
                out.withUnsafeMutableBufferPointer { dst in
                    guard let dstBase = dst.baseAddress else { return }
                    for r in 0..<c.h {
                        let srcOff = ((c.y0 + r) * width + c.x0) * 3
                        let dstOff = r * c.w * 3
                        _ = memcpy(dstBase + dstOff, ptr + srcOff, c.w * 3)
                    }
                }
            }
            return ok ? out : []
        }

        func readFullFrameRGBThrows(_ index: Int) throws -> [UInt8] {
            var out = [UInt8](repeating: 0, count: bytesPerFrame)
            let ok = withFrameBytes(index) { ptr in
                out.withUnsafeMutableBufferPointer { dst in
                    guard let dstBase = dst.baseAddress else { return }
                    _ = memcpy(dstBase, ptr, bytesPerFrame)
                }
            }
            guard ok else {
                throw SubtitleAutoV9Engine.Error("内部帧缓存已释放，请重试导出。")
            }
            return out
        }

        /// Streaming zero-intermediate median & stddev directly over mmap UInt8 frame pages.
        func patchMedianAndStd(frames: [Int], roi: ROI) -> ([Float], [Float]) {
            let c = ROI.clamped(x0: roi.x0, y0: roi.y0, x1: roi.x1, y1: roi.y1, width: width, height: height)
            let count = c.w * c.h
            let k = frames.count
            var med = [Float](repeating: 0, count: count * 3)
            var stdMap = [Float](repeating: 0, count: count)
            guard count > 0, k > 0, let data = mappedData else { return (med, stdMap) }

            var frameOffsets = [Int](repeating: 0, count: k)
            for j in 0..<k {
                let safeIdx = max(0, min(frameCount - 1, frames[j]))
                frameOffsets[j] = safeIdx * bytesPerFrame
            }
            var colU8 = [UInt8](repeating: 0, count: k)
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for r in 0..<c.h {
                    let rowPixelBase = ((c.y0 + r) * width + c.x0) * 3
                    let dstPixelRow = r * c.w
                    for col in 0..<c.w {
                        let p = dstPixelRow + col
                        let o = p * 3
                        let srcPixelOffset = rowPixelBase + col * 3
                        var stdSum: Float = 0
                        for ch in 0..<3 {
                            var sum = 0
                            for j in 0..<k {
                                let v = base[frameOffsets[j] + srcPixelOffset + ch]
                                colU8[j] = v
                                sum += Int(v)
                            }
                            let mean = Float(sum) / Float(k)
                            var sq: Float = 0
                            for j in 0..<k {
                                let d = Float(colU8[j]) - mean
                                sq += d * d
                            }
                            stdSum += sqrt(sq / Float(k))
                            colU8.sort()
                            med[o + ch] = k % 2 == 1
                                ? Float(colU8[k / 2])
                                : 0.5 * (Float(colU8[k / 2 - 1]) + Float(colU8[k / 2]))
                        }
                        stdMap[p] = stdSum / 3.0
                    }
                }
            }
            return (med, stdMap)
        }
    }

    // Sparse/compact per-window boolean masks backed by mmap
    final class WindowMasks: @unchecked Sendable {
        let count: Int
        let width: Int
        let height: Int
        private let fileURL: URL
        private var mmapPtr: UnsafeMutablePointer<UInt8>?
        private let byteLength: Int

        init(count: Int, width: Int, height: Int) throws {
            self.count = count
            self.width = width
            self.height = height
            self.byteLength = max(4096, count * width * height)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("v9-m-" + UUID().uuidString + ".bin")
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                throw Error("无法创建临时遮罩缓存文件。")
            }
            let fd = open(url.path, O_RDWR | O_CREAT, S_IRUSR | S_IWUSR)
            guard fd >= 0 else {
                try? FileManager.default.removeItem(at: url)
                throw Error("无法打开临时遮罩缓存文件。")
            }
            defer { close(fd) }
            guard ftruncate(fd, off_t(byteLength)) == 0 else {
                try? FileManager.default.removeItem(at: url)
                throw Error("无法分配临时遮罩缓存空间。")
            }
            guard let ptr = mmap(nil, byteLength, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0),
                  ptr != MAP_FAILED else {
                try? FileManager.default.removeItem(at: url)
                throw Error("无法映射临时遮罩缓存。")
            }
            self.fileURL = url
            self.mmapPtr = ptr.assumingMemoryBound(to: UInt8.self)
        }

        func release() {
            if let ptr = mmapPtr {
                munmap(ptr, byteLength)
                mmapPtr = nil
            }
            try? FileManager.default.removeItem(at: fileURL)
        }

        deinit {
            release()
        }

        @inline(__always)
        func framePtr(_ i: Int) -> UnsafeMutablePointer<UInt8> {
            mmapPtr!.advanced(by: i * width * height)
        }

        func orPatch(frame i: Int, roi: ROI, mask: [Bool]) {
            guard i >= 0 && i < count, !roi.isEmpty, mask.count == roi.w * roi.h else { return }
            let x0 = max(0, roi.x0), y0 = max(0, roi.y0)
            let x1 = min(width, roi.x1), y1 = min(height, roi.y1)
            guard x1 > x0 && y1 > y0 else { return }
            let dst = framePtr(i)
            for y in y0..<y1 {
                let dOff = y * width
                let sOff = (y - roi.y0) * roi.w - roi.x0
                for x in x0..<x1 where mask[sOff + x] {
                    dst[dOff + x] = 1
                }
            }
        }

        func readROI(frame i: Int, roi: ROI) -> [Bool] {
            guard i >= 0 && i < count, !roi.isEmpty else { return [] }
            let src = framePtr(i)
            var out = [Bool](repeating: false, count: roi.w * roi.h)
            let x0 = max(0, roi.x0), y0 = max(0, roi.y0)
            let x1 = min(width, roi.x1), y1 = min(height, roi.y1)
            guard x1 > x0 && y1 > y0 else { return out }
            for y in y0..<y1 {
                let sOff = y * width
                let dOff = (y - roi.y0) * roi.w - roi.x0
                for x in x0..<x1 {
                    out[dOff + x] = src[sOff + x] != 0
                }
            }
            return out
        }
    }

    // MARK: - Orientation, Color Properties & Adaptive Tile Helpers

    private enum OrthogonalRotation {
        case identity
        case rot90CW    // vImage rotationConstant = 3
        case rot180     // vImage rotationConstant = 2
        case rot270CW   // vImage rotationConstant = 1
        case arbitrary(CGAffineTransform)
    }

    private static func classifyTransform(_ t: CGAffineTransform, naturalSize: CGSize) -> OrthogonalRotation {
        if t.isIdentity { return .identity }
        let eps = 1e-3
        let a = t.a, b = t.b, c = t.c, d = t.d
        if abs(a - 1) < eps && abs(b) < eps && abs(c) < eps && abs(d - 1) < eps {
            return .identity
        }
        if abs(a) < eps && abs(b - 1) < eps && abs(c + 1) < eps && abs(d) < eps {
            return .rot90CW
        }
        if abs(a + 1) < eps && abs(b) < eps && abs(c) < eps && abs(d + 1) < eps {
            return .rot180
        }
        if abs(a) < eps && abs(b + 1) < eps && abs(c - 1) < eps && abs(d) < eps {
            return .rot270CW
        }
        let rect = CGRect(origin: .zero, size: naturalSize)
        let mapped = rect.applying(t).standardized
        let upright = t.concatenating(CGAffineTransform(translationX: -mapped.minX, y: -mapped.minY))
        return .arbitrary(upright)
    }

    private static func extractColorProperties(from videoTrack: AVAssetTrack, width: Int, height: Int) async -> [String: Any]? {
        guard let formats = try? await videoTrack.load(.formatDescriptions),
              let desc = formats.first,
              let ext = CMFormatDescriptionGetExtensions(desc) as? [CFString: Any] else {
            if max(width, height) >= 720 {
                return [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
                ]
            }
            return nil
        }

        var primaries = ext[kCVImageBufferColorPrimariesKey] as? String
        var transfer = ext[kCVImageBufferTransferFunctionKey] as? String
        var matrix = ext[kCVImageBufferYCbCrMatrixKey] as? String

        if primaries == (kCVImageBufferColorPrimaries_P3_D65 as String) {
            primaries = AVVideoColorPrimaries_P3_D65
        } else if primaries == (kCVImageBufferColorPrimaries_ITU_R_709_2 as String) {
            primaries = AVVideoColorPrimaries_ITU_R_709_2
        } else if primaries == (kCVImageBufferColorPrimaries_SMPTE_C as String) {
            primaries = AVVideoColorPrimaries_SMPTE_C
        } else if primaries == (kCVImageBufferColorPrimaries_EBU_3213 as String) {
            #if os(macOS)
            primaries = AVVideoColorPrimaries_EBU_3213
            #else
            primaries = AVVideoColorPrimaries_SMPTE_C
            #endif
        } else if primaries == nil {
            if max(width, height) >= 720 {
                primaries = AVVideoColorPrimaries_ITU_R_709_2
            }
        } else {
            primaries = (max(width, height) >= 720) ? AVVideoColorPrimaries_ITU_R_709_2 : AVVideoColorPrimaries_SMPTE_C
        }

        if transfer == (kCVImageBufferTransferFunction_ITU_R_709_2 as String) ||
           transfer == (kCVImageBufferTransferFunction_sRGB as String) {
            transfer = AVVideoTransferFunction_ITU_R_709_2
        } else if transfer == (kCVImageBufferTransferFunction_SMPTE_240M_1995 as String) {
            #if os(macOS)
            transfer = AVVideoTransferFunction_SMPTE_240M_1995
            #else
            transfer = AVVideoTransferFunction_ITU_R_709_2
            #endif
        } else if transfer == nil {
            if primaries != nil {
                transfer = AVVideoTransferFunction_ITU_R_709_2
            }
        } else {
            transfer = AVVideoTransferFunction_ITU_R_709_2
        }

        if matrix == (kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String) {
            matrix = AVVideoYCbCrMatrix_ITU_R_709_2
        } else if matrix == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String) {
            matrix = AVVideoYCbCrMatrix_ITU_R_601_4
        } else if matrix == (kCVImageBufferYCbCrMatrix_SMPTE_240M_1995 as String) {
            #if os(macOS)
            matrix = AVVideoYCbCrMatrix_SMPTE_240M_1995
            #else
            matrix = AVVideoYCbCrMatrix_ITU_R_601_4
            #endif
        } else if matrix == nil {
            if primaries != nil {
                #if os(macOS)
                let isSD = (primaries == AVVideoColorPrimaries_SMPTE_C || primaries == AVVideoColorPrimaries_EBU_3213)
                #else
                let isSD = (primaries == AVVideoColorPrimaries_SMPTE_C)
                #endif
                matrix = isSD ? AVVideoYCbCrMatrix_ITU_R_601_4 : AVVideoYCbCrMatrix_ITU_R_709_2
            }
        } else {
            #if os(macOS)
            let isSD = (primaries == AVVideoColorPrimaries_SMPTE_C || primaries == AVVideoColorPrimaries_EBU_3213)
            #else
            let isSD = (primaries == AVVideoColorPrimaries_SMPTE_C)
            #endif
            matrix = isSD ? AVVideoYCbCrMatrix_ITU_R_601_4 : AVVideoYCbCrMatrix_ITU_R_709_2
        }

        guard let p = primaries, let tf = transfer, let mx = matrix else {
            return nil
        }
        return [
            AVVideoColorPrimariesKey: p,
            AVVideoTransferFunctionKey: tf,
            AVVideoYCbCrMatrixKey: mx,
        ]
    }

    // MARK: - Public Entry Point & Preview Inspector

    /// Analyzes a single still frame and returns normalized preview bounding boxes indicating
    /// which areas will be removed vs protected according to `options`.
    static func inspectPreviewBoxes(cgImage: CGImage, options: AutoOptions = .default) -> [PreviewOverlayBox] {
        let W = cgImage.width
        let H = cgImage.height
        guard W >= 32 && H >= 32 else { return [] }
        let dets = (try? recognizeTextLines(cgImage: cgImage, frameIndex: 0, W: W, H: H, allowSingleCharTopTitle: true)) ?? []
        guard !dets.isEmpty else { return [] }

        var boxes: [PreviewOverlayBox] = []
        let previewRGB: [UInt8]? = {
            var rgba = [UInt8](repeating: 0, count: W * H * 4)
            let space = CGColorSpaceCreateDeviceRGB()
            var ok = false
            rgba.withUnsafeMutableBytes { ptr in
                if let base = ptr.baseAddress,
                   let ctx = CGContext(
                       data: base, width: W, height: H, bitsPerComponent: 8,
                       bytesPerRow: W * 4, space: space,
                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                   ) {
                    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: W, height: H))
                    ok = true
                }
            }
            guard ok else { return nil }
            var rgb = [UInt8](repeating: 0, count: W * H * 3)
            for p in 0..<(W * H) {
                rgb[p * 3] = rgba[p * 4]
                rgb[p * 3 + 1] = rgba[p * 4 + 1]
                rgb[p * 3 + 2] = rgba[p * 4 + 2]
            }
            return rgb
        }()
        let uiROI = options.protectMidScreenUI ? detectMidScreenUIRect(dets: dets, rgb: previewRGB, W: W, H: H) : nil
        if let uiROI, !uiROI.isEmpty {
            let norm = CGRect(
                x: Double(uiROI.x0) / Double(W),
                y: Double(uiROI.y0) / Double(H),
                width: Double(uiROI.w) / Double(W),
                height: Double(uiROI.h) / Double(H)
            )
            boxes.append(PreviewOverlayBox(id: "ui-\(uiROI.x0)-\(uiROI.y0)", rect: norm, kind: .protectedUI))
        }

        let dH = Double(H), dW = Double(W)
        let bottomLines = clusterHorizontalLines(
            dets.filter { d in
                d.cy >= 0.68 * dH && d.cy <= 0.96 * dH && d.angle <= 4.0 && !overlapsROI(d, uiROI, pad: 4)
            },
            W: W
        )
        if options.removeBottomSubtitles {
            for (idx, line) in bottomLines.enumerated() {
                let r = paddedBottomRect(x0: line.x0, y0: line.y0, x1: line.x1, y1: line.y1, W: W, H: H, uiROI: uiROI)
                if !r.isEmpty {
                    let norm = CGRect(x: Double(r.x0) / dW, y: Double(r.y0) / dH, width: Double(r.w) / dW, height: Double(r.h) / dH)
                    boxes.append(PreviewOverlayBox(id: "bot-\(idx)-\(r.y0)", rect: norm, kind: .bottomSubtitle))
                }
            }
        }

        if options.removeMidSubtitles {
            let midLines = clusterHorizontalLines(
                dets.filter { d in
                    guard d.cy >= 0.24 * dH && d.cy < 0.68 * dH && d.angle <= 4.5 else { return false }
                    guard !looksLikeWatermark(d.text), !looksLikeRepeatedDigitJunk(d.text) else { return false }
                    if overlapsROI(d, uiROI, pad: 8) { return false }
                    return abs(d.cx - 0.5 * dW) <= 0.24 * dW || d.w >= 0.34 * dW
                },
                W: W
            )
            for (idx, line) in midLines.enumerated() {
                let r = ROI.clamped(x0: Int(floor(line.x0)) - 14, y0: Int(floor(line.y0)) - 10,
                                    x1: Int(ceil(line.x1)) + 14, y1: Int(ceil(line.y1)) + 10, width: W, height: H)
                if !r.isEmpty {
                    let norm = CGRect(x: Double(r.x0) / dW, y: Double(r.y0) / dH, width: Double(r.w) / dW, height: Double(r.h) / dH)
                    boxes.append(PreviewOverlayBox(id: "mid-\(idx)-\(r.y0)", rect: norm, kind: .midSubtitle))
                }
            }
        }

        let topLines = clusterHorizontalLines(
            dets.filter { d in
                guard d.cy >= 0.02 * dH && d.cy <= 0.24 * dH && d.angle <= 3.5 else { return false }
                if let ui = uiROI, overlapsROI(d, ui, pad: 6) || (d.h < 0.025 * dH && d.cy >= 0.18 * dH) {
                    return false
                }
                return true
            },
            W: W
        )
        if options.removeTopTitles {
            for (idx, line) in topLines.enumerated() {
                let r = paddedTopTitleRect(x0: line.x0, y0: line.y0, x1: line.x1, y1: line.y1, W: W, H: H, uiROI: uiROI)
                if !r.isEmpty {
                    let norm = CGRect(x: Double(r.x0) / dW, y: Double(r.y0) / dH, width: Double(r.w) / dW, height: Double(r.h) / dH)
                    boxes.append(PreviewOverlayBox(id: "top-\(idx)-\(r.x0)-\(r.y0)", rect: norm, kind: .topTitle))
                }
            }
        }

        if options.removeWatermarks {
            for (idx, d) in dets.enumerated() where looksLikeWatermark(d.text) && !overlapsROI(d, uiROI, pad: 6) {
                let isAlreadyBottom = d.cy >= 0.68 * dH
                let isAlreadyTop = d.cy <= 0.24 * dH && d.h >= 0.024 * dH
                if isAlreadyBottom || isAlreadyTop { continue }
                let norm = CGRect(x: d.x0 / dW, y: d.y0 / dH, width: d.w / dW, height: d.h / dH)
                boxes.append(PreviewOverlayBox(id: "wm-\(idx)-\(Int(d.x0))", rect: norm, kind: .watermark))
            }
        }
        return boxes
    }

    static func requireFreeSpace(at directory: URL, needed: UInt64) throws {
        let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        let available = values?.volumeAvailableCapacityForImportantUsage ?? values?.volumeAvailableCapacity.map(Int64.init)
        if let available, available >= 0, UInt64(available) < needed {
            let needMB = max(1, (needed + (1024 * 1024 - 1)) / (1024 * 1024))
            throw Error("可用存储空间不足（至少需要约 \(needMB) MB 缓存空间），请清理空间后重试。")
        }
    }

    static func exportAuto(input: URL, info: SubtitleInfo, to videoOnlyOutput: URL,
                           preview: CMTimeRange?,
                           options: AutoOptions = .default,
                           progress: @escaping @Sendable (Double, String) -> Void) async throws {
        guard supportsNeuralInpainting else {
            throw Error("智能去字幕与AI无痕修补模型需要 iOS 18.1 或更高版本系统，请升级设备系统后重试，或使用无字幕原片恢复。")
        }
        ExportRegistry.shared.beginExport()
        defer { ExportRegistry.shared.endExport() }

        let reporter = MonotonicProgress(progress)
        let asset = AVURLAsset(url: input)
        let duration = try await asset.load(.duration)
        let targetRange = preview ?? CMTimeRange(start: .zero, duration: duration)
        guard !targetRange.isEmpty, targetRange.duration.seconds > 0 else {
            throw Error("没有可处理的视频时间范围。")
        }
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw Error("找不到视频画面轨道。")
        }

        let migan = try MiganCoreMLEngine()
        let dispW = max(2, Int(info.size.width.rounded()))
        let dispH = max(2, Int(info.size.height.rounded()))
        // H.264 4:2:0 requires even dimensions
        let outW = (dispW % 2 == 0) ? dispW : (dispW + 1)
        let outH = (dispH % 2 == 0) ? dispH : (dispH + 1)

        let estWindowFrames: Int = {
            let px = outW * outH
            if px >= 1_500_000 { return 72 }
            if px >= 700_000 { return 120 }
            return 180
        }()
        let diskNeeded = UInt64(estWindowFrames) * UInt64(outW) * UInt64(outH) * 9 + 256 * 1024 * 1024
        try requireFreeSpace(at: FileManager.default.temporaryDirectory, needed: diskNeeded)
        try requireFreeSpace(at: videoOnlyOutput.deletingLastPathComponent(), needed: diskNeeded)

        let prefTransform = try await videoTrack.load(.preferredTransform)
        let naturalSize = try await videoTrack.load(.naturalSize)
        let rotKind = classifyTransform(prefTransform, naturalSize: naturalSize)
        let nominalFPS = (try? await videoTrack.load(.nominalFrameRate)) ?? 30.0
        let srcBitrate = (try? await videoTrack.load(.estimatedDataRate)) ?? 0

        // Pass 1: Lightweight full-video scan for single-frame-exact subtitles,
        // middle-UI protection, and per-shot clean background borrowing.
        let globalPlan = try runGlobalPrePass(
            asset: asset, videoTrack: videoTrack, targetRange: targetRange,
            rotKind: rotKind, dispW: dispW, dispH: dispH, outW: outW, outH: outH,
            nominalFPS: nominalFPS, options: options, reporter: reporter
        )

        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = targetRange
        let settings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
        ]
        // Always read native track samples without forcing frame-rate resampling so VFR,
        // fractional frame rates (23.976/29.97), and nominalFPS <= 0 retain exact frame timing.
        let trackOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: settings)
        trackOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(trackOutput) else { throw Error("无法解码输入视频画面。") }
        reader.add(trackOutput)
        guard reader.startReading() else { throw reader.error ?? Error("无法读取输入视频。") }
        defer { if reader.status == .reading { reader.cancelReading() } }

        // Setup H.264 AVAssetWriter (.mov) with source-adaptive bitrate & authentic color properties
        let writer = try AVAssetWriter(outputURL: videoOnlyOutput, fileType: .mov)
        writer.movieTimeScale = 60_000
        let isFullHD = (outW * outH >= 1_500_000)
        let minBitrate = isFullHD ? 7_500_000 : 4_500_000
        let maxBitrate = isFullHD ? 14_000_000 : 10_000_000
        let bitrate: Int
        if srcBitrate > 0 {
            bitrate = min(max(Int(Double(srcBitrate) * 2.0), minBitrate), maxBitrate)
        } else {
            bitrate = min(max(outW * outH * 4, minBitrate), maxBitrate)
        }
        var writerSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: outW,
            AVVideoHeightKey: outH,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ],
        ]
        if let colorProps = await extractColorProperties(from: videoTrack, width: outW, height: outH) {
            writerSettings[AVVideoColorPropertiesKey] = colorProps
        }
        let writerInput = AVAssetWriterInput(mediaType: .video, outputSettings: writerSettings)
        writerInput.expectsMediaDataInRealTime = false
        writerInput.mediaTimeScale = 60_000
        let pbAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: outW,
            kCVPixelBufferHeightKey as String: outH,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: writerInput,
                                                           sourcePixelBufferAttributes: pbAttrs)
        guard writer.canAdd(writerInput) else { throw Error("无法初始化高清视频编码器。") }
        writer.add(writerInput)
        guard writer.startWriting() else { throw writer.error ?? Error("无法启动视频编码器。") }
        writer.startSession(atSourceTime: .zero)

        var writerFinished = false
        defer { if !writerFinished && writer.status == .writing { writer.cancelWriting() } }

        // Dynamic pixel-budgeted window sizing + 8-frame bidirectional overlap halo
        let totalPixels = outW * outH
        let maxWindowFrames: Int
        if totalPixels >= 1_500_000 {
            maxWindowFrames = 72
        } else if totalPixels >= 700_000 {
            maxWindowFrames = 120
        } else {
            maxWindowFrames = 180
        }
        let haloFrames = maxWindowFrames >= 100 ? 16 : (maxWindowFrames >= 32 ? 10 : 4)

        let targetDurationSec = max(0.01, targetRange.duration.seconds)
        var totalDecoded = 0
        var totalEncoded = 0
        var lastEncodedPTS = CMTime.zero
        var eof = false
        var nextMinPTS = CMTime.zero
        var windowGlobalStart = 0

        var carryFileURL: URL?
        var carryPTS: [CMTime] = []
        var carryLeadCount = 0
        defer {
            if let carryFileURL { try? FileManager.default.removeItem(at: carryFileURL) }
        }

        let bytesPerFrame = outW * outH * 3
        let ciContext: CIContext? = {
            if case .arbitrary = rotKind { return CIContext(options: [.cacheIntermediates: false]) }
            return nil
        }()
        let ciSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        var scratchRotBGRA = [UInt8]()
        var dstRGB = [UInt8](repeating: 0, count: bytesPerFrame)
        let temporalState = TemporalRestoreState()
        let pass2Base = 0.28
        let pass2Span = 0.71

        while !eof {
            try Task.checkCancellation()
            let rgbFileURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("v9-rgb-" + UUID().uuidString + ".bin")
            FileManager.default.createFile(atPath: rgbFileURL.path, contents: nil)
            defer { try? FileManager.default.removeItem(at: rgbFileURL) }

            var windowPTS: [CMTime] = []
            do {
                let fh = try FileHandle(forWritingTo: rgbFileURL)
                defer { try? fh.close() }

                if let prevCarry = carryFileURL, !carryPTS.isEmpty {
                    let readFH = try FileHandle(forReadingFrom: prevCarry)
                    defer {
                        try? readFH.close()
                        try? FileManager.default.removeItem(at: prevCarry)
                    }
                    let chunkBytes = 4 * 1024 * 1024
                    while true {
                        let chunk = try readFH.read(upToCount: chunkBytes) ?? Data()
                        if chunk.isEmpty { break }
                        try fh.write(contentsOf: chunk)
                    }
                    windowPTS.append(contentsOf: carryPTS)
                    carryFileURL = nil
                    carryPTS = []
                }

                while windowPTS.count < maxWindowFrames {
                    try Task.checkCancellation()
                    let gotSample: Bool = try autoreleasepool {
                        guard let sample = trackOutput.copyNextSampleBuffer() else {
                            return false
                        }
                        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sample)
                        let adjusted = CMTimeSubtract(rawPTS, targetRange.start)
                        let clamped = CMTimeCompare(adjusted, .zero) < 0 ? CMTime.zero : adjusted
                        let tickScale = max(Int32(60_000), max(clamped.timescale, nextMinPTS.timescale))
                        let scaled = CMTimeConvertScale(clamped, timescale: tickScale, method: .default)
                        let scaledMin = CMTimeConvertScale(nextMinPTS, timescale: tickScale, method: .default)
                        let pts = CMTimeCompare(scaled, scaledMin) < 0 ? scaledMin : scaled
                        let minStep = CMTime(value: max(Int64(1), Int64(tickScale) / 1000), timescale: tickScale)
                        nextMinPTS = CMTimeAdd(pts, minStep)

                        if let pb = CMSampleBufferGetImageBuffer(sample) {
                            convertPixelBufferToUprightRGB(
                                pb: pb, rotKind: rotKind,
                                dispW: dispW, dispH: dispH, outW: outW, outH: outH,
                                ciContext: ciContext, ciSpace: ciSpace,
                                scratchRotBGRA: &scratchRotBGRA, dstRGB: &dstRGB
                            )
                            try fh.write(contentsOf: dstRGB)
                            windowPTS.append(pts)
                        }
                        totalDecoded += 1
                        return true
                    }
                    if !gotSample {
                        eof = true
                        break
                    }
                }
            }

            if eof {
                guard reader.status == .completed else {
                    throw reader.error ?? Error("读取视频画面中途中断，未能完整读取原片。")
                }
            }

            if windowPTS.isEmpty {
                break
            }

            let nWin = windowPTS.count
            let encodeStart = min(carryLeadCount, nWin)
            let encodeEnd: Int
            if eof {
                encodeEnd = nWin
            } else {
                let tailReserve = min(haloFrames, max(1, (nWin - encodeStart) / 4))
                encodeEnd = max(encodeStart + 1, nWin - tailReserve)
            }

            var carryStepAdvance = 0
            if !eof && encodeEnd < nWin {
                let nextCarryStart = max(0, encodeEnd - haloFrames)
                let nextCarryCount = nWin - nextCarryStart
                carryStepAdvance = nextCarryStart
                if nextCarryCount > 0 {
                    let nextURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent("v9-carry-" + UUID().uuidString + ".bin")
                    FileManager.default.createFile(atPath: nextURL.path, contents: nil)
                    do {
                        let rFH = try FileHandle(forReadingFrom: rgbFileURL)
                        let wFH = try FileHandle(forWritingTo: nextURL)
                        defer { try? rFH.close(); try? wFH.close() }
                        try rFH.seek(toOffset: UInt64(nextCarryStart) * UInt64(bytesPerFrame))
                        var remBytes = nextCarryCount * bytesPerFrame
                        let chunkSize = 4 * 1024 * 1024
                        while remBytes > 0 {
                            let buf = try rFH.read(upToCount: min(chunkSize, remBytes)) ?? Data()
                            if buf.isEmpty { break }
                            try wFH.write(contentsOf: buf)
                            remBytes -= buf.count
                        }
                    } catch {
                        try? FileManager.default.removeItem(at: nextURL)
                        throw error
                    }
                    carryFileURL = nextURL
                    carryPTS = Array(windowPTS[nextCarryStart..<nWin])
                    carryLeadCount = encodeEnd - nextCarryStart
                }
            } else {
                carryLeadCount = 0
            }

            if encodeStart < encodeEnd {
                let store = try MappedFrameStore(width: outW, height: outH, ptsList: windowPTS, rgbFileURL: rgbFileURL)
                defer { store.release() }

                let tStart = windowPTS[encodeStart].seconds
                let tEnd = windowPTS[encodeEnd - 1].seconds
                let baseProg = pass2Base + pass2Span * min(0.95, max(0.0, tStart / targetDurationSec))
                let endProg = eof ? 0.99 : (pass2Base + pass2Span * min(0.99, max(tStart / targetDurationSec + 0.04, tEnd / targetDurationSec)))
                let spanProg = max(0.02, endProg - baseProg)

                try await processWindow(
                    store: store, encodeRange: encodeStart..<encodeEnd,
                    windowGlobalStart: windowGlobalStart,
                    globalPlan: globalPlan, options: options,
                    temporalState: temporalState, migan: migan,
                    writer: writer, writerInput: writerInput, adaptor: adaptor,
                    baseProgress: baseProg, progressSpan: spanProg, reporter: reporter
                )
                totalEncoded += (encodeEnd - encodeStart)
                if let tailPTS = windowPTS.prefix(encodeEnd).last {
                    lastEncodedPTS = max(lastEncodedPTS, tailPTS)
                }
            }
            windowGlobalStart += carryStepAdvance
        }

        if totalDecoded == 0 || totalEncoded == 0 {
            throw Error("视频中没有读取到有效帧。")
        }

        let minSessionEnd = CMTime(value: 1, timescale: 30)
        let sessionEnd = max(max(targetRange.duration, lastEncodedPTS), minSessionEnd)
        writerInput.markAsFinished()
        writer.endSession(atSourceTime: sessionEnd)
        await withTaskCancellationHandler(
            operation: { await writer.finishWriting() },
            onCancel: { writer.cancelWriting() }
        )
        try Task.checkCancellation()
        guard writer.status == .completed else {
            throw writer.error ?? Error("写入去字幕视频失败。")
        }
        writerFinished = true
        reporter.report(1.0, "画面修补完成")
    }

    private static func convertPixelBufferToUprightRGB(
        pb: CVPixelBuffer,
        rotKind: OrthogonalRotation,
        dispW: Int, dispH: Int, outW: Int, outH: Int,
        ciContext: CIContext?, ciSpace: CGColorSpace,
        scratchRotBGRA: inout [UInt8], dstRGB: inout [UInt8]
    ) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return }
        let pbW = CVPixelBufferGetWidth(pb)
        let pbH = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)

        func writeBGRAtoOutRGB(bgraPtr: UnsafeMutableRawPointer, bw: Int, bh: Int, rowBytes: Int) {
            dstRGB.withUnsafeMutableBytes { rawDst in
                guard let pDst = rawDst.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                if bw == outW && bh == outH {
                    var srcBuf = vImage_Buffer(data: bgraPtr, height: vImagePixelCount(bh),
                                               width: vImagePixelCount(bw), rowBytes: rowBytes)
                    var dstBuf = vImage_Buffer(data: rawDst.baseAddress!, height: vImagePixelCount(outH),
                                               width: vImagePixelCount(outW), rowBytes: outW * 3)
                    vImageConvert_BGRA8888toRGB888(&srcBuf, &dstBuf, vImage_Flags(kvImageNoFlags))
                } else {
                    let pSrc = bgraPtr.assumingMemoryBound(to: UInt8.self)
                    let copyW = min(bw, outW), copyH = min(bh, outH)
                    for r in 0..<outH {
                        let sr = min(copyH - 1, r)
                        for c in 0..<outW {
                            let sc = min(copyW - 1, c)
                            let s = sr * rowBytes + sc * 4
                            let d = (r * outW + c) * 3
                            pDst[d] = pSrc[s + 2]
                            pDst[d + 1] = pSrc[s + 1]
                            pDst[d + 2] = pSrc[s]
                        }
                    }
                }
            }
        }

        switch rotKind {
        case .identity:
            writeBGRAtoOutRGB(bgraPtr: base, bw: pbW, bh: pbH, rowBytes: bpr)
        case .rot90CW, .rot180, .rot270CW:
            let rotConst: UInt8
            let rw: Int
            let rh: Int
            switch rotKind {
            case .rot90CW: rotConst = 3; rw = pbH; rh = pbW
            case .rot180: rotConst = 2; rw = pbW; rh = pbH
            case .rot270CW: rotConst = 1; rw = pbH; rh = pbW
            default: rotConst = 0; rw = pbW; rh = pbH
            }
            let needed = rw * rh * 4
            if scratchRotBGRA.count != needed {
                scratchRotBGRA = [UInt8](repeating: 0, count: needed)
            }
            scratchRotBGRA.withUnsafeMutableBytes { rawRot in
                var srcBuf = vImage_Buffer(data: base, height: vImagePixelCount(pbH),
                                           width: vImagePixelCount(pbW), rowBytes: bpr)
                var dstBuf = vImage_Buffer(data: rawRot.baseAddress!, height: vImagePixelCount(rh),
                                           width: vImagePixelCount(rw), rowBytes: rw * 4)
                var bg: [UInt8] = [0, 0, 0, 255]
                vImageRotate90_ARGB8888(&srcBuf, &dstBuf, rotConst, &bg, vImage_Flags(kvImageNoFlags))
                writeBGRAtoOutRGB(bgraPtr: rawRot.baseAddress!, bw: rw, bh: rh, rowBytes: rw * 4)
            }
        case .arbitrary(let uprightCG):
            if let ctx = ciContext {
                let ciH = CGFloat(pbH)
                let flipToBL = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: ciH)
                let flipToTL = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: CGFloat(dispH))
                let ciTx = flipToBL.concatenating(uprightCG).concatenating(flipToTL)
                let rendered = CIImage(cvPixelBuffer: pb).transformed(by: ciTx)
                let needed = dispW * dispH * 4
                if scratchRotBGRA.count != needed {
                    scratchRotBGRA = [UInt8](repeating: 0, count: needed)
                }
                scratchRotBGRA.withUnsafeMutableBytes { rawRot in
                    ctx.render(rendered, toBitmap: rawRot.baseAddress!, rowBytes: dispW * 4,
                               bounds: CGRect(x: 0, y: 0, width: dispW, height: dispH),
                               format: .BGRA8, colorSpace: ciSpace)
                    writeBGRAtoOutRGB(bgraPtr: rawRot.baseAddress!, bw: dispW, bh: dispH, rowBytes: dispW * 4)
                }
            }
        }
    }

    // MARK: - Global Pre-Pass, 3-Layer Semantic Classification & Clean Background Borrowing

    private struct TopBandDonorSnapshot: Sendable {
        let frame: Int
        let roi: ROI
        let rgb: [UInt8]
        let safe: [Bool]
        let shadowSafe: [Bool]
    }

    private struct EdgeTemplatePt: Sendable {
        let x: Int
        let y: Int
        let ux: Float
        let uy: Float
    }

    private struct PersistentOverlayTemplate: Sendable {
        let roi: ROI
        let tightMask: [Bool]
        let templatePts: [EdgeTemplatePt]
        let activeShotIDs: Set<Int>
    }

    private struct GlobalSubtitlePlan {
        let totalFrames: Int
        let width: Int
        let height: Int
        let shotIDs: [Int]
        let bottomRawLinesPerFrame: [[ROI]]
        let midRawLinesPerFrame: [[ROI]]
        let topBoxesPerFrame: [[ROI]]
        let topRawBoxesPerFrame: [[ROI]]
        let protectedUIRects: [ROI?]
        let watermarkDetsPerFrame: [[OCRDet]]
        let topDonorsByShot: [Int: [TopBandDonorSnapshot]]
        let persistentOverlays: [PersistentOverlayTemplate]
    }

    final class TemporalRestoreState {
        var prevShotID: Int = -1
        var prevOrigRGB: [UInt8] = []
        var prevRestoredRGB: [UInt8] = []
        var topAlignHints: [Int: (donorIdx: Int, dx: Int, dy: Int)] = [:]
        var scrimAlignHints: [Int: (donorIdx: Int, dx: Int, dy: Int)] = [:]
        var pillEmaByKey: [Int: (tY: Float, tC: Float)] = [:]
    }

    @inline(__always)
    static func overlapsROI(_ d: OCRDet, _ roi: ROI?, pad: Int = 0) -> Bool {
        guard let r = roi, !r.isEmpty else { return false }
        let x0 = Double(r.x0 - pad), y0 = Double(r.y0 - pad)
        let x1 = Double(r.x1 + pad), y1 = Double(r.y1 + pad)
        return d.x1 > x0 && d.x0 < x1 && d.y1 > y0 && d.y0 < y1
    }

    @inline(__always)
    static func roisOverlap(_ a: ROI, _ b: ROI, pad: Int = 0) -> Bool {
        a.x1 > (b.x0 - pad) && a.x0 < (b.x1 + pad) && a.y1 > (b.y0 - pad) && a.y0 < (b.y1 + pad)
    }

    static func paddedBottomRect(x0: Double, y0: Double, x1: Double, y1: Double,
                                         W: Int, H: Int, uiROI: ROI?) -> ROI {
        let bh = max(16.0, y1 - y0)
        let padX = max(24, Int((bh * 0.56).rounded()))
        let padTop = max(19, Int((bh * 0.40).rounded()))
        let padBot = max(16, Int((bh * 0.44).rounded()))
        var ry0 = Int(y0.rounded()) - padTop
        let ry1 = Int(y1.rounded()) + padBot
        if let ui = uiROI, !ui.isEmpty && Int(x1.rounded()) + padX > ui.x0 && Int(x0.rounded()) - padX < ui.x1 {
            if ry0 < ui.y1 + 4 && ry1 > ui.y1 {
                ry0 = max(ry0, ui.y1 + 4)
            }
        }
        return ROI.clamped(x0: Int(x0.rounded()) - padX, y0: ry0,
                           x1: Int(x1.rounded()) + padX, y1: ry1, width: W, height: H)
    }

    static func paddedTopTitleRect(x0: Double, y0: Double, x1: Double, y1: Double,
                                           W: Int, H: Int, uiROI: ROI?) -> ROI {
        let bh = max(24.0, y1 - y0)
        let padLeft = max(24, Int((bh * 0.34).rounded()))
        let padRight = max(32, Int((bh * 0.44).rounded()))
        let padTop = max(22, Int((bh * 0.32).rounded()))
        let padBot = max(32, Int((bh * 0.44).rounded()))
        var ry1 = Int(y1.rounded()) + padBot
        let rx0 = Int(x0.rounded()) - padLeft
        let rx1 = Int(x1.rounded()) + padRight
        if let ui = uiROI, !ui.isEmpty && rx1 > ui.x0 && rx0 < ui.x1 && Int(y0.rounded()) < ui.y0 {
            ry1 = min(ry1, max(Int(y1.rounded()) + 4, ui.y0 - 4))
        }
        return ROI.clamped(x0: rx0, y0: Int(y0.rounded()) - padTop,
                           x1: rx1, y1: ry1, width: W, height: H)
    }

    static func clusterHorizontalLines(_ dets: [OCRDet], W: Int) -> [OCRDet] {
        var lines: [OCRDet] = []
        for d in dets.sorted(by: { ($0.y0, $0.x0) < ($1.y0, $1.x0) }) {
            var merged = false
            for idx in lines.indices {
                let cur = lines[idx]
                let yOv = min(cur.y1, d.y1) - max(cur.y0, d.y0)
                let minH = max(1.0, min(cur.h, d.h))
                let maxH = max(cur.h, d.h)
                let hRatio = minH / max(1.0, maxH)
                if yOv >= 0.45 * minH && hRatio >= 0.45 && abs(cur.cy - d.cy) <= 0.48 * maxH {
                    let xGap = max(0.0, max(d.x0 - cur.x1, cur.x0 - d.x1))
                    if xGap <= Double(W) * 0.12 {
                        lines[idx] = OCRDet(
                            frame: cur.frame,
                            x0: min(cur.x0, d.x0), y0: min(cur.y0, d.y0),
                            x1: max(cur.x1, d.x1), y1: max(cur.y1, d.y1),
                            text: (d.x0 >= cur.x0) ? (cur.text + d.text) : (d.text + cur.text),
                            score: max(cur.score, d.score),
                            angle: max(cur.angle, d.angle)
                        )
                        merged = true
                        break
                    }
                }
            }
            if !merged { lines.append(d) }
        }
        return lines
    }

    private static func makeCGImageFromRGB(_ rgbPtr: UnsafePointer<UInt8>, width W: Int, height H: Int,
                                           rgbaBuf: inout [UInt8], colorSpace cs: CGColorSpace) -> CGImage? {
        if rgbaBuf.count != W * H * 4 {
            rgbaBuf = [UInt8](repeating: 255, count: W * H * 4)
        }
        return rgbaBuf.withUnsafeMutableBytes { raw in
            guard let dstBase = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            var srcBuf = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: rgbPtr),
                                       height: vImagePixelCount(H),
                                       width: vImagePixelCount(W),
                                       rowBytes: W * 3)
            var dstBuf = vImage_Buffer(data: UnsafeMutableRawPointer(dstBase),
                                       height: vImagePixelCount(H),
                                       width: vImagePixelCount(W),
                                       rowBytes: W * 4)
            vImageConvert_RGB888toRGBA8888(&srcBuf, nil, 0xFF, &dstBuf, false, vImage_Flags(kvImageNoFlags))
            guard let ctx = CGContext(data: dstBase, width: W, height: H, bitsPerComponent: 8,
                                      bytesPerRow: W * 4, space: cs,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                return nil
            }
            return ctx.makeImage()
        }
    }

    static func recognizeTextLines(cgImage: CGImage, frameIndex fi: Int,
                                           W: Int, H: Int,
                                           allowSingleCharTopTitle: Bool = true) throws -> [OCRDet] {
        let minDim = Double(min(W, H))
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        req.usesLanguageCorrection = false
        req.minimumTextHeight = 0.010
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try handler.perform([req])
        let obs = req.results ?? []
        var frameRaw: [OCRDet] = []
        for o in obs {
            guard let top = o.topCandidates(1).first else { continue }
            let txt = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !txt.isEmpty, top.confidence >= 0.20 else { continue }
            let dx = (o.topRight.x - o.topLeft.x) * Double(W)
            let dy = -(o.topRight.y - o.topLeft.y) * Double(H)
            var ang = abs(atan2(dy, dx) * 180.0 / .pi)
            if ang > 90.0 { ang = abs(180.0 - ang) }
            if ang > 10.0 { continue }

            let xs = [o.topLeft.x, o.topRight.x, o.bottomRight.x, o.bottomLeft.x].map { $0 * Double(W) }
            let ys = [o.topLeft.y, o.topRight.y, o.bottomRight.y, o.bottomLeft.y].map { (1.0 - $0) * Double(H) }
            let x0 = max(0, xs.min() ?? 0)
            let x1 = min(Double(W), xs.max() ?? 0)
            let y0 = max(0, ys.min() ?? 0)
            let y1 = min(Double(H), ys.max() ?? 0)
            if x1 > x0 && y1 > y0 {
                frameRaw.append(OCRDet(frame: fi, x0: x0, y0: y0, x1: x1, y1: y1,
                                       text: txt, score: top.confidence, angle: ang))
            }
        }

        let sorted = frameRaw.sorted { $0.x0 < $1.x0 }
        var merged: [OCRDet] = []
        for d in sorted {
            var didMerge = false
            for idx in stride(from: merged.count - 1, through: 0, by: -1) {
                let prev = merged[idx]
                let hRatio = min(prev.h, d.h) / max(1e-5, max(prev.h, d.h))
                let maxH = max(prev.h, d.h)
                let gap = d.x0 - prev.x1
                let asciiHeavy = looksLikeWatermark(prev.text) || looksLikeWatermark(d.text) ||
                    (prev.text.allSatisfy(\.isASCII) && d.text.allSatisfy(\.isASCII))
                let lowD = d.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let dIsWmTail = looksLikeWatermark(d.text) || lowD.contains("2026") ||
                    lowD.allSatisfy { $0.isNumber || "/.:vs".contains($0) }
                let wmPair = (looksLikeWatermark(prev.text) || looksLikeWatermark(d.text)) &&
                    dIsWmTail && hRatio >= 0.65 && abs(prev.cy - d.cy) <= 0.35 * maxH
                let maxGap = wmPair ? 12.0 * maxH : (asciiHeavy ? 6.0 * maxH : 1.3 * maxH)
                if hRatio >= 0.52 && abs(prev.cy - d.cy) <= 0.45 * maxH &&
                    gap >= -0.25 * maxH && gap <= maxGap {
                    merged[idx] = OCRDet(
                        frame: fi,
                        x0: min(prev.x0, d.x0), y0: min(prev.y0, d.y0),
                        x1: max(prev.x1, d.x1), y1: max(prev.y1, d.y1),
                        text: prev.text + d.text,
                        score: max(prev.score, d.score),
                        angle: max(prev.angle, d.angle)
                    )
                    didMerge = true
                    break
                }
            }
            if !didMerge { merged.append(d) }
        }

        var out: [OCRDet] = []
        for d in merged {
            let bh = d.h, bw = d.w
            if bh < max(14.0, minDim * 0.011) || bw < 12.0 { continue }
            let isLargeTopChar = allowSingleCharTopTitle && (d.cy < Double(H) * 0.24) && (bh >= Double(H) * 0.024)
            if d.text.count <= 1 && !isLargeTopChar && bw < minDim * 0.05 { continue }
            let alnum = d.text.filter { $0.isLetter || $0.isNumber }
            if alnum.count <= 2 && alnum.allSatisfy(\.isNumber) && bw < minDim * 0.25 { continue }
            out.append(d)
        }
        return out
    }

    private static func textChangedAcrossSample(_ a: [OCRDet], _ b: [OCRDet], H: Int) -> Bool {
        func sigs(_ items: [OCRDet]) -> [String] {
            items.filter { $0.cy < Double(H) * 0.24 || $0.cy >= Double(H) * 0.68 || ($0.angle <= 4.5 && !looksLikeWatermark($0.text)) }
                .map { stripBulletPrefix($0.text).lowercased() }
                .sorted()
        }
        let sa = sigs(a), sb = sigs(b)
        if sa.count != sb.count { return true }
        for i in 0..<sa.count {
            if textSim(sa[i], sb[i]) < 0.72 { return true }
        }
        return false
    }

    private static func runGlobalPrePass(asset: AVURLAsset, videoTrack: AVAssetTrack,
                                         targetRange: CMTimeRange,
                                         rotKind: OrthogonalRotation,
                                         dispW: Int, dispH: Int, outW: Int, outH: Int,
                                         nominalFPS: Float, options: AutoOptions,
                                         reporter: MonotonicProgress) throws -> GlobalSubtitlePlan {
        reporter.report(0.01, "正在全局扫描字幕与界面区域…")
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = targetRange
        let trackOutput = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
        )
        trackOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(trackOutput) else { throw Error("无法解码输入视频画面。") }
        reader.add(trackOutput)
        guard reader.startReading() else { throw reader.error ?? Error("无法读取输入视频。") }
        defer { if reader.status == .reading { reader.cancelReading() } }

        let durSec = max(0.05, targetRange.duration.seconds)
        let fpsEst = Double(nominalFPS > 1.0 ? nominalFPS : 30.0)
        let estFrames = max(1, Int((durSec * fpsEst).rounded()))
        let ocrStep: Int
        switch options.qualityTier {
        case .balanced:
            ocrStep = estFrames <= 900 ? 2 : (estFrames <= 2700 ? 3 : 4)
        case .seamless:
            ocrStep = estFrames <= 900 ? 1 : (estFrames <= 2700 ? 2 : 3)
        }
        let snapStride = max(4, estFrames / 48)

        let bytesPerFrame = outW * outH * 3
        let ciContext: CIContext? = {
            if case .arbitrary = rotKind { return CIContext(options: [.cacheIntermediates: false]) }
            return nil
        }()
        let ciSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let rgbColorSpace = CGColorSpaceCreateDeviceRGB()

        var bankURL: URL?
        var bankFH: FileHandle?
        if options.removeTopTitles || options.removeWatermarks {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("v9-bank-" + UUID().uuidString + ".bin")
            FileManager.default.createFile(atPath: url.path, contents: nil)
            bankURL = url
            bankFH = try FileHandle(forWritingTo: url)
        }
        defer {
            try? bankFH?.close()
            if let bankURL { try? FileManager.default.removeItem(at: bankURL) }
        }

        var scratchRotBGRA = [UInt8]()
        var dstRGB = [UInt8](repeating: 0, count: bytesPerFrame)
        var rgbaScratch = [UInt8](repeating: 255, count: outW * outH * 4)

        struct RingItem { let frame: Int; let rgb: [UInt8] }
        var ring: [RingItem] = []
        var shotIDs: [Int] = []
        var curShot = 0
        var prevFeat: ShotFeature?
        var sampledUIRects: [Int: ROI] = [:]

        var snapshotMeta: [(frame: Int, shotID: Int)] = []
        var cleanSnapCount = 0
        var nextSnapFrame = 0

        var allDets: [OCRDet] = []
        var sampledFramesSet = Set<Int>()
        var prevSampleFrame = -1
        var prevSampleDets: [OCRDet] = []
        var frameIndex = 0

        func ocrBuffer(_ rgb: [UInt8], frame fi: Int) throws -> [OCRDet] {
            try autoreleasepool {
                try rgb.withUnsafeBufferPointer { buf in
                    guard let ptr = buf.baseAddress,
                          let cgImg = makeCGImageFromRGB(ptr, width: outW, height: outH,
                                                         rgbaBuf: &rgbaScratch, colorSpace: rgbColorSpace) else {
                        return []
                    }
                    return try recognizeTextLines(cgImage: cgImg, frameIndex: fi, W: outW, H: outH, allowSingleCharTopTitle: true)
                }
            }
        }

        func recordSampledUI(_ dets: [OCRDet], rgb: [UInt8], frame fi: Int) {
            guard options.protectMidScreenUI else { return }
            let candDets = dets.filter { !looksLikeWatermark($0.text) }
            if let ui = detectMidScreenUIRect(dets: candDets, rgb: rgb, W: outW, H: outH) {
                sampledUIRects[fi] = ui
            }
        }

        while true {
            try Task.checkCancellation()
            var gotSample = false
            var hasImage = false
            var samplePTS = CMTime.zero
            autoreleasepool {
                if let sample = trackOutput.copyNextSampleBuffer() {
                    gotSample = true
                    samplePTS = CMTimeSubtract(CMSampleBufferGetPresentationTimeStamp(sample), targetRange.start)
                    if let pb = CMSampleBufferGetImageBuffer(sample) {
                        convertPixelBufferToUprightRGB(
                            pb: pb, rotKind: rotKind,
                            dispW: dispW, dispH: dispH, outW: outW, outH: outH,
                            ciContext: ciContext, ciSpace: ciSpace,
                            scratchRotBGRA: &scratchRotBGRA, dstRGB: &dstRGB
                        )
                        hasImage = true
                    }
                }
            }
            if !gotSample { break }
            if !hasImage { continue }

            let feat = computeShotFeature(dstRGB, W: outW, H: outH)
            let shotChanged = prevFeat.map { detectShotCut(prev: $0, cur: feat) } ?? false
            let topChanged = prevFeat.map { computeTopBandMAD($0, feat) > 12.0 } ?? false
            if shotChanged {
                curShot += 1
            }
            prevFeat = feat
            shotIDs.append(curShot)

            func maybeSaveCleanSnap(frame: Int, rgb: [UInt8], dets: [OCRDet]) throws {
                guard let fh = bankFH,
                      cleanSnapCount < 24,
                      snapshotMeta.count < 72,
                      !dets.contains(where: { $0.cy < 0.24 * Double(outH) }),
                      !snapshotMeta.contains(where: { abs($0.frame - frame) <= 1 }) else { return }
                try fh.write(contentsOf: rgb)
                snapshotMeta.append((frame: frame, shotID: curShot))
                cleanSnapCount += 1
            }

            if let fh = bankFH,
               snapshotMeta.count < 72,
               (frameIndex == 0 || shotChanged || frameIndex >= nextSnapFrame) {
                try fh.write(contentsOf: dstRGB)
                snapshotMeta.append((frame: frameIndex, shotID: curShot))
                if frameIndex >= nextSnapFrame {
                    nextSnapFrame = frameIndex + snapStride
                }
            }

            if topChanged, let prevRing = ring.last, !sampledFramesSet.contains(prevRing.frame) {
                let bDets = try ocrBuffer(prevRing.rgb, frame: prevRing.frame)
                allDets.append(contentsOf: bDets)
                sampledFramesSet.insert(prevRing.frame)
                recordSampledUI(bDets, rgb: prevRing.rgb, frame: prevRing.frame)
                try maybeSaveCleanSnap(frame: prevRing.frame, rgb: prevRing.rgb, dets: bDets)
            }

            if ring.count >= max(1, ocrStep) { ring.removeFirst() }
            ring.append(RingItem(frame: frameIndex, rgb: dstRGB))

            let shouldSample = (frameIndex == 0 || shotChanged || topChanged || frameIndex % ocrStep == 0)
            if shouldSample {
                let dets = try ocrBuffer(dstRGB, frame: frameIndex)
                allDets.append(contentsOf: dets)
                sampledFramesSet.insert(frameIndex)
                recordSampledUI(dets, rgb: dstRGB, frame: frameIndex)
                try maybeSaveCleanSnap(frame: frameIndex, rgb: dstRGB, dets: dets)

                if prevSampleFrame >= 0 && !shotChanged && (frameIndex - prevSampleFrame) > 1 &&
                    textChangedAcrossSample(prevSampleDets, dets, H: outH) {
                    for rItem in ring where rItem.frame > prevSampleFrame && rItem.frame < frameIndex && !sampledFramesSet.contains(rItem.frame) {
                        let midDets = try ocrBuffer(rItem.rgb, frame: rItem.frame)
                        allDets.append(contentsOf: midDets)
                        sampledFramesSet.insert(rItem.frame)
                        recordSampledUI(midDets, rgb: rItem.rgb, frame: rItem.frame)
                        try maybeSaveCleanSnap(frame: rItem.frame, rgb: rItem.rgb, dets: midDets)
                    }
                }
                prevSampleFrame = frameIndex
                prevSampleDets = dets
            }

            if frameIndex % 6 == 0 {
                let frac = min(0.24, 0.01 + 0.23 * max(0.0, samplePTS.seconds) / durSec)
                reporter.report(frac, "正在全局识别各层字幕与演示界面…")
            }
            frameIndex += 1
        }

        if reader.status == .failed {
            throw reader.error ?? Error("全局预处理读取视频失败。")
        }
        try bankFH?.close()
        bankFH = nil

        let totalFrames = shotIDs.count
        if totalFrames > 0, let lastRing = ring.last, !sampledFramesSet.contains(lastRing.frame) {
            let dets = try ocrBuffer(lastRing.rgb, frame: lastRing.frame)
            allDets.append(contentsOf: dets)
            sampledFramesSet.insert(lastRing.frame)
            recordSampledUI(dets, rgb: lastRing.rgb, frame: lastRing.frame)
            if prevSampleFrame >= 0 && textChangedAcrossSample(prevSampleDets, dets, H: outH) {
                for rItem in ring where rItem.frame > prevSampleFrame && rItem.frame < lastRing.frame && !sampledFramesSet.contains(rItem.frame) {
                    let midDets = try ocrBuffer(rItem.rgb, frame: rItem.frame)
                    allDets.append(contentsOf: midDets)
                    sampledFramesSet.insert(rItem.frame)
                    recordSampledUI(midDets, rgb: rItem.rgb, frame: rItem.frame)
                }
            }
        }
        ring.removeAll(keepingCapacity: false)

        guard totalFrames > 0 else {
            return GlobalSubtitlePlan(
                totalFrames: 0, width: outW, height: outH, shotIDs: [],
                bottomRawLinesPerFrame: [], midRawLinesPerFrame: [],
                topBoxesPerFrame: [], topRawBoxesPerFrame: [],
                protectedUIRects: [], watermarkDetsPerFrame: [],
                topDonorsByShot: [:], persistentOverlays: []
            )
        }

        reporter.report(0.25, "正在建立 UI 保护区与跨镜头背景参考…")
        let sortedDets = allDets.sorted { ($0.frame, $0.y0, $0.x0) < ($1.frame, $1.y0, $1.x0) }
        return try buildGlobalPlan(
            dets: sortedDets, sampledFrames: sampledFramesSet.sorted(),
            shotIDs: shotIDs, totalFrames: totalFrames, W: outW, H: outH,
            ocrStep: ocrStep, options: options,
            bankURL: bankURL, snapshotMeta: snapshotMeta,
            sampledUIRects: sampledUIRects
        )
    }

    private static func looksLikeRepeatedDigitJunk(_ s: String) -> Bool {
        let trimmed = s.filter { !$0.isWhitespace }
        guard trimmed.count >= 6 else { return false }
        let digits = trimmed.filter(\.isNumber)
        let digitRatio = Double(digits.count) / Double(trimmed.count)
        guard digitRatio >= 0.70 else { return false }
        var counts: [Character: Int] = [:]
        var maxCount = 0
        for ch in trimmed {
            let next = (counts[ch] ?? 0) + 1
            counts[ch] = next
            if next > maxCount { maxCount = next }
        }
        let maxFreq = Double(maxCount) / Double(trimmed.count)
        let zeroFreq = Double(counts["0"] ?? 0) / Double(trimmed.count)
        return maxFreq >= 0.55 || zeroFreq >= 0.45
    }

    private static func detectPersistentStaticOverlays(bankURL: URL,
                                                       snapshotMeta: [(frame: Int, shotID: Int)],
                                                       dets: [OCRDet],
                                                       W: Int, H: Int) throws -> [PersistentOverlayTemplate] {
        let S = snapshotMeta.count
        guard S >= 6, W >= 32, H >= 32 else { return [] }

        let fh = try FileHandle(forReadingFrom: bankURL)
        defer { try? fh.close() }
        let totalPx = W * H
        let bytesPerFrame = totalPx * 3

        var sumGx = [Float](repeating: 0, count: totalPx)
        var sumGy = [Float](repeating: 0, count: totalPx)
        var sumMag = [Float](repeating: 0, count: totalPx)
        var gray = [Float](repeating: 0, count: totalPx)

        for snapIdx in 0..<S {
            try Task.checkCancellation()
            try fh.seek(toOffset: UInt64(snapIdx) * UInt64(bytesPerFrame))
            guard let data = try fh.read(upToCount: bytesPerFrame), data.count == bytesPerFrame else { continue }
            data.withUnsafeBytes { raw in
                guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                for p in 0..<totalPx {
                    let o = p * 3
                    gray[p] = 0.299 * Float(ptr[o]) + 0.587 * Float(ptr[o + 1]) + 0.114 * Float(ptr[o + 2])
                }
            }
            for y in 1..<(H - 1) {
                let row = y * W
                for x in 1..<(W - 1) {
                    let p = row + x
                    let gx = gray[p + 1] - gray[p - 1]
                    let gy = gray[p + W] - gray[p - W]
                    sumGx[p] += gx
                    sumGy[p] += gy
                    sumMag[p] += hypot(gx, gy)
                }
            }
        }

        let invS = 1.0 / Float(S)
        var strongEdges = [Bool](repeating: false, count: totalPx)
        var meanGx = [Float](repeating: 0, count: totalPx)
        var meanGy = [Float](repeating: 0, count: totalPx)
        for p in 0..<totalPx {
            let mgx = sumGx[p] * invS
            let mgy = sumGy[p] * invS
            let mmag = sumMag[p] * invS
            meanGx[p] = mgx
            meanGy[p] = mgy
            let coh = hypot(mgx, mgy) / (mmag + 1e-4)
            if coh > 0.72 && mmag > 18.0 {
                strongEdges[p] = true
            }
        }

        let grouped = dilateBox(strongEdges, w: W, h: H, k: 37)
        let cc = connectedComponents(mask: grouped, w: W, h: H)
        var rawROIs: [ROI] = []
        for c in 1..<cc.count {
            let st = cc.stats[c]
            let candidate = ROI.clamped(x0: st.x0 - 16, y0: st.y0 - 16,
                                        x1: st.x0 + st.w + 16, y1: st.y0 + st.h + 16,
                                        width: W, height: H)
            guard candidate.w >= 16, candidate.h >= 12 else { continue }
            var edgeCount = 0
            for y in candidate.y0..<candidate.y1 {
                let row = y * W
                for x in candidate.x0..<candidate.x1 where strongEdges[row + x] {
                    edgeCount += 1
                }
            }
            guard edgeCount >= 40, candidate.w * candidate.h <= (totalPx * 45) / 100 else { continue }
            rawROIs.append(candidate)
        }

        // Merge only overlapping/nearby persistent regions (e.g. close strokes of the same overlay)
        var mergedROIs = rawROIs
        var didMerge = true
        while didMerge {
            didMerge = false
            outer: for i in 0..<mergedROIs.count {
                for j in (i + 1)..<mergedROIs.count {
                    if roisOverlap(mergedROIs[i], mergedROIs[j], pad: 4) {
                        let comb = ROI.clamped(
                            x0: min(mergedROIs[i].x0, mergedROIs[j].x0),
                            y0: min(mergedROIs[i].y0, mergedROIs[j].y0),
                            x1: max(mergedROIs[i].x1, mergedROIs[j].x1),
                            y1: max(mergedROIs[i].y1, mergedROIs[j].y1),
                            width: W, height: H
                        )
                        mergedROIs[i] = comb
                        mergedROIs.remove(at: j)
                        didMerge = true
                        break outer
                    }
                }
            }
        }

        var templates: [PersistentOverlayTemplate] = []
        for roi in mergedROIs {
            try Task.checkCancellation()
            let rw = roi.w, rh = roi.h
            let rCount = rw * rh
            guard rCount <= (totalPx * 45) / 100, rw >= 16, rh >= 12 else { continue }

            var subEdgePts: [(lx: Int, ly: Int, ux: Float, uy: Float)] = []
            var subELocal = [Bool](repeating: false, count: rCount)
            for ly in 1..<(rh - 1) {
                let gy = roi.y0 + ly
                for lx in 1..<(rw - 1) {
                    let gx = roi.x0 + lx
                    let gp = gy * W + gx
                    if strongEdges[gp] {
                        let lp = ly * rw + lx
                        subELocal[lp] = true
                        let vx = meanGx[gp], vy = meanGy[gp]
                        let vn = max(1e-4, hypot(vx, vy))
                        subEdgePts.append((lx, ly, vx / vn, vy / vn))
                    }
                }
            }
            guard subEdgePts.count >= 40 else { continue }

            let evalStride = max(1, subEdgePts.count / 500)
            let evalPts = stride(from: 0, to: subEdgePts.count, by: evalStride).map { subEdgePts[$0] }

            // Gate 2: Reject changing centered bottom subtitle bands (>= 3 distinct horizontal speech lines),
            // preserving off-center narrow corner badges (e.g. bottom-left "广告")
            if Double(roi.y1) >= 0.66 * Double(H) &&
                Double(roi.w) >= 0.24 * Double(W) &&
                abs(Double(roi.x0 + roi.x1) * 0.5 - 0.5 * Double(W)) <= 0.24 * Double(W) {
                var uniqueTexts: [String] = []
                for d in dets where d.angle <= 4.0 && overlapsROI(d, roi, pad: 8) {
                    let clean = stripBulletPrefix(d.text)
                    guard !clean.isEmpty else { continue }
                    if !uniqueTexts.contains(where: { textSim($0, clean) >= 0.45 }) {
                        uniqueTexts.append(clean)
                    }
                }
                if uniqueTexts.count >= 3 { continue }
            }

            // Stream only `roi` strips from `S` snapshots to score active frames and compute active-only stats
            var snapPatches = [[UInt8]]()
            snapPatches.reserveCapacity(S)
            var activeSnaps: [Int] = []
            var rGray = [Float](repeating: 0, count: rCount)

            for s in 0..<S {
                try Task.checkCancellation()
                var patch = [UInt8](repeating: 0, count: rCount * 3)
                patch.withUnsafeMutableBufferPointer { dstBuf in
                    guard let dstBase = dstBuf.baseAddress else { return }
                    let frameBase = UInt64(s) * UInt64(bytesPerFrame)
                    for r in 0..<rh {
                        let rowOff = frameBase + UInt64(((roi.y0 + r) * W + roi.x0) * 3)
                        try? fh.seek(toOffset: rowOff)
                        if let rowData = try? fh.read(upToCount: rw * 3), rowData.count == rw * 3 {
                            rowData.copyBytes(to: dstBase + r * rw * 3, count: rw * 3)
                        }
                    }
                }
                for p in 0..<rCount {
                    let o = p * 3
                    rGray[p] = 0.299 * Float(patch[o]) + 0.587 * Float(patch[o + 1]) + 0.114 * Float(patch[o + 2])
                }
                var projSum: Float = 0
                for pt in evalPts {
                    let lp = pt.ly * rw + pt.lx
                    let fgx = rGray[lp + 1] - rGray[lp - 1]
                    let fgy = rGray[lp + rw] - rGray[lp - rw]
                    let fmag = max(Float(12.0), hypot(fgx, fgy))
                    projSum += (fgx * pt.ux + fgy * pt.uy) / fmag
                }
                if (projSum / Float(evalPts.count)) > 0.45 {
                    activeSnaps.append(s)
                }
                snapPatches.append(patch)
            }

            let minActive = max(4, Int(Double(S) * 0.40))
            guard activeSnaps.count >= minActive else { continue }

            // Gate 3: 15x separation local near-ring background diversity check (protects UI cards & static walls)
            let dilOuter = dilateBox(subELocal, w: rw, h: rh, k: 29)
            let dilInner = dilateBox(subELocal, w: rw, h: rh, k: 11)
            var nearRingIdx: [Int] = []
            nearRingIdx.reserveCapacity(rCount / 3)
            for p in 0..<rCount where dilOuter[p] && !dilInner[p] {
                nearRingIdx.append(p)
            }
            if nearRingIdx.count < 40 {
                nearRingIdx.removeAll(keepingCapacity: true)
                for y in 0..<rh {
                    for x in 0..<rw where y < 4 || y >= rh - 4 || x < 4 || x >= rw - 4 {
                        nearRingIdx.append(y * rw + x)
                    }
                }
            }
            guard !nearRingIdx.isEmpty else { continue }

            let kAct = activeSnaps.count
            var colVals = [UInt8](repeating: 0, count: kAct)
            let q1Idx = kAct / 4
            let q3Idx = min(kAct - 1, (kAct * 3) / 4)
            var ringIQRs: [Double] = []
            ringIQRs.reserveCapacity(nearRingIdx.count)
            for p in nearRingIdx {
                let o = p * 3
                var iqrSum = 0
                for ch in 0..<3 {
                    for ai in 0..<kAct {
                        colVals[ai] = snapPatches[activeSnaps[ai]][o + ch]
                    }
                    colVals.sort()
                    iqrSum += Int(colVals[q3Idx]) - Int(colVals[q1Idx])
                }
                ringIQRs.append(Double(iqrSum) / 3.0)
            }
            let ringIQRMed = percentile(ringIQRs, 50)
            guard ringIQRMed >= 32.0 else { continue }

            let bgStride = max(1, nearRingIdx.count / 200)
            let bgPts = stride(from: 0, to: nearRingIdx.count, by: bgStride).map { nearRingIdx[$0] }
            var distinctReps: [[UInt8]] = []
            for s in activeSnaps {
                let patch = snapPatches[s]
                var vec = [UInt8]()
                vec.reserveCapacity(bgPts.count * 3)
                for p in bgPts {
                    let o = p * 3
                    vec.append(patch[o]); vec.append(patch[o + 1]); vec.append(patch[o + 2])
                }
                let isNovel = distinctReps.allSatisfy { rep in
                    var diff = 0
                    for idx in 0..<vec.count { diff += abs(Int(vec[idx]) - Int(rep[idx])) }
                    return Double(diff) / Double(vec.count) > 22.0
                }
                if isNovel { distinctReps.append(vec) }
            }
            guard distinctReps.count >= 4 else { continue }

            // Gate 4: Active-frame-only tight silhouette mask + CC noise filtering
            var aSumGx = [Float](repeating: 0, count: rCount)
            var aSumGy = [Float](repeating: 0, count: rCount)
            var aSumMag = [Float](repeating: 0, count: rCount)
            for ai in 0..<kAct {
                let patch = snapPatches[activeSnaps[ai]]
                for p in 0..<rCount {
                    let o = p * 3
                    rGray[p] = 0.299 * Float(patch[o]) + 0.587 * Float(patch[o + 1]) + 0.114 * Float(patch[o + 2])
                }
                for y in 1..<(rh - 1) {
                    let row = y * rw
                    for x in 1..<(rw - 1) {
                        let p = row + x
                        let fgx = rGray[p + 1] - rGray[p - 1]
                        let fgy = rGray[p + rw] - rGray[p - rw]
                        aSumGx[p] += fgx; aSumGy[p] += fgy; aSumMag[p] += hypot(fgx, fgy)
                    }
                }
            }

            let invAct = 1.0 / Float(kAct)
            var aCoh = [Float](repeating: 0, count: rCount)
            var aMmag = [Float](repeating: 0, count: rCount)
            var aIQR0 = [Float](repeating: 255, count: rCount)
            var aIQR1 = [Float](repeating: 255, count: rCount)
            var aIQR2 = [Float](repeating: 255, count: rCount)
            var aMeanR = [Float](repeating: 0, count: rCount)
            var aMeanG = [Float](repeating: 0, count: rCount)
            var aMeanB = [Float](repeating: 0, count: rCount)

            for p in 0..<rCount {
                let mgx = aSumGx[p] * invAct
                let mgy = aSumGy[p] * invAct
                let mmag = aSumMag[p] * invAct
                aMmag[p] = mmag
                aCoh[p] = hypot(mgx, mgy) / (mmag + 1e-4)

                let o = p * 3
                for ch in 0..<3 {
                    var sumC = 0
                    for ai in 0..<kAct {
                        let v = snapPatches[activeSnaps[ai]][o + ch]
                        colVals[ai] = v
                        sumC += Int(v)
                    }
                    let meanC = Float(sumC) * invAct
                    if ch == 0 { aMeanR[p] = meanC }
                    else if ch == 1 { aMeanG[p] = meanC }
                    else { aMeanB[p] = meanC }
                    colVals.sort()
                    let iqCh = Float(Int(colVals[q3Idx]) - Int(colVals[q1Idx]))
                    if ch == 0 { aIQR0[p] = iqCh }
                    else if ch == 1 { aIQR1[p] = iqCh }
                    else { aIQR2[p] = iqCh }
                }
            }

            var edgeCore = [Bool](repeating: false, count: rCount)
            var strongSupport = [Bool](repeating: false, count: rCount)
            for p in 0..<rCount {
                if aCoh[p] > 0.46 && aMmag[p] > 10.0 { edgeCore[p] = true }
                if aCoh[p] > 0.60 && aMmag[p] > 12.0 { strongSupport[p] = true }
            }

            let bgDil = dilateBox(edgeCore, w: rw, h: rh, k: 17)
            let invSpanW = 1.0 / Double(max(1, rw - 1))
            let invSpanH = 1.0 / Double(max(1, rh - 1))
            var bgXns: [Double] = [], bgYns: [Double] = []
            var bgRs: [Double] = [], bgGs: [Double] = [], bgBs: [Double] = []
            var bgI0s: [Double] = [], bgI1s: [Double] = [], bgI2s: [Double] = []
            bgXns.reserveCapacity(rCount / 3); bgYns.reserveCapacity(rCount / 3)
            bgRs.reserveCapacity(rCount / 3); bgGs.reserveCapacity(rCount / 3); bgBs.reserveCapacity(rCount / 3)
            bgI0s.reserveCapacity(rCount / 3); bgI1s.reserveCapacity(rCount / 3); bgI2s.reserveCapacity(rCount / 3)
            for p in 0..<rCount {
                let ly = p / rw, lx = p - ly * rw
                let isBorder = ly < 4 || ly >= rh - 4 || lx < 4 || lx >= rw - 4
                if !bgDil[p] || isBorder {
                    bgXns.append(Double(lx) * invSpanW - 0.5)
                    bgYns.append(Double(ly) * invSpanH - 0.5)
                    bgRs.append(Double(aMeanR[p])); bgGs.append(Double(aMeanG[p])); bgBs.append(Double(aMeanB[p]))
                    bgI0s.append(Double(aIQR0[p])); bgI1s.append(Double(aIQR1[p])); bgI2s.append(Double(aIQR2[p]))
                }
            }
            let bgSurfaces = fitBilinearBgSurfaces(
                xns: bgXns,
                yns: bgYns,
                channels: [bgRs, bgGs, bgBs, bgI0s, bgI1s, bgI2s],
                defaults: [128.0, 128.0, 128.0, 70.0, 70.0, 70.0]
            )
            @inline(__always)
            func evalSurface(_ c: (Double, Double, Double, Double), _ xn: Double, _ yn: Double, minV: Float, maxV: Float) -> Float {
                let v = Float(c.0 + c.1 * xn + c.2 * yn + c.3 * xn * yn)
                return min(maxV, max(minV, v))
            }

            let tightEnv = dilateBox(edgeCore, w: rw, h: rh, k: 9)
            var rawComb = [Bool](repeating: false, count: rCount)
            for ly in 0..<rh {
                let yn = Double(ly) * invSpanH - 0.5
                let row = ly * rw
                for lx in 0..<rw {
                    let p = row + lx
                    guard tightEnv[p] else { continue }
                    if edgeCore[p] {
                        rawComb[p] = true
                        continue
                    }
                    let xn = Double(lx) * invSpanW - 0.5
                    let bgR = evalSurface(bgSurfaces[0], xn, yn, minV: 0.0, maxV: 255.0)
                    let bgG = evalSurface(bgSurfaces[1], xn, yn, minV: 0.0, maxV: 255.0)
                    let bgB = evalSurface(bgSurfaces[2], xn, yn, minV: 0.0, maxV: 255.0)
                    let bgI0 = evalSurface(bgSurfaces[3], xn, yn, minV: 20.0, maxV: 255.0)
                    let bgI1 = evalSurface(bgSurfaces[4], xn, yn, minV: 20.0, maxV: 255.0)
                    let bgI2 = evalSurface(bgSurfaces[5], xn, yn, minV: 20.0, maxV: 255.0)
                    let r0 = min(Float(1.0), max(Float(0.0), aIQR0[p] / bgI0))
                    let r1 = min(Float(1.0), max(Float(0.0), aIQR1[p] / bgI1))
                    let r2 = min(Float(1.0), max(Float(0.0), aIQR2[p] / bgI2))
                    let kPx = max(min(r0, r1), min(max(r0, r1), r2))
                    let dr = aMeanR[p] - bgR, dg = aMeanG[p] - bgG, db = aMeanB[p] - bgB
                    let colorDev = sqrt(dr * dr + dg * dg + db * db)
                    if kPx < 0.64 || (kPx < 0.80 && colorDev > 45.0) {
                        rawComb[p] = true
                    }
                }
            }
            let closed = morphCloseBox(rawComb, w: rw, h: rh, k: 3)
            let compCC = connectedComponents(mask: closed, w: rw, h: rh)
            var strongCounts = [Int](repeating: 0, count: compCC.count)
            for p in 0..<rCount where strongSupport[p] {
                let lb = Int(compCC.labels[p])
                if lb > 0 { strongCounts[lb] += 1 }
            }
            let minArea = (rw < 160 && rh < 90) ? 20 : 35
            let minStrong = (rw < 160 && rh < 90) ? 8 : 12
            var filteredMask = [Bool](repeating: false, count: rCount)
            for p in 0..<rCount {
                let lb = Int(compCC.labels[p])
                if lb > 0 && compCC.stats[lb].area >= minArea && strongCounts[lb] >= minStrong {
                    filteredMask[p] = true
                }
            }
            let baseMask = dilateBox(filteredMask, w: rw, h: rh, k: 3)
            var tightMask = baseMask
            // For large persistent overlays, expand exterior boundaries by +2px octagon while
            // keeping enclosed interior counter islands clean so 4:2:0 color halos never leak
            // and solid objects don't merge into giant uniform slabs.
            if rw >= 160 || rh >= 90 {
                var exterior = [Bool](repeating: false, count: rCount)
                var queue: [Int] = []
                queue.reserveCapacity(rCount / 4)
                for x in 0..<rw {
                    if !baseMask[x] { exterior[x] = true; queue.append(x) }
                    let bp = (rh - 1) * rw + x
                    if !baseMask[bp] && !exterior[bp] { exterior[bp] = true; queue.append(bp) }
                }
                for y in 0..<rh {
                    let lp = y * rw
                    if !baseMask[lp] && !exterior[lp] { exterior[lp] = true; queue.append(lp) }
                    let rp = lp + (rw - 1)
                    if !baseMask[rp] && !exterior[rp] { exterior[rp] = true; queue.append(rp) }
                }
                var head = 0
                while head < queue.count {
                    let p = queue[head]
                    head += 1
                    let y = p / rw, x = p - y * rw
                    if x > 0 { let np = p - 1; if !baseMask[np] && !exterior[np] { exterior[np] = true; queue.append(np) } }
                    if x + 1 < rw { let np = p + 1; if !baseMask[np] && !exterior[np] { exterior[np] = true; queue.append(np) } }
                    if y > 0 { let np = p - rw; if !baseMask[np] && !exterior[np] { exterior[np] = true; queue.append(np) } }
                    if y + 1 < rh { let np = p + rw; if !baseMask[np] && !exterior[np] { exterior[np] = true; queue.append(np) } }
                }
                for y in 0..<rh {
                    let row = y * rw
                    for x in 0..<rw where baseMask[row + x] {
                        for dy in -2...2 {
                            let ny = y + dy
                            guard ny >= 0 && ny < rh else { continue }
                            let dxLim = (abs(dy) == 2) ? 1 : 2
                            let nRow = ny * rw
                            let nx0 = max(0, x - dxLim), nx1 = min(rw - 1, x + dxLim)
                            for nx in nx0...nx1 {
                                let np = nRow + nx
                                if baseMask[np] || exterior[np] {
                                    tightMask[np] = true
                                }
                            }
                        }
                    }
                }
            }
            guard tightMask.contains(true) else { continue }

            let tStride = max(1, evalPts.count / 360)
            let templatePts: [EdgeTemplatePt] = stride(from: 0, to: evalPts.count, by: tStride).map { idx in
                let pt = evalPts[idx]
                return EdgeTemplatePt(x: roi.x0 + pt.lx, y: roi.y0 + pt.ly, ux: pt.ux, uy: pt.uy)
            }
            let activeShots = Set(activeSnaps.map { snapshotMeta[$0].shotID })
            templates.append(PersistentOverlayTemplate(
                roi: roi, tightMask: tightMask, templatePts: templatePts, activeShotIDs: activeShots
            ))
        }
        return templates
    }

    /// Fits 4-term 2D bilinear background planes (`c0 + c1*xn + c2*yn + c3*xn*yn`) simultaneously
    /// across multiple channels using Gaussian elimination with partial pivoting, falling back to
    /// flat channel medians if background samples are sparse or singular.
    private static func fitBilinearBgSurfaces(
        xns: [Double], yns: [Double], channels: [[Double]], defaults: [Double]
    ) -> [(Double, Double, Double, Double)] {
        let m = xns.count
        let kCh = channels.count
        let fallback: [(Double, Double, Double, Double)] = (0..<kCh).map { ch in
            let vals = channels[ch]
            let med = vals.isEmpty ? defaults[ch] : percentile(vals, 50)
            return (med, 0.0, 0.0, 0.0)
        }
        guard m >= 16 else { return fallback }

        var a = Array(repeating: Array(repeating: 0.0, count: 4), count: 4)
        var rhs = Array(repeating: Array(repeating: 0.0, count: kCh), count: 4)
        for i in 0..<m {
            let x = xns[i], y = yns[i], xy = x * y
            let phi0 = 1.0, phi1 = x, phi2 = y, phi3 = xy
            let p = [phi0, phi1, phi2, phi3]
            for r in 0..<4 {
                let pr = p[r]
                for c in r..<4 { a[r][c] += pr * p[c] }
                for ch in 0..<kCh { rhs[r][ch] += pr * channels[ch][i] }
            }
        }
        for r in 0..<4 {
            for c in 0..<r { a[r][c] = a[c][r] }
        }

        for col in 0..<4 {
            var piv = col
            var best = abs(a[col][col])
            for r in (col + 1)..<4 {
                let v = abs(a[r][col])
                if v > best { best = v; piv = r }
            }
            guard best > 1e-9 else { return fallback }
            if piv != col {
                a.swapAt(col, piv)
                rhs.swapAt(col, piv)
            }
            let invDiag = 1.0 / a[col][col]
            for c in col..<4 { a[col][c] *= invDiag }
            for ch in 0..<kCh { rhs[col][ch] *= invDiag }
            for r in 0..<4 where r != col {
                let f = a[r][col]
                if f == 0 { continue }
                for c in col..<4 { a[r][c] -= f * a[col][c] }
                for ch in 0..<kCh { rhs[r][ch] -= f * rhs[col][ch] }
            }
        }
        return (0..<kCh).map { ch in
            (rhs[0][ch], rhs[1][ch], rhs[2][ch], rhs[3][ch])
        }
    }

    private static func buildGlobalPlan(dets: [OCRDet], sampledFrames: [Int],
                                        shotIDs: [Int], totalFrames: Int, W: Int, H: Int,
                                        ocrStep: Int, options: AutoOptions,
                                        bankURL: URL?, snapshotMeta: [(frame: Int, shotID: Int)],
                                        sampledUIRects: [Int: ROI] = [:]) throws -> GlobalSubtitlePlan {
        let dW = Double(W), dH = Double(H)
        var detsByFrame: [Int: [OCRDet]] = [:]
        for d in dets { detsByFrame[d.frame, default: []].append(d) }

        // 0. Global Persistent Static Overlays across Y 0%..100% (captures review watermarks & persistent corner badges)
        var persistentOverlays: [PersistentOverlayTemplate] = []
        if options.removeWatermarks, let bankURL, snapshotMeta.count >= 6 {
            persistentOverlays = try detectPersistentStaticOverlays(
                bankURL: bankURL, snapshotMeta: snapshotMeta, dets: dets, W: W, H: H
            )
        }
        func overlapsAnyPersistent(_ d: OCRDet, pad: Int = 6) -> Bool {
            let sid = (d.frame >= 0 && d.frame < shotIDs.count) ? shotIDs[d.frame] : -1
            return persistentOverlays.contains { po in
                po.activeShotIDs.contains(sid) && overlapsROI(d, po.roi, pad: pad)
            }
        }

        // 1. Middle-screen UI Card Protection with shot-scoped temporal propagation
        var strongUI: [ROI?] = Array(repeating: nil, count: totalFrames)
        if options.protectMidScreenUI {
            for f in sampledFrames {
                let nonPersistent = (detsByFrame[f] ?? []).filter { !overlapsAnyPersistent($0, pad: 6) }
                if let ui = sampledUIRects[f], !ui.isEmpty,
                   nonPersistent.contains(where: { overlapsROI($0, ui, pad: 8) }) {
                    strongUI[f] = ui
                } else if sampledUIRects[f] == nil,
                          let ui = detectMidScreenUIRect(dets: nonPersistent, W: W, H: H) {
                    strongUI[f] = ui
                }
            }
        }

        var protectedUIRects: [ROI?] = strongUI
        if options.protectMidScreenUI {
            var shotSpans: [Int: (Int, Int)] = [:]
            for f in 0..<totalFrames {
                let s = shotIDs[f]
                if let cur = shotSpans[s] { shotSpans[s] = (cur.0, f) }
                else { shotSpans[s] = (f, f) }
            }
            let distLimit = min(2, max(1, ocrStep - 1))
            for f in 0..<totalFrames where strongUI[f] != nil {
                guard let box = strongUI[f], let (sLo, sHi) = shotSpans[shotIDs[f]] else { continue }
                let uiGapTol = max(3, ocrStep)
                // Propagate backward without chaining across UI-free curtain frames
                var k = f - 1
                while k >= max(sLo, f - 48) {
                    let dist = f - k
                    let hasOverlapDet = (max(sLo, k - uiGapTol)...k).contains { j in
                        (detsByFrame[j] ?? []).contains {
                            !overlapsAnyPersistent($0, pad: 6) && overlapsROI($0, box, pad: 12)
                                && $0.cy >= 0.21 * dH && $0.cy <= 0.74 * dH && $0.h <= 0.042 * dH
                        }
                    }
                    if dist <= distLimit || hasOverlapDet {
                        if let existing = protectedUIRects[k] {
                            protectedUIRects[k] = ROI(
                                x0: min(existing.x0, box.x0), y0: min(existing.y0, box.y0),
                                x1: max(existing.x1, box.x1), y1: max(existing.y1, box.y1)
                            )
                        } else {
                            protectedUIRects[k] = box
                        }
                        k -= 1
                    } else {
                        break
                    }
                }
                // Propagate forward without chaining across UI-free curtain frames
                k = f + 1
                while k <= min(sHi, f + 48) {
                    let dist = k - f
                    let hasOverlapDet = (k...min(sHi, k + uiGapTol)).contains { j in
                        (detsByFrame[j] ?? []).contains {
                            !overlapsAnyPersistent($0, pad: 6) && overlapsROI($0, box, pad: 12)
                                && $0.cy >= 0.21 * dH && $0.cy <= 0.74 * dH && $0.h <= 0.042 * dH
                        }
                    }
                    if dist <= distLimit || hasOverlapDet {
                        if let existing = protectedUIRects[k] {
                            protectedUIRects[k] = ROI(
                                x0: min(existing.x0, box.x0), y0: min(existing.y0, box.y0),
                                x1: max(existing.x1, box.x1), y1: max(existing.y1, box.y1)
                            )
                        } else {
                            protectedUIRects[k] = box
                        }
                        k += 1
                    } else {
                        break
                    }
                }
            }
        }

        // 2. Only extract true explicit watermarks (URL/@/vlog) across top/bottom bands so dialogue/titles
        //    whose phrasing happens to overlap are NEVER hijacked away from stepped-plate & top-title layers.
        var explicitWmCandidates: [OCRDet] = []
        for d in dets where !overlapsAnyPersistent(d, pad: 6) {
            if options.protectMidScreenUI, let ui = protectedUIRects[d.frame], overlapsROI(d, ui, pad: 8) {
                continue
            }
            if looksLikeWatermark(d.text) {
                explicitWmCandidates.append(d)
            }
        }
        let (wmMoving, wmJumping, _) = classifyTracks(dets: explicitWmCandidates, nFrames: totalFrames, W: W, H: H)
        var verifiedWatermarkItems: [OCRDet] = []
        for mt in wmMoving { verifiedWatermarkItems.append(contentsOf: mt.items) }
        for jt in wmJumping { verifiedWatermarkItems.append(contentsOf: jt.items) }

        // Key-set to avoid treating verified explicit moving/jumping watermarks as static titles/subtitles
        func wmKey(_ d: OCRDet) -> String {
            "\(d.frame)|\(Int(d.x0.rounded()))|\(Int(d.y0.rounded()))|\(d.text)"
        }
        let wmKeys = Set(verifiedWatermarkItems.map(wmKey))

        // 3. Extract Bottom Subtitle Lines per Shot (stepped/T-shaped full-plate & bare-stroke handling)
        var bottomRawLinesPerFrame = [[ROI]](repeating: [], count: totalFrames)
        if options.removeBottomSubtitles {
            var botDetsPerFrame: [Int: [OCRDet]] = [:]
            for d in dets where !wmKeys.contains(wmKey(d)) && !overlapsAnyPersistent(d, pad: 6) {
                guard d.cy >= 0.68 * dH && d.cy <= 0.96 * dH && d.angle <= 4.0 else { continue }
                guard !looksLikeRepeatedDigitJunk(d.text) else { continue }
                let isCenteredSpeech = d.cy >= 0.67 * dH && abs(d.cx - 0.5 * dW) <= 0.24 * dW && d.angle <= 3.5
                if !isCenteredSpeech, let ui = protectedUIRects[d.frame], overlapsROI(d, ui, pad: 4) { continue }
                botDetsPerFrame[d.frame, default: []].append(d)
            }

            var lineItems: [OCRDet] = []
            for f in sampledFrames {
                if let ds = botDetsPerFrame[f], !ds.isEmpty {
                    lineItems.append(contentsOf: clusterHorizontalLines(ds, W: W))
                }
            }
            lineItems.sort { ($0.frame, $0.y0, $0.x0) < ($1.frame, $1.y0, $1.x0) }

            struct BotSeg { var start: Int; var end: Int; var shot: Int; var repText: String; var items: [OCRDet] }
            var botSegs: [BotSeg] = []
            for d in lineItems {
                let s = shotIDs[d.frame]
                var linkedIdx: Int?
                for idx in stride(from: botSegs.count - 1, through: 0, by: -1) {
                    let seg = botSegs[idx]
                    guard seg.shot == s else { continue }
                    guard (d.frame - seg.end) <= ocrStep * 3 else { continue }
                    guard let lastItem = seg.items.last else { continue }
                    let yOv = min(d.y1, lastItem.y1) - max(d.y0, lastItem.y0)
                    let minH = max(1.0, min(d.h, lastItem.h))
                    let hRatio = minH / max(1.0, max(d.h, lastItem.h))
                    if yOv >= 0.40 * minH && hRatio >= 0.55 && textSim(d.text, seg.repText, hA: d.h, hB: lastItem.h) >= 0.48 {
                        linkedIdx = idx
                        break
                    }
                }
                if let idx = linkedIdx {
                    botSegs[idx].items.append(d)
                    botSegs[idx].end = max(botSegs[idx].end, d.frame)
                    if d.text.count > botSegs[idx].repText.count { botSegs[idx].repText = d.text }
                } else {
                    botSegs.append(BotSeg(start: d.frame, end: d.frame, shot: s, repText: d.text, items: [d]))
                }
            }

            let anchorSegs = botSegs.filter { seg in
                let medCX = percentile(seg.items.map(\.cx), 50)
                let maxAng = seg.items.map(\.angle).max() ?? 0
                let medW = percentile(seg.items.map(\.w), 50)
                return abs(medCX - 0.5 * dW) <= 0.22 * dW && maxAng <= 3.0 && medW >= 0.10 * dW
            }
            let hasDomBand = anchorSegs.count >= 2
            let domMidY = hasDomBand ? percentile(anchorSegs.map { percentile($0.items.map(\.cy), 50) }, 50) : 0.0
            let domH = hasDomBand ? percentile(anchorSegs.map { percentile($0.items.map(\.h), 50) }, 50) : 0.0

            let keptBotSegs = botSegs.filter { seg in
                let medCX = percentile(seg.items.map(\.cx), 50)
                let medCY = percentile(seg.items.map(\.cy), 50)
                let medW = percentile(seg.items.map(\.w), 50)
                let medH = percentile(seg.items.map(\.h), 50)

                // Reject off-center narrow printed props/bags (e.g. "SM" / "tiCoffeo" / "SALRF")
                if abs(medCX - 0.5 * dW) > 0.24 * dW && medW < 0.36 * dW {
                    return false
                }
                if hasDomBand && (medH < 0.52 * domH || medH > 1.75 * domH) {
                    return false
                }
                if seg.items.count >= 3 {
                    let y0s = seg.items.map(\.y0)
                    let x0s = seg.items.map(\.x0)
                    let ySpan = seg.items.count >= 4
                        ? (percentile(y0s, 90) - percentile(y0s, 10))
                        : ((y0s.max() ?? 0) - (y0s.min() ?? 0))
                    let xSpan = seg.items.count >= 4
                        ? (percentile(x0s, 90) - percentile(x0s, 10))
                        : ((x0s.max() ?? 0) - (x0s.min() ?? 0))
                    if ySpan > max(22.0, 0.022 * dH) ||
                        (abs(medCX - 0.5 * dW) > 0.16 * dW && xSpan > max(36.0, 0.05 * dW) && medW < 0.40 * dW) {
                        return false
                    }
                }
                if seg.items.count >= 2 { return true }
                let maxScore = seg.items.map(\.score).max() ?? 0
                if hasDomBand && abs(medCY - domMidY) <= domH * 1.4 && medH >= 0.65 * domH && medH <= 1.45 * domH {
                    return maxScore >= 0.24
                }
                return maxScore >= 0.35
            }

            let padF = max(0, ocrStep - 1)
            struct PlannedBotSpan { let seg: BotSeg; let rawROI: ROI }
            var plannedSpans: [PlannedBotSpan] = []
            plannedSpans.reserveCapacity(keptBotSegs.count)
            for seg in keptBotSegs {
                let widths = seg.items.map(\.w).sorted()
                let medW = widths[widths.count / 2]
                let filtered = seg.items.count >= 3 ? seg.items.filter { $0.w <= medW * 1.45 } : seg.items
                let useItems = filtered.isEmpty ? seg.items : filtered
                var boxSource = useItems
                if hasDomBand {
                    let centeredItems = useItems.filter {
                        abs($0.cx - 0.5 * dW) <= 0.08 * dW && $0.h <= domH * 1.32
                    }
                    if !centeredItems.isEmpty { boxSource = centeredItems }
                }
                let srcWidths = boxSource.map(\.w).sorted()
                let srcMedW = srcWidths[srcWidths.count / 2]
                let maxW = boxSource.map(\.w).max() ?? srcMedW
                let peakItems = boxSource.filter { $0.w >= maxW * 0.70 }
                let boxItems = peakItems.isEmpty ? boxSource : peakItems
                let useQuantile = boxItems.count >= 4
                var rawX0 = useQuantile ? percentile(boxItems.map(\.x0), 20) : (boxItems.map(\.x0).min() ?? 0)
                var rawY0 = useQuantile ? percentile(boxItems.map(\.y0), 25) : (boxItems.map(\.y0).min() ?? 0)
                var rawX1 = useQuantile ? percentile(boxItems.map(\.x1), 80) : (boxItems.map(\.x1).max() ?? 0)
                var rawY1 = useQuantile ? percentile(boxItems.map(\.y1), 75) : (boxItems.map(\.y1).max() ?? 0)
                if hasDomBand {
                    let leftDist = max(0.0, 0.5 * dW - rawX0)
                    let rightDist = max(0.0, rawX1 - 0.5 * dW)
                    let isAsymmetricSideProp = abs(rightDist - leftDist) > 0.14 * dW
                        && max(leftDist, rightDist) > max(0.05 * dW, min(leftDist, rightDist)) * 1.65
                    if isAsymmetricSideProp {
                        if rightDist > leftDist {
                            rawX1 = min(rawX1, 0.5 * dW + leftDist + 0.005 * dW)
                        } else {
                            rawX0 = max(rawX0, 0.5 * dW - rightDist - 0.005 * dW)
                        }
                        if (rawY1 - rawY0) > domH * 1.25 {
                            rawY0 = max(rawY0, domMidY - domH * 0.52)
                            rawY1 = min(rawY1, domMidY + domH * 0.52)
                        }
                    }
                }
                let rawROI = ROI.clamped(
                    x0: Int(floor(rawX0)),
                    y0: Int(floor(rawY0)),
                    x1: Int(ceil(rawX1)),
                    y1: Int(ceil(rawY1)),
                    width: W, height: H
                )
                guard !rawROI.isEmpty else { continue }
                plannedSpans.append(PlannedBotSpan(seg: seg, rawROI: rawROI))
            }
            @inline(__always)
            func mergeOrAppendBottomROI(frame f: Int, roi r: ROI, startIdx: Int) {
                if let hit = (startIdx..<bottomRawLinesPerFrame[f].count).first(where: {
                    roisOverlap(bottomRawLinesPerFrame[f][$0], r, pad: 4)
                }) {
                    let cur = bottomRawLinesPerFrame[f][hit]
                    bottomRawLinesPerFrame[f][hit] = ROI(
                        x0: min(cur.x0, r.x0), y0: min(cur.y0, r.y0),
                        x1: max(cur.x1, r.x1), y1: max(cur.y1, r.y1)
                    )
                } else {
                    bottomRawLinesPerFrame[f].append(r)
                }
            }
            for item in plannedSpans {
                let s = max(0, item.seg.start), e = min(totalFrames - 1, item.seg.end)
                guard e >= s else { continue }
                for f in s...e {
                    mergeOrAppendBottomROI(frame: f, roi: item.rawROI, startIdx: 0)
                }
            }
            let coreCountsPerFrame = bottomRawLinesPerFrame.map(\.count)
            for item in plannedSpans where padF > 0 {
                var fLo = item.seg.start
                while fLo > max(0, item.seg.start - padF) && shotIDs[fLo - 1] == item.seg.shot { fLo -= 1 }
                var fHi = item.seg.end
                while fHi < min(totalFrames - 1, item.seg.end + padF) && shotIDs[fHi + 1] == item.seg.shot { fHi += 1 }
                for f in fLo...fHi where f < item.seg.start || f > item.seg.end {
                    let coreCnt = coreCountsPerFrame[f]
                    if (0..<coreCnt).contains(where: { roisOverlap(bottomRawLinesPerFrame[f][$0], item.rawROI, pad: 4) }) {
                        continue
                    }
                    mergeOrAppendBottomROI(frame: f, roi: item.rawROI, startIdx: coreCnt)
                }
            }
            for f in 0..<totalFrames where bottomRawLinesPerFrame[f].count > 1 {
                bottomRawLinesPerFrame[f].sort { $0.y0 < $1.y0 }
            }
        }

        // 3B. Extract Mid-Screen Dynamic Subtitles (0.24*H .. 0.68*H, strictly outside protected UI & printed props)
        var midRawLinesPerFrame = [[ROI]](repeating: [], count: totalFrames)
        if options.removeMidSubtitles {
            var midDetsPerFrame: [Int: [OCRDet]] = [:]
            for d in dets where !wmKeys.contains(wmKey(d)) && !overlapsAnyPersistent(d, pad: 6) {
                guard d.cy >= 0.24 * dH && d.cy < 0.68 * dH && d.angle <= 4.5 else { continue }
                guard !looksLikeWatermark(d.text), !looksLikeRepeatedDigitJunk(d.text) else { continue }
                if options.protectMidScreenUI, let ui = protectedUIRects[d.frame], overlapsROI(d, ui, pad: 8) {
                    continue
                }
                midDetsPerFrame[d.frame, default: []].append(d)
            }

            var midLineItems: [OCRDet] = []
            for f in sampledFrames {
                if let ds = midDetsPerFrame[f], !ds.isEmpty {
                    midLineItems.append(contentsOf: clusterHorizontalLines(ds, W: W))
                }
            }
            midLineItems.sort { ($0.frame, $0.y0, $0.x0) < ($1.frame, $1.y0, $1.x0) }

            struct MidSeg { var start: Int; var end: Int; var shot: Int; var repText: String; var items: [OCRDet] }
            var midSegs: [MidSeg] = []
            for d in midLineItems {
                let s = shotIDs[d.frame]
                var linkedIdx: Int?
                for idx in stride(from: midSegs.count - 1, through: 0, by: -1) {
                    let seg = midSegs[idx]
                    guard seg.shot == s, (d.frame - seg.end) <= max(2, ocrStep * 3) else { continue }
                    guard let lastItem = seg.items.last else { continue }
                    let yOv = min(d.y1, lastItem.y1) - max(d.y0, lastItem.y0)
                    let minH = max(1.0, min(d.h, lastItem.h))
                    let hRatio = minH / max(1.0, max(d.h, lastItem.h))
                    if yOv >= 0.40 * minH && hRatio >= 0.55 && textSim(d.text, seg.repText, hA: d.h, hB: lastItem.h) >= 0.48 {
                        linkedIdx = idx
                        break
                    }
                }
                if let idx = linkedIdx {
                    midSegs[idx].items.append(d)
                    midSegs[idx].end = max(midSegs[idx].end, d.frame)
                    if d.text.count > midSegs[idx].repText.count { midSegs[idx].repText = d.text }
                } else {
                    midSegs.append(MidSeg(start: d.frame, end: d.frame, shot: s, repText: d.text, items: [d]))
                }
            }

            let keptMidSegs = midSegs.filter { seg in
                let medCX = percentile(seg.items.map(\.cx), 50)
                let medW = percentile(seg.items.map(\.w), 50)
                let medH = percentile(seg.items.map(\.h), 50)
                let maxAng = seg.items.map(\.angle).max() ?? 0
                guard abs(medCX - 0.5 * dW) <= 0.16 * dW,
                      medW >= 0.22 * dW,
                      medH >= 0.036 * dH && medH <= 0.12 * dH,
                      maxAng <= 2.5 else {
                    return false
                }
                if seg.items.count >= 2 {
                    let y0s = seg.items.map(\.y0)
                    let x0s = seg.items.map(\.x0)
                    let ySpan = seg.items.count >= 4
                        ? (percentile(y0s, 90) - percentile(y0s, 10))
                        : ((y0s.max() ?? 0) - (y0s.min() ?? 0))
                    let xSpan = seg.items.count >= 4
                        ? (percentile(x0s, 90) - percentile(x0s, 10))
                        : ((x0s.max() ?? 0) - (x0s.min() ?? 0))
                    if ySpan > max(8.0, 0.008 * dH) || xSpan > max(14.0, 0.018 * dW) {
                        return false
                    }
                    return true
                }
                let maxScore = seg.items.map(\.score).max() ?? 0
                return maxScore >= 0.45 && medW >= 0.32 * dW && medH >= 0.042 * dH && abs(medCX - 0.5 * dW) <= 0.10 * dW
            }

            let padMidF = min(1, max(0, ocrStep - 1))
            for seg in keptMidSegs {
                let widths = seg.items.map(\.w).sorted()
                let medW = widths[widths.count / 2]
                let filtered = seg.items.count >= 3 ? seg.items.filter { $0.w <= medW * 1.45 } : seg.items
                let useItems = filtered.isEmpty ? seg.items : filtered
                let rawROI = ROI.clamped(
                    x0: Int(floor(useItems.map(\.x0).min() ?? 0)),
                    y0: Int(floor(useItems.map(\.y0).min() ?? 0)),
                    x1: Int(ceil(useItems.map(\.x1).max() ?? 0)),
                    y1: Int(ceil(useItems.map(\.y1).max() ?? 0)),
                    width: W, height: H
                )
                guard !rawROI.isEmpty else { continue }
                var s = max(0, seg.start - padMidF)
                while s < seg.start && shotIDs[s] != seg.shot { s += 1 }
                var e = min(totalFrames - 1, seg.end + padMidF)
                while e > seg.end && shotIDs[e] != seg.shot { e -= 1 }
                guard e >= s else { continue }
                for f in s...e {
                    if options.protectMidScreenUI, let ui = protectedUIRects[f], roisOverlap(rawROI, ui, pad: 8) {
                        continue
                    }
                    if let hit = midRawLinesPerFrame[f].firstIndex(where: { roisOverlap($0, rawROI, pad: 4) }) {
                        let cur = midRawLinesPerFrame[f][hit]
                        midRawLinesPerFrame[f][hit] = ROI(
                            x0: min(cur.x0, rawROI.x0), y0: min(cur.y0, rawROI.y0),
                            x1: max(cur.x1, rawROI.x1), y1: max(cur.y1, rawROI.y1)
                        )
                    } else {
                        midRawLinesPerFrame[f].append(rawROI)
                    }
                }
            }
            for f in 0..<totalFrames where midRawLinesPerFrame[f].count > 1 {
                midRawLinesPerFrame[f].sort { $0.y0 < $1.y0 }
            }
        }

        // 4. Extract Top Title Tracks per Shot (peak-opacity union + soft-shadow envelope, rejecting printed scene text)
        var topBoxesPerFrame = [[ROI]](repeating: [], count: totalFrames)
        var topRawBoxesPerFrame = [[ROI]](repeating: [], count: totalFrames)
        var rawTopBoxesPerFrame = [[ROI]](repeating: [], count: totalFrames)
        if options.removeTopTitles {
            var topDets: [OCRDet] = []
            for d in dets where !wmKeys.contains(wmKey(d)) && !overlapsAnyPersistent(d, pad: 6) {
                guard d.cy >= 0.02 * dH && d.cy <= 0.24 * dH && d.angle <= 3.5 else { continue }
                if d.h < 0.028 * dH && (d.x0 <= 6.0 || d.x1 >= dW - 6.0) { continue }
                if let ui = protectedUIRects[d.frame], overlapsROI(d, ui, pad: 6) || (d.h < 0.025 * dH && d.cy >= 0.18 * dH) {
                    continue
                }
                topDets.append(d)
            }

            struct TopLineSeg {
                var start: Int
                var end: Int
                var shot: Int
                var minY: Double
                var maxY: Double
                var cx: Double
                var isLeft: Bool
                var items: [OCRDet]
            }
            var topSegs: [TopLineSeg] = []
            let maxTopGap = max(20, ocrStep * 7)
            for d in topDets {
                let s = shotIDs[d.frame]
                var linkedIdx: Int?
                for idx in stride(from: topSegs.count - 1, through: 0, by: -1) {
                    let seg = topSegs[idx]
                    guard seg.shot == s, (d.frame - seg.end) <= maxTopGap else { continue }
                    let segMinY = seg.minY, segMaxY = seg.maxY
                    let yOv = min(d.y1, segMaxY) - max(d.y0, segMinY)
                    let minH = max(1.0, min(d.h, segMaxY - segMinY))
                    guard yOv >= 0.35 * minH else { continue }
                    let segX0 = seg.items.map(\.x0).min() ?? 0
                    let segX1 = seg.items.map(\.x1).max() ?? dW
                    let xOv = min(d.x1, segX1) - max(d.x0, segX0)
                    let minW = max(1.0, min(d.w, segX1 - segX0))
                    if xOv >= 0.20 * minW || (abs(d.cx - seg.cx) < 0.18 * dW && xOv > -0.8 * max(d.h, segMaxY - segMinY)) {
                        linkedIdx = idx
                        break
                    }
                }
                if let idx = linkedIdx {
                    topSegs[idx].items.append(d)
                    topSegs[idx].end = max(topSegs[idx].end, d.frame)
                    topSegs[idx].minY = min(topSegs[idx].minY, d.y0)
                    topSegs[idx].maxY = max(topSegs[idx].maxY, d.y1)
                    let n = Double(topSegs[idx].items.count)
                    topSegs[idx].cx = topSegs[idx].items.map(\.cx).reduce(0, +) / n
                    topSegs[idx].isLeft = topSegs[idx].cx < 0.5 * dW
                } else {
                    topSegs.append(TopLineSeg(
                        start: d.frame, end: d.frame, shot: s,
                        minY: d.y0, maxY: d.y1, cx: d.cx, isLeft: d.cx < 0.5 * dW, items: [d]
                    ))
                }
            }

            // Compute peak-opacity union box per top segment
            struct FinalTopSeg {
                var start: Int
                var end: Int
                let shot: Int
                let isLeft: Bool
                let box: ROI
                let rawBox: ROI
            }
            var finalTopSegs: [FinalTopSeg] = []
            for seg in topSegs where seg.items.count >= 2 || (seg.items.map(\.score).max() ?? 0) >= 0.55 {
                let widths = seg.items.map(\.w).sorted()
                let medW = widths[widths.count / 2]
                if seg.items.count >= 2 {
                    let y0s = seg.items.map(\.y0)
                    let x0s = seg.items.map(\.x0)
                    let driftY = seg.items.count >= 4
                        ? (percentile(y0s, 90) - percentile(y0s, 10))
                        : ((y0s.max() ?? 0) - (y0s.min() ?? 0))
                    let driftX = seg.items.count >= 4
                        ? (percentile(x0s, 90) - percentile(x0s, 10))
                        : ((x0s.max() ?? 0) - (x0s.min() ?? 0))
                    if driftY > max(24.0, 0.022 * dH) ||
                        (medW < 0.30 * dW && driftX > max(36.0, 0.045 * dW) && driftX > 0.25 * medW) {
                        continue
                    }
                }
                let nonOutlier = seg.items.count >= 3 ? seg.items.filter { $0.w <= medW * 2.2 } : seg.items
                let pool = nonOutlier.isEmpty ? seg.items : nonOutlier
                let maxW = pool.map(\.w).max() ?? medW
                let peak = pool.filter { $0.w >= maxW * 0.50 }
                let use = peak.isEmpty ? pool : peak
                let bx0 = use.map(\.x0).min() ?? 0
                let by0 = use.map(\.y0).min() ?? 0
                let bx1 = use.map(\.x1).max() ?? 0
                let by1 = use.map(\.y1).max() ?? 0
                let rawUnpadded = ROI.clamped(x0: Int(floor(bx0)), y0: Int(floor(by0)),
                                              x1: Int(ceil(bx1)), y1: Int(ceil(by1)), width: W, height: H)
                let padded = paddedTopTitleRect(x0: bx0, y0: by0, x1: bx1, y1: by1, W: W, H: H, uiROI: nil)
                guard !padded.isEmpty, !rawUnpadded.isEmpty else { continue }
                finalTopSegs.append(FinalTopSeg(start: seg.start, end: seg.end, shot: seg.shot, isLeft: seg.isLeft, box: padded, rawBox: rawUnpadded))
            }

            // Align simultaneous multi-line titles on the same side + add 2-frame fade pad
            var shotSpans: [Int: (Int, Int)] = [:]
            for f in 0..<totalFrames {
                let s = shotIDs[f]
                if let cur = shotSpans[s] { shotSpans[s] = (cur.0, f) }
                else { shotSpans[s] = (f, f) }
            }
            for i in finalTopSegs.indices {
                var minS = finalTopSegs[i].start
                var maxE = finalTopSegs[i].end
                for j in finalTopSegs.indices where i != j {
                    if finalTopSegs[i].shot == finalTopSegs[j].shot &&
                        finalTopSegs[i].isLeft == finalTopSegs[j].isLeft &&
                        abs(finalTopSegs[i].start - finalTopSegs[j].start) <= 8 &&
                        abs(finalTopSegs[i].end - finalTopSegs[j].end) <= 8 {
                        minS = min(minS, finalTopSegs[j].start)
                        maxE = max(maxE, finalTopSegs[j].end)
                    }
                }
                let (sLo, sHi) = shotSpans[finalTopSegs[i].shot] ?? (0, totalFrames - 1)
                let expS = max(sLo, minS - 1)
                let expE = min(sHi, maxE + 1)
                let b = finalTopSegs[i].box
                let rb = finalTopSegs[i].rawBox
                for f in max(sLo, minS)...min(sHi, maxE) {
                    if let ui = protectedUIRects[f], !ui.isEmpty && roisOverlap(b, ui, pad: 2) && b.y0 < ui.y0 {
                        let clamped = ROI.clamped(x0: b.x0, y0: b.y0, x1: b.x1, y1: min(b.y1, ui.y0 - 4), width: W, height: H)
                        if !clamped.isEmpty { rawTopBoxesPerFrame[f].append(clamped) }
                    } else {
                        rawTopBoxesPerFrame[f].append(b)
                    }
                }
                for f in expS...expE {
                    // Respect protected UI clearance on frame f
                    if let ui = protectedUIRects[f], !ui.isEmpty && roisOverlap(b, ui, pad: 2) && b.y0 < ui.y0 {
                        let clamped = ROI.clamped(x0: b.x0, y0: b.y0, x1: b.x1, y1: min(b.y1, ui.y0 - 4), width: W, height: H)
                        if !clamped.isEmpty {
                            topBoxesPerFrame[f].append(clamped)
                            topRawBoxesPerFrame[f].append(rb)
                        }
                    } else {
                        topBoxesPerFrame[f].append(b)
                        topRawBoxesPerFrame[f].append(rb)
                    }
                }
            }
        }

        // 5. Remaining non-bottom, non-top, non-UI, non-persistent detections for watermark tracking in Pass 2
        var watermarkDetsPerFrame = [[OCRDet]](repeating: [], count: totalFrames)
        if options.removeWatermarks {
            for d in dets where !overlapsAnyPersistent(d, pad: 6) {
                let isWm = wmKeys.contains(wmKey(d))
                if !isWm {
                    if options.protectMidScreenUI, let ui = protectedUIRects[d.frame], overlapsROI(d, ui, pad: 6) {
                        continue
                    }
                    if d.cy >= 0.68 * dH || d.cy <= 0.24 * dH { continue }
                    if d.cy >= 0.22 * dH && d.cy <= 0.68 * dH && !looksLikeWatermark(d.text) { continue }
                }
                watermarkDetsPerFrame[d.frame].append(d)
            }
        }

        // 6. Build Per-Shot Top-Band Donor Snapshot Bank (translation-aligned + bilinear-scrim borrowing)
        var topDonorsByShot: [Int: [TopBandDonorSnapshot]] = [:]
        if options.removeTopTitles, let bankURL, !snapshotMeta.isEmpty {
            topDonorsByShot = try buildTopBandDonorSnapshots(
                bankURL: bankURL, snapshotMeta: snapshotMeta,
                shotIDs: shotIDs, totalFrames: totalFrames, W: W, H: H,
                topBoxesPerFrame: topBoxesPerFrame,
                rawTopBoxesPerFrame: rawTopBoxesPerFrame,
                bottomRawLinesPerFrame: bottomRawLinesPerFrame,
                protectedUIRects: protectedUIRects
            )
        }

        return GlobalSubtitlePlan(
            totalFrames: totalFrames, width: W, height: H, shotIDs: shotIDs,
            bottomRawLinesPerFrame: bottomRawLinesPerFrame,
            midRawLinesPerFrame: midRawLinesPerFrame,
            topBoxesPerFrame: topBoxesPerFrame,
            topRawBoxesPerFrame: topRawBoxesPerFrame,
            protectedUIRects: protectedUIRects,
            watermarkDetsPerFrame: watermarkDetsPerFrame,
            topDonorsByShot: topDonorsByShot,
            persistentOverlays: persistentOverlays
        )
    }

    private static func buildTopBandDonorSnapshots(bankURL: URL,
                                                   snapshotMeta: [(frame: Int, shotID: Int)],
                                                   shotIDs: [Int], totalFrames: Int, W: Int, H: Int,
                                                   topBoxesPerFrame: [[ROI]],
                                                   rawTopBoxesPerFrame: [[ROI]],
                                                   bottomRawLinesPerFrame: [[ROI]],
                                                   protectedUIRects: [ROI?]) throws -> [Int: [TopBandDonorSnapshot]] {
        let fh = try FileHandle(forReadingFrom: bankURL)
        defer { try? fh.close() }
        let bytesPerFrame = W * H * 3

        var maxY1ByShot: [Int: Int] = [:]
        for f in 0..<totalFrames where !topBoxesPerFrame[f].isEmpty {
            let s = shotIDs[f]
            for b in topBoxesPerFrame[f] {
                maxY1ByShot[s] = max(maxY1ByShot[s] ?? 0, b.y1)
            }
        }

        var donorsByShot: [Int: [TopBandDonorSnapshot]] = [:]
        for (shotID, rawMaxY1) in maxY1ByShot {
            let allShotSnaps = snapshotMeta.enumerated().filter { $0.element.shotID == shotID }
            guard allShotSnaps.count >= 2 else { continue }

            let bandH = min(H, min(Int(Double(H) * 0.42), max(rawMaxY1 + 220, Int(Double(H) * 0.36))))
            guard bandH >= 32 else { continue }

            func hasUpperProtectedUI(_ frame: Int) -> Bool {
                let lo = max(0, frame - 6), hi = min(totalFrames - 1, frame + 6)
                for nf in lo...hi where shotIDs[nf] == shotID {
                    if let ui = protectedUIRects[nf], !ui.isEmpty, ui.y0 < Int(Double(H) * 0.18) {
                        return true
                    }
                }
                return false
            }

            func hasNearTopTitle(_ frame: Int) -> Bool {
                !rawTopBoxesPerFrame[frame].isEmpty
            }

            let cleanSnaps = allShotSnaps.filter { !hasUpperProtectedUI($0.element.frame) }
            guard !cleanSnaps.isEmpty else { continue }
            let titleFreeSnaps = cleanSnaps.filter { !hasNearTopTitle($0.element.frame) }
            let candidatePool = cleanSnaps
            let maxSlots = 20
            var pickedSlots: [(offset: Int, element: (frame: Int, shotID: Int))] = []
            var pickedOffsets = Set<Int>()
            let tfPick = titleFreeSnaps.count > maxSlots
                ? linspaceInts(0, titleFreeSnaps.count - 1, count: maxSlots).map { titleFreeSnaps[$0] }
                : titleFreeSnaps
            for s in tfPick where pickedOffsets.insert(s.offset).inserted {
                pickedSlots.append(s)
            }
            if pickedSlots.count < maxSlots {
                let remainingPool = candidatePool.filter { !pickedOffsets.contains($0.offset) }
                let need = maxSlots - pickedSlots.count
                let remPick = remainingPool.count > need
                    ? linspaceInts(0, remainingPool.count - 1, count: need).map { remainingPool[$0] }
                    : remainingPool
                for s in remPick where pickedOffsets.insert(s.offset).inserted {
                    pickedSlots.append(s)
                }
            }
            pickedSlots.sort { $0.element.frame < $1.element.frame }

            let bandROI = ROI(x0: 0, y0: 0, x1: W, y1: bandH)
            let pxCount = W * bandH

            var shotDonors: [TopBandDonorSnapshot] = []
            shotDonors.reserveCapacity(pickedSlots.count)

            for (snapSlot, meta) in pickedSlots {
                try Task.checkCancellation()
                let f = meta.frame
                let offset = UInt64(snapSlot) * UInt64(bytesPerFrame)
                try fh.seek(toOffset: offset)
                guard let data = try fh.read(upToCount: pxCount * 3), data.count == pxCount * 3 else { continue }
                let bandRGB = [UInt8](data)

                var safe = [Bool](repeating: true, count: pxCount)
                let fLo = max(0, f - 6), fHi = min(totalFrames - 1, f + 6)
                for nf in fLo...fHi where shotIDs[nf] == shotID {
                    for b in topBoxesPerFrame[nf] {
                        let bx0 = max(0, b.x0 - 8), bx1 = min(W, b.x1 + 8)
                        let by0 = max(0, b.y0 - 8), by1 = min(bandH, b.y1 + 10)
                        guard bx1 > bx0 && by1 > by0 else { continue }
                        for y in by0..<by1 {
                            let row = y * W
                            for x in bx0..<bx1 { safe[row + x] = false }
                        }
                    }
                    for b in bottomRawLinesPerFrame[nf] {
                        let pBot = paddedBottomRect(x0: Double(b.x0), y0: Double(b.y0), x1: Double(b.x1), y1: Double(b.y1), W: W, H: H, uiROI: nil)
                        let bx0 = max(0, pBot.x0 - 16), bx1 = min(W, pBot.x1 + 16)
                        let by0 = max(0, pBot.y0 - 16), by1 = min(bandH, pBot.y1 + 16)
                        guard bx1 > bx0 && by1 > by0 else { continue }
                        for y in by0..<by1 {
                            let row = y * W
                            for x in bx0..<bx1 { safe[row + x] = false }
                        }
                    }
                    if let ui = protectedUIRects[nf], !ui.isEmpty {
                        // Exclude protected UI card area (header already captured by physical card flood).
                        let bx0 = max(0, ui.x0 - 24), bx1 = min(W, ui.x1 + 24)
                        let by0 = max(0, ui.y0 - 24), by1 = min(bandH, ui.y1 + 16)
                        guard bx1 > bx0 && by1 > by0 else { continue }
                        for y in by0..<by1 {
                            let row = y * W
                            for x in bx0..<bx1 { safe[row + x] = false }
                        }
                    }
                }

                var shadowSafe = [Bool](repeating: true, count: pxCount)
                for b in rawTopBoxesPerFrame[f] {
                    let bx0 = max(0, b.x0 - 48), bx1 = min(W, b.x1 + 48)
                    let by0 = max(0, b.y0 - 80), by1 = min(bandH, b.y1 + 120)
                    guard bx1 > bx0 && by1 > by0 else { continue }
                    for y in by0..<by1 {
                        let row = y * W
                        for x in bx0..<bx1 { shadowSafe[row + x] = false }
                    }
                }
                for b in bottomRawLinesPerFrame[f] {
                    let pBot = paddedBottomRect(x0: Double(b.x0), y0: Double(b.y0), x1: Double(b.x1), y1: Double(b.y1), W: W, H: H, uiROI: nil)
                    let bx0 = max(0, pBot.x0 - 16), bx1 = min(W, pBot.x1 + 16)
                    let by0 = max(0, pBot.y0 - 16), by1 = min(bandH, pBot.y1 + 16)
                    guard bx1 > bx0 && by1 > by0 else { continue }
                    for y in by0..<by1 {
                        let row = y * W
                        for x in bx0..<bx1 { shadowSafe[row + x] = false }
                    }
                }
                if let ui = protectedUIRects[f], !ui.isEmpty {
                    let bx0 = max(0, ui.x0 - 24), bx1 = min(W, ui.x1 + 24)
                    let by0 = max(0, ui.y0 - 24), by1 = min(bandH, ui.y1 + 16)
                    guard bx1 > bx0 && by1 > by0 else { continue }
                    for y in by0..<by1 {
                        let row = y * W
                        for x in bx0..<bx1 { shadowSafe[row + x] = false }
                    }
                }

                let safeCount = safe.reduce(0) { $0 + ($1 ? 1 : 0) }
                if safeCount >= W * 16 {
                    shotDonors.append(TopBandDonorSnapshot(frame: f, roi: bandROI, rgb: bandRGB, safe: safe, shadowSafe: shadowSafe))
                }
            }
            if !shotDonors.isEmpty {
                donorsByShot[shotID] = shotDonors
            }
        }
        return donorsByShot
    }

    private static func rasterizeRoundedRectMask(roi: ROI, W: Int, H: Int, radius: Int, into maskPtr: UnsafeMutablePointer<UInt8>) {
        guard !roi.isEmpty else { return }
        let r = min(radius, min(roi.w, roi.h) / 3)
        for y in roi.y0..<roi.y1 {
            let row = y * W
            let dyTop = y - roi.y0
            let dyBot = (roi.y1 - 1) - y
            for x in roi.x0..<roi.x1 {
                if r > 1 {
                    let dxLeft = x - roi.x0
                    let dxRight = (roi.x1 - 1) - x
                    var cx = -1, cy = -1
                    if dxLeft < r && dyTop < r { cx = roi.x0 + r; cy = roi.y0 + r }
                    else if dxRight < r && dyTop < r { cx = roi.x1 - 1 - r; cy = roi.y0 + r }
                    else if dxLeft < r && dyBot < r { cx = roi.x0 + r; cy = roi.y1 - 1 - r }
                    else if dxRight < r && dyBot < r { cx = roi.x1 - 1 - r; cy = roi.y1 - 1 - r }
                    if cx >= 0 {
                        let ddx = x - cx, ddy = y - cy
                        if ddx * ddx + ddy * ddy > r * r { continue }
                    }
                }
                maskPtr[row + x] = 1
            }
        }
    }

    /// Probes outward from bottom OCR line boxes:
    /// - Branch A (backing-plate detected): swallows the full semi-transparent dark/colored plate cleanly.
    /// - Branch B (bare stroked text with no backing plate): extracts a tight per-frame glyph+outline mask
    ///   without overwriting moving background cups/hands/props inside `paddedBottomRect`.
    /// Returns the subset of `rawLines` that were confirmed to have a backing plate (eligible for Stage 0C).
    @discardableResult
    private static func rasterizeBottomSteppedMasks(store: MappedFrameStore, localFrame i: Int,
                                                    rawLines: [ROI], uiROI: ROI?,
                                                    masks: WindowMasks,
                                                    thinStrokeMasks: WindowMasks,
                                                    shotIDs: [Int],
                                                    windowGlobalStart: Int,
                                                    globalBottomRawLines: [[ROI]]) -> [ROI] {
        guard !rawLines.isEmpty else { return [] }
        let N = store.frameCount
        let W = store.width, H = store.height
        let dst = masks.framePtr(i)
        let thinDst = thinStrokeMasks.framePtr(i)

        let sortedRaws = rawLines.sorted { $0.y0 < $1.y0 }
        let minRawY0 = sortedRaws.first!.y0
        let maxRawY1 = sortedRaws.map(\.y1).max() ?? sortedRaws.last!.y1
        let topBH = max(16, sortedRaws.first!.h)
        let botBH = max(16, sortedRaws.last!.h)
        let refTopY = max(4, minRawY0 - max(38, Int(Double(topBH) * 0.90)))
        let refBotY = min(H - 5, maxRawY1 + max(30, Int(Double(botBH) * 0.85)))

        struct ProbedLine {
            var raw: ROI
            var box: ROI
            var hasPlateTop: Bool
            var plateY0: Int
            var hasPlateBot: Bool
            var plateY1: Int
            var bestTopEdgeFrac: Float
            var bestBotEdgeFrac: Float
            var darkInFrac: Float
            var darkColFrac: Float
        }

        var probed: [ProbedLine] = []
        probed.reserveCapacity(sortedRaws.count)

        store.withFrameBytes(i) { framePtr in
            @inline(__always)
            func lumaAt(_ x: Int, _ y: Int) -> Float {
                let cx = max(0, min(W - 1, x)), cy = max(0, min(H - 1, y))
                let o = (cy * W + cx) * 3
                return 0.299 * Float(framePtr[o]) + 0.587 * Float(framePtr[o + 1]) + 0.114 * Float(framePtr[o + 2])
            }

            @inline(__always)
            func outerRefLuma(_ x: Int, _ yCenter: Int) -> Float {
                (lumaAt(x, yCenter - 2) + lumaAt(x, yCenter) + lumaAt(x, yCenter + 2)) / 3.0
            }

            for (idx, raw) in sortedRaws.enumerated() {
                let bh = max(16.0, Double(raw.h))
                var box = paddedBottomRect(x0: Double(raw.x0), y0: Double(raw.y0), x1: Double(raw.x1), y1: Double(raw.y1), W: W, H: H, uiROI: uiROI)

                // Self-calibrating vertical dark-plate probe
                var hasPlateTop = false
                var plateY0 = raw.y0
                var hasPlateBot = false
                var plateY1 = raw.y1

                let vxLo = max(0, raw.x0), vxHi = min(W, raw.x1)
                let vyLo = max(0, raw.y0), vyHi = min(H, raw.y1)
                if vxHi > vxLo && vyHi > vyLo {
                    var validXs: [Int] = []
                    var pillLs: [Float] = []
                    validXs.reserveCapacity((vxHi - vxLo) / 4 + 1)
                    pillLs.reserveCapacity((vxHi - vxLo) / 4 + 1)
                    let minDarkSamples = max(3, raw.h / 8)
                    var darks: [Float] = []
                    darks.reserveCapacity(raw.h / 2 + 2)

                    for x in stride(from: vxLo, to: vxHi, by: 4) {
                        darks.removeAll(keepingCapacity: true)
                        for y in stride(from: vyLo, to: vyHi, by: 2) {
                            let l = lumaAt(x, y)
                            if l < 115.0 { darks.append(l) }
                        }
                        if darks.count >= minDarkSamples {
                            darks.sort()
                            let pL = darks[darks.count / 2]
                            if pL >= 10.0 {
                                validXs.append(x)
                                pillLs.append(pL)
                            }
                        }
                    }

                    if validXs.count >= 6 {
                        var rels: [Float] = []
                        rels.reserveCapacity(validXs.count)

                        func rowRel(_ y: Int) -> Float {
                            rels.removeAll(keepingCapacity: true)
                            for j in 0..<validXs.count {
                                let l = lumaAt(validXs[j], y)
                                if l < 155.0 {
                                    rels.append(l / pillLs[j])
                                }
                            }
                            guard rels.count >= 6 else { return 1.0 }
                            rels.sort()
                            return rels[rels.count / 2]
                        }

                        let prevFloor = idx > 0 ? (sortedRaws[idx - 1].y1 + 1) : 0
                        let yUpLim = max(prevFloor, raw.y0 - max(30, Int(bh * 0.85)))
                        if raw.y0 >= yUpLim {
                            var upVals: [(Int, Float)] = []
                            upVals.reserveCapacity(raw.y0 - yUpLim + 1)
                            var upClean: Float = 1.0
                            for y in stride(from: raw.y0, through: yUpLim, by: -1) {
                                let r = rowRel(y)
                                upVals.append((y, r))
                                if r > upClean { upClean = r }
                            }
                            if upClean >= 1.32 {
                                let thUp: Float = 1.0 + 0.58 * (upClean - 1.0)
                                var streak = 0
                                for (y, v) in upVals {
                                    if v < thUp {
                                        plateY0 = y
                                        streak = 0
                                    } else {
                                        streak += 1
                                        if streak >= 2 { break }
                                    }
                                }
                                hasPlateTop = true
                            }
                        }

                        let nextCeil = idx + 1 < sortedRaws.count ? (sortedRaws[idx + 1].y0 - 1) : (H - 1)
                        let yDnLim = min(nextCeil, raw.y1 + max(30, Int(bh * 0.85)))
                        let yDnStart = raw.y1 - 1
                        if yDnStart >= 0 && yDnStart <= yDnLim {
                            var dnVals: [(Int, Float)] = []
                            dnVals.reserveCapacity(yDnLim - yDnStart + 1)
                            var dnClean: Float = 1.0
                            for y in yDnStart...yDnLim {
                                let r = rowRel(y)
                                dnVals.append((y, r))
                                if r > dnClean { dnClean = r }
                            }
                            if dnClean >= 1.32 {
                                let thDn: Float = 1.0 + 0.58 * (dnClean - 1.0)
                                var streak = 0
                                for (y, v) in dnVals {
                                    if v < thDn {
                                        plateY1 = y + 1
                                        streak = 0
                                    } else {
                                        streak += 1
                                        if streak >= 2 { break }
                                    }
                                }
                                hasPlateBot = true
                            }
                        }
                    }
                }

                // Horizontal dark-plate probe using clean outer reference row
                let maxLeft = max(0, raw.x0 - max(28, min(52, Int(bh * 1.05))))
                let maxRight = min(W, raw.x1 + max(28, min(52, Int(bh * 1.05))))
                let refRowY = (idx == 0) ? refTopY : refBotY
                let yInA = max(0, raw.y0 + 2), yInB = min(H - 1, raw.y1 - 2)

                if yInB >= yInA {
                    var leftX = box.x0
                    var miss = 0
                    let leftStart = max(0, raw.x0 - 2)
                    if leftStart >= maxLeft {
                        for x in stride(from: leftStart, through: maxLeft, by: -1) {
                            var diffSum: Float = 0, cnt = 0
                            var ratioSum: Float = 0, ratioCnt = 0
                            for y in stride(from: yInA, through: yInB, by: 3) {
                                let l = lumaAt(x, y)
                                if l < 115 {
                                    let refL = outerRefLuma(x, refRowY)
                                    diffSum += (refL - l)
                                    cnt += 1
                                    if refL >= 14.0 {
                                        ratioSum += (l / refL)
                                        ratioCnt += 1
                                    }
                                }
                            }
                            let isPlateCol = (cnt > 0 && (diffSum / Float(cnt)) > 14.0) ||
                                (ratioCnt > 0 && (ratioSum / Float(ratioCnt)) < 0.72)
                            if isPlateCol {
                                leftX = min(leftX, x - 6)
                                miss = 0
                            } else if x < box.x0 {
                                miss += 1
                                if miss >= 4 { break }
                            }
                        }
                    }
                    var rightX = box.x1
                    miss = 0
                    let rightStart = min(W - 1, raw.x1 + 2)
                    if rightStart < maxRight {
                        for x in rightStart..<maxRight {
                            var diffSum: Float = 0, cnt = 0
                            var ratioSum: Float = 0, ratioCnt = 0
                            for y in stride(from: yInA, through: yInB, by: 3) {
                                let l = lumaAt(x, y)
                                if l < 115 {
                                    let refL = outerRefLuma(x, refRowY)
                                    diffSum += (refL - l)
                                    cnt += 1
                                    if refL >= 14.0 {
                                        ratioSum += (l / refL)
                                        ratioCnt += 1
                                    }
                                }
                            }
                            let isPlateCol = (cnt > 0 && (diffSum / Float(cnt)) > 14.0) ||
                                (ratioCnt > 0 && (ratioSum / Float(ratioCnt)) < 0.72)
                            if isPlateCol {
                                rightX = max(rightX, x + 7)
                                miss = 0
                            } else if x >= box.x1 {
                                miss += 1
                                if miss >= 4 { break }
                            }
                        }
                    }
                    box = ROI.clamped(x0: min(box.x0, leftX), y0: box.y0, x1: max(box.x1, rightX), y1: box.y1, width: W, height: H)
                }

                var bestTopEdgeFrac: Float = 0
                var bestBotEdgeFrac: Float = 0
                var darkInFrac: Float = 0
                var darkColFrac: Float = 0
                let rxLo = max(0, raw.x0), rxHi = min(W, raw.x1)
                let ryLo = max(0, raw.y0), ryHi = min(H, raw.y1)
                if rxHi > rxLo {
                    let rwSpan = Float(rxHi - rxLo)
                    let topScanLo = max(4, raw.y0 - 34)
                    let topScanHi = min(H - 4, raw.y0 + 4)
                    if topScanHi >= topScanLo {
                        for y in topScanLo...topScanHi {
                            var darkCnt = 0
                            for x in rxLo..<rxHi {
                                let above = (lumaAt(x, y - 3) + lumaAt(x, y - 2) + lumaAt(x, y - 1)) / 3.0
                                let below = (lumaAt(x, y + 1) + lumaAt(x, y + 2) + lumaAt(x, y + 3)) / 3.0
                                if below < 130.0 && above > 18.0 && (above - below) >= 10.0 && (below / max(Float(1.0), above)) <= 0.82 {
                                    darkCnt += 1
                                }
                            }
                            let frac = Float(darkCnt) / rwSpan
                            if frac > bestTopEdgeFrac { bestTopEdgeFrac = frac }
                        }
                    }
                    let botScanLo = max(4, raw.y1 - 4)
                    let botScanHi = min(H - 4, raw.y1 + 34)
                    if botScanHi >= botScanLo {
                        for y in botScanLo...botScanHi {
                            var darkCnt = 0
                            for x in rxLo..<rxHi {
                                let above = (lumaAt(x, y - 3) + lumaAt(x, y - 2) + lumaAt(x, y - 1)) / 3.0
                                let below = (lumaAt(x, y + 1) + lumaAt(x, y + 2) + lumaAt(x, y + 3)) / 3.0
                                if above < 130.0 && below > 18.0 && (below - above) >= 10.0 && (above / max(Float(1.0), below)) <= 0.82 {
                                    darkCnt += 1
                                }
                            }
                            let frac = Float(darkCnt) / rwSpan
                            if frac > bestBotEdgeFrac { bestBotEdgeFrac = frac }
                        }
                    }
                    if ryHi > ryLo {
                        var nonBrightCnt = 0, darkInCnt = 0, darkCols = 0
                        var colLs: [Float] = []
                        colLs.reserveCapacity(ryHi - ryLo)
                        for x in rxLo..<rxHi {
                            colLs.removeAll(keepingCapacity: true)
                            for y in ryLo..<ryHi {
                                let l = lumaAt(x, y)
                                colLs.append(l)
                                if l <= 165.0 {
                                    nonBrightCnt += 1
                                    if l < 105.0 { darkInCnt += 1 }
                                }
                            }
                            colLs.sort()
                            if !colLs.isEmpty && colLs[colLs.count / 4] < 105.0 {
                                darkCols += 1
                            }
                        }
                        if nonBrightCnt > 0 { darkInFrac = Float(darkInCnt) / Float(nonBrightCnt) }
                        darkColFrac = Float(darkCols) / rwSpan
                    }
                }

                probed.append(ProbedLine(raw: raw, box: box, hasPlateTop: hasPlateTop, plateY0: plateY0,
                                         hasPlateBot: hasPlateBot, plateY1: plateY1,
                                         bestTopEdgeFrac: bestTopEdgeFrac, bestBotEdgeFrac: bestBotEdgeFrac,
                                         darkInFrac: darkInFrac, darkColFrac: darkColFrac))
            }
        }

        // Partition detected lines into backed-plate lines (Branch A) vs bare stroked lines (Branch B)
        var backedIndices: [Int] = []
        var bareIndices: [Int] = []
        for idx in 0..<probed.count {
            let p = probed[idx]
            let isDarkPill = (p.hasPlateTop && p.hasPlateBot) && (
                (min(p.bestTopEdgeFrac, p.bestBotEdgeFrac) >= 0.50 && p.darkInFrac >= 0.86) ||
                (max(p.bestTopEdgeFrac, p.bestBotEdgeFrac) >= 0.66 && p.darkInFrac >= 0.90 && p.darkColFrac >= 0.92)
            )
            if isDarkPill {
                backedIndices.append(idx)
            } else {
                bareIndices.append(idx)
            }
        }

        // Branch A: Backed-plate stepped/rounded-rect path (preserves V0.8.4 behavior verbatim)
        var backedRawLines: [ROI] = []
        if !backedIndices.isEmpty {
            let bProbed = backedIndices.map { probed[$0] }
            backedRawLines = bProbed.map(\.raw)
            var cleanGapAfter = [Bool](repeating: false, count: bProbed.count)
            if bProbed.count >= 2 {
                for idx in 0..<(bProbed.count - 1) {
                    let gap = bProbed[idx + 1].plateY0 - bProbed[idx].plateY1
                    if bProbed[idx].hasPlateBot && bProbed[idx + 1].hasPlateTop && gap >= 8 {
                        cleanGapAfter[idx] = true
                    }
                }
            }

            var lineBoxes: [ROI] = []
            lineBoxes.reserveCapacity(bProbed.count)
            for idx in 0..<bProbed.count {
                var ry0 = bProbed[idx].box.y0
                var ry1 = bProbed[idx].box.y1
                if idx > 0 && cleanGapAfter[idx - 1] {
                    ry0 = bProbed[idx].plateY0 - 2
                } else if bProbed[idx].hasPlateTop {
                    ry0 = min(ry0, bProbed[idx].plateY0 - 6)
                }
                if cleanGapAfter[idx] {
                    let gap = bProbed[idx + 1].plateY0 - bProbed[idx].plateY1
                    ry1 = bProbed[idx].plateY1 + (gap >= 9 ? 3 : 2)
                } else if bProbed[idx].hasPlateBot {
                    ry1 = max(ry1, bProbed[idx].plateY1 + 6)
                }
                if let ui = uiROI, !ui.isEmpty && bProbed[idx].box.x1 > ui.x0 && bProbed[idx].box.x0 < ui.x1 {
                    if ry0 < ui.y1 + 4 && ry1 > ui.y1 {
                        ry0 = max(ry0, ui.y1 + 4)
                    }
                }
                let finalBox = ROI.clamped(x0: bProbed[idx].box.x0, y0: ry0, x1: bProbed[idx].box.x1, y1: ry1, width: W, height: H)
                lineBoxes.append(finalBox)
            }

            for box in lineBoxes where !box.isEmpty {
                rasterizeRoundedRectMask(roi: box, W: W, H: H, radius: min(6, box.h / 5), into: dst)
            }
            if lineBoxes.count >= 2 {
                for idx in 0..<(lineBoxes.count - 1) where !cleanGapAfter[idx] {
                    let a = lineBoxes[idx], b = lineBoxes[idx + 1]
                    let gap = b.y0 - a.y1
                    let maxH = max(a.h, b.h)
                    if gap > 0 && gap <= max(26, Int(Double(maxH) * 0.90)) {
                        let bx0 = max(a.x0, b.x0)
                        let bx1 = min(a.x1, b.x1)
                        if bx1 > bx0 {
                            let bridge = ROI.clamped(x0: bx0, y0: a.y1, x1: bx1, y1: b.y0, width: W, height: H)
                            rasterizeRoundedRectMask(roi: bridge, W: W, H: H, radius: 0, into: dst)
                        }
                    }
                }
            }
        }

        // Branch B: Bare floating stroked text -> extract tight per-frame glyph+outline mask (never paddedBottomRect!)
        let curShotID: Int = {
            let gf = min(max(0, windowGlobalStart + i), max(0, shotIDs.count - 1))
            return shotIDs.isEmpty ? 0 : shotIDs[gf]
        }()
        for idx in bareIndices {
            let raw = probed[idx].raw
            var searchY0 = raw.y0 - 10
            if raw.y0 < Int(0.67 * Double(H)),
               let ui = uiROI, !ui.isEmpty && raw.x1 + 12 > ui.x0 && raw.x0 - 12 < ui.x1 && searchY0 < ui.y1 + 4 && raw.y1 > ui.y1 {
                searchY0 = max(searchY0, ui.y1 + 4)
            }
            let searchROI = ROI.clamped(x0: raw.x0 - 12, y0: searchY0, x1: raw.x1 + 12, y1: raw.y1 + 10, width: W, height: H)
            let sw = searchROI.w, sh = searchROI.h
            guard sw >= 8, sh >= 8 else { continue }
            let count = sw * sh

            let tbLocal = ROI.clamped(x0: raw.x0 - searchROI.x0, y0: max(0, raw.y0 - searchROI.y0),
                                      x1: raw.x1 - searchROI.x0, y1: raw.y1 - searchROI.y0,
                                      width: sw, height: sh)
            guard !tbLocal.isEmpty else { continue }

            let curPatch = store.readRGBPatch(frame: i, roi: searchROI)
            guard curPatch.count == count * 3 else { continue }

            // Collect matching same-shot neighboring frames (verified visually consistent inside tbLocal)
            var matchFrames: [Int] = [i]
            let tbPatchCur = store.readRGBPatch(frame: i, roi: raw)
            for cand in max(0, i - 4)...min(N - 1, i + 4) where cand != i {
                let cgf = windowGlobalStart + cand
                guard cgf >= 0 && cgf < shotIDs.count && cgf < globalBottomRawLines.count else { continue }
                guard shotIDs[cgf] == curShotID else { continue }
                let hasMatch = globalBottomRawLines[cgf].contains { other in
                    let ix0 = max(raw.x0, other.x0), iy0 = max(raw.y0, other.y0)
                    let ix1 = min(raw.x1, other.x1), iy1 = min(raw.y1, other.y1)
                    guard ix1 > ix0 && iy1 > iy0 else { return false }
                    let inter = Double((ix1 - ix0) * (iy1 - iy0))
                    let union = Double(raw.w * raw.h + other.w * other.h) - inter
                    return union > 0 && (inter / union) >= 0.55
                }
                guard hasMatch else { continue }
                let tbPatchCand = store.readRGBPatch(frame: cand, roi: raw)
                guard tbPatchCand.count == tbPatchCur.count && !tbPatchCur.isEmpty else { continue }
                var madSum = 0
                let strideP = max(1, tbPatchCur.count / 900) * 3
                var pCnt = 0
                var idxP = 0
                while idxP + 2 < tbPatchCur.count {
                    madSum += abs(Int(tbPatchCur[idxP]) - Int(tbPatchCand[idxP]))
                        + abs(Int(tbPatchCur[idxP + 1]) - Int(tbPatchCand[idxP + 1]))
                        + abs(Int(tbPatchCur[idxP + 2]) - Int(tbPatchCand[idxP + 2]))
                    pCnt += 3
                    idxP += strideP
                }
                if pCnt > 0 && Double(madSum) / Double(pCnt) < 18.0 {
                    matchFrames.append(cand)
                }
            }

            let (medRGB, stdMapOpt): ([Float], [Float]?) = matchFrames.count >= 3
                ? {
                    let (m, s) = store.patchMedianAndStd(frames: matchFrames, roi: searchROI)
                    return (m, s)
                }()
                : (curPatch.map { Float($0) }, nil)

            var useStasis = false
            if let stdMap = stdMapOpt, medRGB.count == count * 3, stdMap.count == count {
                var staticBrightCnt = 0
                for y in tbLocal.y0..<tbLocal.y1 {
                    let row = y * sw
                    for x in tbLocal.x0..<tbLocal.x1 {
                        let p = row + x
                        let o = p * 3
                        let mGray = 0.299 * medRGB[o] + 0.587 * medRGB[o + 1] + 0.114 * medRGB[o + 2]
                        if mGray > 195.0 && stdMap[p] < 18.0 {
                            staticBrightCnt += 1
                        }
                    }
                }
                useStasis = (staticBrightCnt >= 120)
            }

            var gray = [Float](repeating: 0, count: count)
            var sat = [UInt8](repeating: 0, count: count)
            var val = [UInt8](repeating: 0, count: count)
            for p in 0..<count {
                let o = p * 3
                let r = min(255, max(0, Int(curPatch[o])))
                let g = min(255, max(0, Int(curPatch[o + 1])))
                let b = min(255, max(0, Int(curPatch[o + 2])))
                gray[p] = 0.299 * Float(r) + 0.587 * Float(g) + 0.114 * Float(b)
                let mx = max(r, max(g, b)), mn = min(r, min(g, b))
                val[p] = UInt8(mx)
                sat[p] = mx > 0 ? UInt8((255 * (mx - mn)) / mx) : 0
            }
            let grad = sobelMagnitude(gray, w: sw, h: sh)

            let tbPx0 = max(0, tbLocal.x0 - 2), tbPx1 = min(sw, tbLocal.x1 + 2)
            let tbPy0 = max(0, tbLocal.y0 - 2), tbPy1 = min(sh, tbLocal.y1 + 2)
            var inTb = [Bool](repeating: false, count: count)
            for y in tbPy0..<tbPy1 {
                let row = y * sw
                for x in tbPx0..<tbPx1 { inTb[row + x] = true }
            }

            // Detect white-dominant subtitles so saturated background props (green lids, yellow/blue graphics) are never masked.
            var staticWhiteCnt = 0
            var staticColorCnt = 0
            for p in 0..<count where inTb[p] {
                let passSt = !useStasis || (stdMapOpt?[p] ?? 0) < 26.0
                if passSt {
                    if gray[p] > 198.0 && sat[p] < 65 { staticWhiteCnt += 1 }
                    else if sat[p] > 110 && val[p] > 170 { staticColorCnt += 1 }
                }
            }
            let allowColorBright = !(staticWhiteCnt >= 120 && staticWhiteCnt >= staticColorCnt * 2)

            var pureWhite = [Bool](repeating: false, count: count)
            var brightCand = [Bool](repeating: false, count: count)
            var edgeOrDark = [Bool](repeating: false, count: count)
            var anyBrightInTb = [Bool](repeating: false, count: count)
            for p in 0..<count {
                let isPW = gray[p] > 224.0 && sat[p] < 48
                pureWhite[p] = isPW
                let rawBright = (gray[p] > 198.0 && sat[p] < 65) || (allowColorBright && sat[p] > 110 && val[p] > 170)
                let passStasis = !useStasis || (stdMapOpt?[p] ?? 0) < 26.0
                let bc = rawBright && passStasis
                brightCand[p] = bc
                if grad[p] > 38.0 || gray[p] < 88.0 { edgeOrDark[p] = true }
                if inTb[p] && bc { anyBrightInTb[p] = true }
            }

            // Morphological opening k=15 strips solid white cups/coats while keeping bold stroke intersections intact.
            let thick = dilateBox(erodeBox(brightCand, w: sw, h: sh, k: 15), w: sw, h: sh, k: 15)
            let nearEdge = dilateBox(edgeOrDark, w: sw, h: sh, k: 13)
            var brightCore = [Bool](repeating: false, count: count)
            for p in 0..<count where inTb[p] {
                if brightCand[p] && !thick[p] && nearEdge[p] { brightCore[p] = true }
            }

            // White-cup black-outline seed reclaims white strokes sitting directly on off-white/white objects without leaking onto moving rims.
            let nearAnyBright = dilateBox(anyBrightInTb, w: sw, h: sh, k: 7)
            var darkOutlineSeed = [Bool](repeating: false, count: count)
            for p in 0..<count where inTb[p] && nearAnyBright[p] {
                let passSeedStasis = !useStasis || (stdMapOpt?[p] ?? 0) < 26.0
                if gray[p] < 78.0 && grad[p] > 32.0 && passSeedStasis { darkOutlineSeed[p] = true }
            }
            let nearDarkSeed = dilateBox(darkOutlineSeed, w: sw, h: sh, k: 7)
            var coreAll = [Bool](repeating: false, count: count)
            for p in 0..<count where inTb[p] {
                let reclaimed = nearDarkSeed[p] && brightCand[p] && (pureWhite[p] || !thick[p])
                if brightCore[p] || reclaimed || darkOutlineSeed[p] { coreAll[p] = true }
            }

            let nearCore = dilateBox(coreAll, w: sw, h: sh, k: 5)
            var strokeComb = [Bool](repeating: false, count: count)
            var rawCoreArea = 0
            for y in tbPy0..<tbPy1 {
                let row = y * sw
                for x in tbPx0..<tbPx1 {
                    let p = row + x
                    let passOutStasis = !useStasis || (stdMapOpt?[p] ?? 0) < 28.0
                    let darkOut = nearCore[p] && (gray[p] < 95.0 || grad[p] > 36.0) && passOutStasis
                    if coreAll[p] || darkOut {
                        strokeComb[p] = true
                        if x >= tbLocal.x0 && x < tbLocal.x1 && y >= tbLocal.y0 && y < tbLocal.y1 {
                            rawCoreArea += 1
                        }
                    }
                }
            }

            let tightMask: [Bool]
            let tbArea = max(1, tbLocal.w * tbLocal.h)
            if Double(rawCoreArea) / Double(tbArea) >= 0.04 {
                let closed = morphCloseBox(strokeComb, w: sw, h: sh, k: 3)
                let strokeCC = connectedComponents(mask: closed, w: sw, h: sh)
                var cleaned = [Bool](repeating: false, count: count)
                for p in 0..<count {
                    let lb = Int(strokeCC.labels[p])
                    if lb > 0 && strokeCC.stats[lb].area >= 12 {
                        cleaned[p] = true
                    }
                }
                tightMask = dilateBox(cleaned, w: sw, h: sh, k: 3)
            } else {
                let boxFill = detectBoxMask(medRGB: medRGB, stdMap: stdMapOpt, otherMedRGB: nil,
                                            w: sw, h: sh, textBox: tbLocal, dilatePx: 3, tightGlyphBounds: true)
                tightMask = dilateBox(boxFill, w: sw, h: sh, k: 3)
            }

            masks.orPatch(frame: i, roi: searchROI, mask: tightMask)
            thinStrokeMasks.orPatch(frame: i, roi: searchROI, mask: tightMask)
            _ = thinDst
        }

        return backedRawLines
    }

    private static func isScreenLockedTopBox(store: MappedFrameStore,
                                             topRawBox: ROI,
                                             activeLocalFrames: [Int],
                                             shotIDs: [Int],
                                             windowGlobalStart: Int) -> Bool {
        guard activeLocalFrames.count >= 4, topRawBox.w >= 12, topRawBox.h >= 10 else { return true }
        let rw = topRawBox.w, rh = topRawBox.h
        let count = rw * rh

        let midFrame = activeLocalFrames[activeLocalFrames.count / 2]
        let firstFrame = activeLocalFrames.first!
        let lastFrame = activeLocalFrames.last!
        guard windowGlobalStart + firstFrame >= 0,
              windowGlobalStart + lastFrame < shotIDs.count,
              shotIDs[windowGlobalStart + firstFrame] == shotIDs[windowGlobalStart + lastFrame] else {
            return true
        }

        func patchGray(_ f: Int) -> [Float]? {
            let p = store.readRGBPatch(frame: f, roi: topRawBox)
            guard p.count == count * 3 else { return nil }
            var g = [Float](repeating: 0, count: count)
            for k in 0..<count {
                let o = k * 3
                g[k] = 0.299 * Float(p[o]) + 0.587 * Float(p[o + 1]) + 0.114 * Float(p[o + 2])
            }
            return g
        }
        let q1Idx = min(activeLocalFrames.count - 1, activeLocalFrames.count / 4)
        let q3Idx = min(activeLocalFrames.count - 1, max(0, (activeLocalFrames.count * 3) / 4))
        guard let gMid = patchGray(midFrame),
              let gA = patchGray(activeLocalFrames[q1Idx]),
              let gB = patchGray(activeLocalFrames[q3Idx]) else {
            return true
        }

        var edgePts: [(p: Int, ux: Float, uy: Float)] = []
        edgePts.reserveCapacity(count / 4)
        for y in 1..<(rh - 1) {
            let row = y * rw
            for x in 1..<(rw - 1) {
                let p = row + x
                let gx = gMid[p + 1] - gMid[p - 1]
                let gy = gMid[p + rw] - gMid[p - rw]
                let mag = hypot(gx, gy)
                if mag > 18.0 {
                    edgePts.append((p, gx / mag, gy / mag))
                }
            }
        }
        guard edgePts.count >= 20 else { return true }

        func edgeProj(_ g: [Float]) -> Float {
            var sum: Float = 0
            for pt in edgePts {
                let gx = g[pt.p + 1] - g[pt.p - 1]
                let gy = g[pt.p + rw] - g[pt.p - rw]
                let mag = max(Float(12.0), hypot(gx, gy))
                sum += (gx * pt.ux + gy * pt.uy) / mag
            }
            return sum / Float(edgePts.count)
        }
        let pA = edgeProj(gA), pB = edgeProj(gB)
        return max(pA, pB) >= 0.34
    }

    // MARK: - Windowed V9 Pipeline

    private static func processWindow(store: MappedFrameStore,
                                      encodeRange: Range<Int>,
                                      windowGlobalStart: Int,
                                      globalPlan: GlobalSubtitlePlan,
                                      options: AutoOptions,
                                      temporalState: TemporalRestoreState,
                                      migan: MiganCoreMLEngine,
                                      writer: AVAssetWriter,
                                      writerInput: AVAssetWriterInput,
                                      adaptor: AVAssetWriterInputPixelBufferAdaptor,
                                      baseProgress: Double, progressSpan: Double,
                                      reporter: MonotonicProgress) async throws {
        let N = store.frameCount
        let W = store.width
        let H = store.height

        let masks = try WindowMasks(count: N, width: W, height: H)
        defer { masks.release() }
        let thinStrokeMasks = try WindowMasks(count: N, width: W, height: H)
        defer { thinStrokeMasks.release() }

        // Pre-verify screen-locked top titles per contiguous segment so printed bag/wall text is never erased
        struct TopWinPair { let padded: ROI; let rawBox: ROI }
        var verifiedTopPairsPerLocalFrame = [[TopWinPair]](repeating: [], count: N)
        if options.removeTopTitles {
            struct TopWinKey: Hashable { let bx0: Int; let by0: Int; let bx1: Int; let by1: Int; let shot: Int }
            struct TopWinGroup { let padded: ROI; let rawBox: ROI; var frames: [Int] }
            var groups: [TopWinKey: TopWinGroup] = [:]
            for i in 0..<N {
                let gf = min(max(0, windowGlobalStart + i), max(0, globalPlan.totalFrames - 1))
                guard gf < globalPlan.totalFrames else { continue }
                let s = globalPlan.shotIDs[gf]
                let boxes = globalPlan.topBoxesPerFrame[gf]
                let raws = globalPlan.topRawBoxesPerFrame[gf]
                for idx in 0..<boxes.count {
                    let b = boxes[idx]
                    let rb = idx < raws.count ? raws[idx] : b
                    let key = TopWinKey(bx0: b.x0, by0: b.y0, bx1: b.x1, by1: b.y1, shot: s)
                    if var existing = groups[key] {
                        existing.frames.append(i)
                        groups[key] = existing
                    } else {
                        groups[key] = TopWinGroup(padded: b, rawBox: rb, frames: [i])
                    }
                }
            }
            for (_, grp) in groups {
                if isScreenLockedTopBox(store: store, topRawBox: grp.rawBox, activeLocalFrames: grp.frames,
                                        shotIDs: globalPlan.shotIDs, windowGlobalStart: windowGlobalStart) {
                    for f in grp.frames {
                        verifiedTopPairsPerLocalFrame[f].append(TopWinPair(padded: grp.padded, rawBox: grp.rawBox))
                    }
                }
            }
        }

        // 1. Rasterize bottom & mid subtitles (Branch A plate vs Branch B tight stroke) and compact top-title masks
        var backedCaptionLinesPerLocalFrame = [[ROI]](repeating: [], count: N)
        for i in 0..<N {
            let gf = min(max(0, windowGlobalStart + i), max(0, globalPlan.totalFrames - 1))
            if gf < globalPlan.totalFrames {
                let uiROI = options.protectMidScreenUI ? globalPlan.protectedUIRects[gf] : nil
                if options.removeBottomSubtitles {
                    let backed = rasterizeBottomSteppedMasks(
                        store: store, localFrame: i,
                        rawLines: globalPlan.bottomRawLinesPerFrame[gf],
                        uiROI: uiROI, masks: masks, thinStrokeMasks: thinStrokeMasks,
                        shotIDs: globalPlan.shotIDs,
                        windowGlobalStart: windowGlobalStart,
                        globalBottomRawLines: globalPlan.bottomRawLinesPerFrame
                    )
                    backedCaptionLinesPerLocalFrame[i].append(contentsOf: backed)
                }
                if options.removeMidSubtitles && !globalPlan.midRawLinesPerFrame[gf].isEmpty {
                    let midBacked = rasterizeBottomSteppedMasks(
                        store: store, localFrame: i,
                        rawLines: globalPlan.midRawLinesPerFrame[gf],
                        uiROI: uiROI, masks: masks, thinStrokeMasks: thinStrokeMasks,
                        shotIDs: globalPlan.shotIDs,
                        windowGlobalStart: windowGlobalStart,
                        globalBottomRawLines: globalPlan.midRawLinesPerFrame
                    )
                    backedCaptionLinesPerLocalFrame[i].append(contentsOf: midBacked)
                }
                if options.removeTopTitles {
                    for topPair in verifiedTopPairsPerLocalFrame[i] {
                        rasterizeCompactTopTitleMask(
                            store: store, localFrame: i,
                            topBox: topPair.padded, rawBox: topPair.rawBox,
                            uiROI: uiROI, masks: masks, thinStrokeMasks: thinStrokeMasks
                        )
                    }
                }
            }
        }

        // 2. Watermark-only pass (moving watermarks & jumping corner IDs), completely decoupled from UI cards & titles
        if options.removeWatermarks {
            var wmDets: [OCRDet] = []
            var sampleSet = Set<Int>()
            for i in 0..<N {
                let gf = windowGlobalStart + i
                if gf >= 0 && gf < globalPlan.totalFrames {
                    for var d in globalPlan.watermarkDetsPerFrame[gf] {
                        d.frame = i
                        wmDets.append(d)
                        sampleSet.insert(i)
                    }
                }
            }
            if !wmDets.isEmpty {
                let sampleIndices = sampleSet.isEmpty ? [0] : sampleSet.sorted()
                let (movingTracks, jumpingTracks, staticRegions) = classifyTracks(dets: wmDets, nFrames: N, W: W, H: H)
                var excludeBoxes: [ROI] = staticRegions.map { r in
                    ROI.clamped(x0: Int(r.x0) - 24, y0: Int(r.y0) - 24,
                                x1: Int(r.x1) + 24, y1: Int(r.y1) + 24, width: W, height: H)
                }.filter { !$0.isEmpty }
                for jt in jumpingTracks {
                    let states = clusterJumpingStates(items: jt.items, W: W, H: H)
                    for st in states {
                        let bx0 = st.items.map(\.x0).min() ?? 0, by0 = st.items.map(\.y0).min() ?? 0
                        let bx1 = st.items.map(\.x1).max() ?? 0, by1 = st.items.map(\.y1).max() ?? 0
                        let bh = max(24.0, by1 - by0)
                        let ex = ROI.clamped(x0: Int(bx0 - bh * 2.6 - 16), y0: Int(by0 - bh * 2.4 - 16),
                                             x1: Int(bx1 + bh * 0.8 + 16), y1: Int(by1 + bh * 0.8 + 16), width: W, height: H)
                        if !ex.isEmpty { excludeBoxes.append(ex) }
                    }
                }
                var camMotion: ([Mat3], [Int])?
                if !movingTracks.isEmpty {
                    var movingBoxesPerFrame = [[ROI]](repeating: [], count: N)
                    for mt in movingTracks {
                        let traj = computeMovingTrajectory(items: mt.items, nFrames: N, W: W, H: H)
                        let mtw = min(W, traj.tw + 8), mth = min(H, traj.th + 6)
                        for t in 0..<N where t < traj.cx.count {
                            let roi = ROI.clamped(x0: Int(traj.cx[t] - Double(mtw) * 0.5),
                                                  y0: Int(traj.cy[t] - Double(mth) * 0.5),
                                                  x1: Int(traj.cx[t] + Double(mtw) * 0.5),
                                                  y1: Int(traj.cy[t] + Double(mth) * 0.5), width: W, height: H)
                            if !roi.isEmpty { movingBoxesPerFrame[t].append(roi) }
                        }
                    }
                    let cm = try computeCameraHomographies(store: store, excludeBoxes: excludeBoxes, movingBoxesPerFrame: movingBoxesPerFrame)
                    camMotion = cm
                    for mt in movingTracks {
                        try Task.checkCancellation()
                        if isSceneAnchoredTrack(items: mt.items, camMotion: cm) { continue }
                        try buildMovingWatermarkMasks(store: store, track: mt, camMotion: cm, masks: masks)
                    }
                }
                for jt in jumpingTracks {
                    try Task.checkCancellation()
                    try buildJumpingCornerMasks(store: store, track: jt, masks: masks)
                }
                if !staticRegions.isEmpty {
                    let hasSceneCameraMotion = camMotion.map { totalCameraDisplacement($0.0, W: W, H: H) > 12.0 }
                        ?? estimateGlobalMotionExceeds(store: store, excludeBoxes: excludeBoxes, threshold: 12.0)
                    try buildStaticStrokeMasks(store: store, staticRegions: staticRegions,
                                               sampleIndices: sampleIndices,
                                               hasCameraMotion: hasSceneCameraMotion, masks: masks)
                }
            }
        }

        // Enforce strict middle-screen UI card protection over non-persistent mask layers
        if options.protectMidScreenUI {
            let bottomSubYMin = Int(0.67 * Double(H))
            for i in 0..<N {
                let gf = windowGlobalStart + i
                if gf >= 0 && gf < globalPlan.totalFrames, let ui = globalPlan.protectedUIRects[gf], !ui.isEmpty {
                    let ptr = masks.framePtr(i)
                    let thinPtr = thinStrokeMasks.framePtr(i)
                    for y in ui.y0..<ui.y1 {
                        let row = y * W
                        for x in ui.x0..<ui.x1 {
                            if y < bottomSubYMin || thinPtr[row + x] == 0 {
                                ptr[row + x] = 0
                                thinPtr[row + x] = 0
                            }
                        }
                    }
                }
            }
        }

        // 2B. Rasterize Persistent Static Overlays per active frame AFTER protectedUIRects (zero-flicker + Shot-outro safe)
        if options.removeWatermarks && !globalPlan.persistentOverlays.isEmpty {
            for overlay in globalPlan.persistentOverlays where !overlay.templatePts.isEmpty {
                try Task.checkCancellation()
                var act = [Bool](repeating: false, count: N)
                for i in 0..<N {
                    store.withFrameBytes(i) { ptr in
                        @inline(__always)
                        func gAt(_ x: Int, _ y: Int) -> Float {
                            let o = (y * W + x) * 3
                            return 0.299 * Float(ptr[o]) + 0.587 * Float(ptr[o + 1]) + 0.114 * Float(ptr[o + 2])
                        }
                        var projSum: Float = 0
                        for pt in overlay.templatePts {
                            let cx = max(1, min(W - 2, pt.x))
                            let cy = max(1, min(H - 2, pt.y))
                            let gx = gAt(cx + 1, cy) - gAt(cx - 1, cy)
                            let gy = gAt(cx, cy + 1) - gAt(cx, cy - 1)
                            let mag = max(Float(12.0), hypot(gx, gy))
                            projSum += (gx * pt.ux + gy * pt.uy) / mag
                        }
                        act[i] = (projSum / Float(overlay.templatePts.count)) > 0.36
                    }
                }
                if N >= 3 {
                    var bridged = act
                    for i in 1..<(N - 1) where act[i - 1] && act[i + 1] {
                        bridged[i] = true
                    }
                    act = bridged
                }
                for i in 0..<N where act[i] {
                    masks.orPatch(frame: i, roi: overlay.roi, mask: overlay.tightMask)
                    thinStrokeMasks.orPatch(frame: i, roi: overlay.roi, mask: overlay.tightMask)
                }
            }
        }

        try Task.checkCancellation()
        reporter.report(baseProgress + 0.12 * progressSpan, "正在恢复真实背景与修补画面…")
        try await restoreHybridAndEncode(
            store: store, encodeRange: encodeRange, windowGlobalStart: windowGlobalStart,
            globalPlan: globalPlan, options: options, temporalState: temporalState,
            masks: masks, thinStrokeMasks: thinStrokeMasks,
            backedBottomLinesPerLocalFrame: backedCaptionLinesPerLocalFrame,
            migan: migan,
            writer: writer, writerInput: writerInput, adaptor: adaptor,
            baseProgress: baseProgress + 0.12 * progressSpan,
            progressSpan: progressSpan * 0.88, reporter: reporter
        )
    }

    /// Segments compact stroke + nearby dark drop-shadow pixels inside a top title ROI, gating out frames
    /// without visible glyph strokes (`coreFrac < 0.015`) so transition/fade frames leave zero artifacts.
    private static func rasterizeCompactTopTitleMask(
        store: MappedFrameStore,
        localFrame i: Int,
        topBox: ROI,
        rawBox: ROI,
        uiROI: ROI?,
        masks: WindowMasks,
        thinStrokeMasks: WindowMasks
    ) {
        let W = store.width, H = store.height
        var effTopBox = topBox
        var uiYLimit = H
        if let ui = uiROI, !ui.isEmpty && roisOverlap(topBox, ui, pad: 4) && topBox.y0 < ui.y0 {
            uiYLimit = max(0, ui.y0 - 6)
            effTopBox = ROI.clamped(x0: topBox.x0, y0: topBox.y0, x1: topBox.x1, y1: min(topBox.y1, uiYLimit), width: W, height: H)
        }
        guard !effTopBox.isEmpty, !rawBox.isEmpty else { return }

        let searchROI = ROI.clamped(
            x0: min(effTopBox.x0, rawBox.x0) - 18,
            y0: min(effTopBox.y0, rawBox.y0) - 14,
            x1: max(effTopBox.x1, rawBox.x1) + 18,
            y1: min(uiYLimit, max(effTopBox.y1, rawBox.y1) + 14),
            width: W, height: H
        )
        let sw = searchROI.w, sh = searchROI.h
        guard sw >= 8, sh >= 8 else { return }
        let patch = store.readRGBPatch(frame: i, roi: searchROI)
        let count = sw * sh
        guard patch.count == count * 3 else { return }

        var gray = [Float](repeating: 0, count: count)
        for p in 0..<count {
            let o = p * 3
            gray[p] = 0.299 * Float(patch[o]) + 0.587 * Float(patch[o + 1]) + 0.114 * Float(patch[o + 2])
        }

        let rbX0 = max(0, rawBox.x0 - searchROI.x0), rbX1 = min(sw, rawBox.x1 - searchROI.x0)
        let rbY0 = max(0, rawBox.y0 - searchROI.y0), rbY1 = min(sh, rawBox.y1 - searchROI.y0)
        let topPadX0 = max(0, effTopBox.x0 - searchROI.x0), topPadX1 = min(sw, effTopBox.x1 - searchROI.x0)
        let topPadY0 = max(0, effTopBox.y0 - searchROI.y0), topPadY1 = min(sh, effTopBox.y1 - searchROI.y0)
        guard rbX1 > rbX0 && rbY1 > rbY0 && topPadX1 > topPadX0 && topPadY1 > topPadY0 else { return }

        var globalBgL: [Float] = []
        globalBgL.reserveCapacity(sw * 8)
        for wy in 0..<sh where (wy <= max(0, rbY0 - 4) || wy >= min(sh - 1, rbY1 + 4)) {
            let gy = searchROI.y0 + wy
            if let ui = uiROI, !ui.isEmpty && gy >= ui.y0 - 4 { continue }
            for wx in 0..<sw where (wx < rbX0 - 4 || wx >= rbX1 + 4 || wy <= rbY0 - 4 || wy >= rbY1 + 4) {
                let l = gray[wy * sw + wx]
                if l >= 38.0 { globalBgL.append(l) }
            }
        }
        globalBgL.sort()
        let fallbackBgL: Float = globalBgL.isEmpty ? 130.0 : globalBgL[globalBgL.count / 2]

        var topColBgR = [Float](repeating: fallbackBgL, count: sw)
        var topColBgG = [Float](repeating: fallbackBgL, count: sw)
        var topColBgB = [Float](repeating: fallbackBgL, count: sw)
        var topColBgL = [Float](repeating: fallbackBgL, count: sw)
        var hasTopCol = [Bool](repeating: false, count: sw)

        var botColBgR = [Float](repeating: fallbackBgL, count: sw)
        var botColBgG = [Float](repeating: fallbackBgL, count: sw)
        var botColBgB = [Float](repeating: fallbackBgL, count: sw)
        var botColBgL = [Float](repeating: fallbackBgL, count: sw)
        var hasBotCol = [Bool](repeating: false, count: sw)

        var sR = [Float](), sG = [Float](), sB = [Float](), sL = [Float]()
        let topStrip = max(0, rbY0 - 12)..<max(0, rbY0 - 2)
        let botStrip = min(sh, rbY1 + 4)..<min(sh, rbY1 + 14)
        for wx in 0..<sw {
            sR.removeAll(keepingCapacity: true); sG.removeAll(keepingCapacity: true)
            sB.removeAll(keepingCapacity: true); sL.removeAll(keepingCapacity: true)
            for wy in topStrip {
                let gy = searchROI.y0 + wy
                if let ui = uiROI, !ui.isEmpty && gy >= ui.y0 - 4 { continue }
                let p = wy * sw + wx
                let o = p * 3
                if gray[p] >= 38.0 {
                    sR.append(Float(patch[o])); sG.append(Float(patch[o + 1]))
                    sB.append(Float(patch[o + 2])); sL.append(gray[p])
                }
            }
            if !sL.isEmpty {
                sR.sort(); sG.sort(); sB.sort(); sL.sort()
                let mid = sL.count / 2
                topColBgR[wx] = sR[mid]; topColBgG[wx] = sG[mid]; topColBgB[wx] = sB[mid]; topColBgL[wx] = sL[mid]
                hasTopCol[wx] = true
            }

            sR.removeAll(keepingCapacity: true); sG.removeAll(keepingCapacity: true)
            sB.removeAll(keepingCapacity: true); sL.removeAll(keepingCapacity: true)
            for wy in botStrip {
                let gy = searchROI.y0 + wy
                if let ui = uiROI, !ui.isEmpty && gy >= ui.y0 - 4 { continue }
                let p = wy * sw + wx
                let o = p * 3
                if gray[p] >= 38.0 {
                    sR.append(Float(patch[o])); sG.append(Float(patch[o + 1]))
                    sB.append(Float(patch[o + 2])); sL.append(gray[p])
                }
            }
            if !sL.isEmpty {
                sR.sort(); sG.sort(); sB.sort(); sL.sort()
                let mid = sL.count / 2
                botColBgR[wx] = sR[mid]; botColBgG[wx] = sG[mid]; botColBgB[wx] = sB[mid]; botColBgL[wx] = sL[mid]
                hasBotCol[wx] = true
            }
        }

        let coreX0 = max(topPadX0, rbX0 - 8), coreX1 = min(topPadX1, rbX1 + 8)
        let coreY0 = max(topPadY0, rbY0 - 8), coreY1 = min(topPadY1, rbY1 + 8)
        var rawCore = [Bool](repeating: false, count: count)
        for wy in coreY0..<coreY1 {
            let row = wy * sw
            let yUp = max(0, wy - 1), yDn = min(sh - 1, wy + 1)
            for wx in coreX0..<coreX1 {
                let p = row + wx
                let o = p * 3
                let pr = Float(patch[o]), pg = Float(patch[o + 1]), pb = Float(patch[o + 2])
                let pl = gray[p]
                let minLDiff: Float
                let minCDiff: Float
                if hasTopCol[wx] && hasBotCol[wx] {
                    let lt = abs(pl - topColBgL[wx]), lb = abs(pl - botColBgL[wx])
                    let ct = abs(pr - topColBgR[wx]) + abs(pg - topColBgG[wx]) + abs(pb - topColBgB[wx])
                    let cb = abs(pr - botColBgR[wx]) + abs(pg - botColBgG[wx]) + abs(pb - botColBgB[wx])
                    minLDiff = min(lt, lb)
                    minCDiff = min(ct, cb)
                } else if hasTopCol[wx] {
                    minLDiff = abs(pl - topColBgL[wx])
                    minCDiff = abs(pr - topColBgR[wx]) + abs(pg - topColBgG[wx]) + abs(pb - topColBgB[wx])
                } else if hasBotCol[wx] {
                    minLDiff = abs(pl - botColBgL[wx])
                    minCDiff = abs(pr - botColBgR[wx]) + abs(pg - botColBgG[wx]) + abs(pb - botColBgB[wx])
                } else {
                    minLDiff = abs(pl - fallbackBgL)
                    minCDiff = 0.0
                }
                let absGy = abs(gray[yDn * sw + wx] - gray[yUp * sw + wx])
                if minLDiff >= 20.0 || minCDiff >= 52.0 || (absGy >= 26.0 && minLDiff >= 10.0) {
                    rawCore[p] = true
                }
            }
        }

        let cc = connectedComponents(mask: rawCore, w: sw, h: sh)
        var cleanCore = [Bool](repeating: false, count: count)
        var coreInRawCount = 0
        for wy in coreY0..<coreY1 {
            let row = wy * sw
            for wx in coreX0..<coreX1 {
                let p = row + wx
                let lb = Int(cc.labels[p])
                if lb > 0 && cc.stats[lb].area >= 4 {
                    cleanCore[p] = true
                    if wx >= rbX0 && wx < rbX1 && wy >= rbY0 && wy < rbY1 {
                        coreInRawCount += 1
                    }
                }
            }
        }
        let rawArea = max(1, (rbX1 - rbX0) * (rbY1 - rbY0))
        guard Double(coreInRawCount) / Double(rawArea) >= 0.015 else { return }

        _ = thinStrokeMasks
        let rad = min(8, max(2, min(effTopBox.w, effTopBox.h) / 5))
        rasterizeRoundedRectMask(roi: effTopBox, W: W, H: H, radius: rad, into: masks.framePtr(i))
    }

    // MARK: - Vision OCR & Filtering (Concurrency capped at 2)

    private static func runVisionOCRScan(store: MappedFrameStore, step: Int) async throws -> ([OCRDet], [Int]) {
        let N = store.frameCount
        let W = store.width
        let H = store.height
        let minDim = Double(min(W, H))

        var sampleIndices = Array(stride(from: 0, to: N, by: max(1, step)))
        if let last = sampleIndices.last, last != N - 1 {
            sampleIndices.append(N - 1)
        } else if sampleIndices.isEmpty {
            sampleIndices = [0]
        }

        let nWorkers = min(2, max(1, sampleIndices.count / 8))
        let slices: [[Int]] = (0..<nWorkers).map { w in
            stride(from: w, to: sampleIndices.count, by: nWorkers).map { sampleIndices[$0] }
        }

        let dets = try await withThrowingTaskGroup(of: [OCRDet].self) { group in
            for slice in slices where !slice.isEmpty {
                group.addTask {
                    try scanSlice(store: store, indices: slice, W: W, H: H, minDim: minDim)
                }
            }
            var all: [OCRDet] = []
            for try await part in group {
                all.append(contentsOf: part)
            }
            return all
        }

        return (dets.sorted { ($0.frame, $0.y0, $0.x0) < ($1.frame, $1.y0, $1.x0) }, sampleIndices)
    }

    private static func scanSlice(store: MappedFrameStore, indices: [Int],
                                  W: Int, H: Int, minDim _: Double) throws -> [OCRDet] {
        var out: [OCRDet] = []
        let cs = CGColorSpaceCreateDeviceRGB()
        var rgba = [UInt8](repeating: 255, count: W * H * 4)

        for fi in indices {
            try Task.checkCancellation()
            let dets: [OCRDet] = try autoreleasepool {
                try store.withFrameBytesOrNil(fi) { srcPtr in
                    guard let cgImg = makeCGImageFromRGB(srcPtr, width: W, height: H, rgbaBuf: &rgba, colorSpace: cs) else {
                        return []
                    }
                    return try recognizeTextLines(cgImage: cgImg, frameIndex: fi, W: W, H: H, allowSingleCharTopTitle: true)
                } ?? []
            }
            out.append(contentsOf: dets)
        }
        return out
    }

    private static func stripBulletPrefix(_ s: String) -> String {
        var out = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = out.first, "●•·○. ".contains(first) {
            out.removeFirst()
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func looksLikeWatermark(_ s: String) -> Bool {
        let trimmed = s.filter { !$0.isWhitespace }
        guard !trimmed.isEmpty else { return false }
        let asciiCount = trimmed.filter(\.isASCII).count
        let asciiRatio = Double(asciiCount) / Double(trimmed.count)
        guard asciiRatio >= 0.75 else { return false }
        let low = trimmed.lowercased()
        return low.contains("www") || low.contains(".cn") || low.contains(".com") ||
            low.contains("@") || low.contains("vlog") || low.contains("/")
    }

    static func textSim(_ a: String, _ b: String, hA: Double = 0, hB: Double = 0) -> Double {
        let sa = stripBulletPrefix(a).lowercased()
        let sb = stripBulletPrefix(b).lowercased()
        if sa.isEmpty || sb.isEmpty { return 0 }
        if sa.contains(sb) || sb.contains(sa) {
            return Double(min(sa.count, sb.count)) / Double(max(sa.count, sb.count)) * 0.5 + 0.5
        }
        if hA > 0 && hB > 0 {
            let hr = min(hA, hB) / max(hA, hB)
            if hr >= 0.60 && looksLikeWatermark(sa) && looksLikeWatermark(sb) {
                return 0.72
            }
        }
        let ca = Array(sa), cb = Array(sb)
        let n = ca.count, m = cb.count
        var dp = Array(0...m)
        for i in 1...n {
            var prev = dp[0]
            dp[0] = i
            for j in 1...m {
                let tmp = dp[j]
                if ca[i - 1] == cb[j - 1] {
                    dp[j] = prev
                } else {
                    dp[j] = 1 + min(prev, dp[j], dp[j - 1])
                }
                prev = tmp
            }
        }
        return 1.0 - Double(dp[m]) / Double(max(n, m))
    }

    // MARK: - 3-Track Classification & Large Banner Extension

    private static func classifyTracks(dets: [OCRDet], nFrames: Int, W: Int, H: Int)
    -> ([OverlayTrack], [OverlayTrack], [StaticRegion]) {
        struct Group { var repText: String; var repH: Double; var items: [OCRDet] }
        var groups: [Group] = []
        for d in dets {
            var placed = false
            for idx in groups.indices {
                if textSim(d.text, groups[idx].repText, hA: d.h, hB: groups[idx].repH) >= 0.62 {
                    groups[idx].items.append(d)
                    if stripBulletPrefix(d.text).count > stripBulletPrefix(groups[idx].repText).count {
                        groups[idx].repText = d.text
                        groups[idx].repH = d.h
                    }
                    placed = true
                    break
                }
            }
            if !placed {
                groups.append(Group(repText: d.text, repH: d.h, items: [d]))
            }
        }

        var moving: [OverlayTrack] = []
        var jumping: [OverlayTrack] = []
        var staticDets: [OCRDet] = []

        for g in groups {
            let items = g.items.sorted { $0.frame < $1.frame }
            if items.count < 3 {
                staticDets.append(contentsOf: items)
                continue
            }
            let xs = items.map(\.cx)
            let ys = items.map(\.cy)
            let dxSpan = (xs.max() ?? 0) - (xs.min() ?? 0)
            let dySpan = (ys.max() ?? 0) - (ys.min() ?? 0)
            let moveFrac = looksLikeWatermark(g.repText) ? 0.055 : 0.15
            if dxSpan > Double(W) * moveFrac || dySpan > Double(H) * moveFrac {
                var smallCount = 0
                var bigJumps = 0
                let threshJump = Double(max(W, H)) * 0.12
                for k in 0..<(items.count - 1) {
                    let dist = hypot(items[k + 1].cx - items[k].cx, items[k + 1].cy - items[k].cy)
                    if dist < 8.0 { smallCount += 1 }
                    if dist > threshJump { bigJumps += 1 }
                }
                let stepCount = max(1, items.count - 1)
                if Double(smallCount) >= Double(stepCount) * 0.7 && bigJumps >= 1 {
                    jumping.append(OverlayTrack(text: g.repText, items: items))
                    continue
                }
                let alnum = g.repText.filter { $0.isLetter || $0.isNumber }
                let medBH = percentile(items.map(\.h), 50)
                if alnum.count <= 2 && alnum.allSatisfy(\.isNumber) && medBH < 80.0 {
                    continue
                }
                moving.append(OverlayTrack(text: g.repText, items: items))
                continue
            }
            staticDets.append(contentsOf: items)
        }

        if !moving.isEmpty {
            let movingTrajs = moving.map { computeMovingTrajectory(items: $0.items, nFrames: nFrames, W: W, H: H) }
            let movingWmHeights = moving.filter { looksLikeWatermark($0.text) }.map { percentile($0.items.map(\.h), 50) }
            jumping.removeAll { jt in
                let jtH = percentile(jt.items.map(\.h), 50)
                if looksLikeWatermark(jt.text) &&
                    movingWmHeights.contains(where: { min(jtH, $0) / max(1e-5, max(jtH, $0)) >= 0.60 }) {
                    return true
                }
                let nearCount = jt.items.filter { d in
                    guard d.frame >= 0 && d.frame < nFrames else { return false }
                    return movingTrajs.contains { tr in
                        d.frame < tr.cx.count &&
                            abs(d.cx - tr.cx[d.frame]) <= Double(tr.tw) * 0.70 &&
                            abs(d.cy - tr.cy[d.frame]) <= max(Double(tr.th) * 1.40, 75.0)
                    }
                }.count
                return nearCount * 2 >= jt.items.count
            }
            staticDets.removeAll { d in
                guard d.frame >= 0 && d.frame < nFrames else { return false }
                for tr in movingTrajs where d.frame < tr.cx.count {
                    if abs(d.cx - tr.cx[d.frame]) <= Double(tr.tw) * 0.68 &&
                        abs(d.cy - tr.cy[d.frame]) <= max(Double(tr.th) * 1.35, 70.0) {
                        return true
                    }
                }
                return false
            }
        }

        var regions: [StaticRegion] = []
        for d in staticDets.sorted(by: { $0.frame < $1.frame }) {
            var placed = false
            for i in regions.indices {
                let yOv = min(d.y1, regions[i].y1) - max(d.y0, regions[i].y0)
                let minH = min(d.h, regions[i].y1 - regions[i].y0)
                let xOv = min(d.x1, regions[i].x1) - max(d.x0, regions[i].x0)
                if yOv > 0.45 * minH && xOv > -0.15 * Double(W) {
                    regions[i].items.append(d)
                    regions[i].x0 = min(regions[i].x0, d.x0)
                    regions[i].y0 = min(regions[i].y0, d.y0)
                    regions[i].x1 = max(regions[i].x1, d.x1)
                    regions[i].y1 = max(regions[i].y1, d.y1)
                    placed = true
                    break
                }
            }
            if !placed {
                regions.append(StaticRegion(x0: d.x0, y0: d.y0, x1: d.x1, y1: d.y1, items: [d]))
            }
        }
        // Keep >= 2 detections near window edges (eliminates short tail flash-back), >= 3 in interior.
        regions = regions.filter { reg in
            if reg.items.count >= 3 { return true }
            if reg.items.count == 2 {
                let fMin = reg.items.map(\.frame).min() ?? 0
                let fMax = reg.items.map(\.frame).max() ?? 0
                return fMin <= 6 || fMax >= nFrames - 7
            }
            return false
        }
        return (moving, jumping, regions)
    }

    private static func extendLargeBannerBox(store: MappedFrameStore, frame: Int,
                                             x0: Double, y0: Double, x1: Double, y1: Double) -> (Double, Double, Double, Double) {
        let H = store.height, W = store.width
        let glyphH = y1 - y0
        if glyphH < 60.0 || (x1 - x0) < Double(W) * 0.16 {
            return (x0, y0, x1, y1)
        }
        let bandROI = ROI.clamped(x0: 0, y0: Int(y0) - 24, x1: W, y1: Int(y1) + 24, width: W, height: H)
        guard !bandROI.isEmpty else { return (x0, y0, x1, y1) }
        let rgb = store.readRGBPatch(frame: frame, roi: bandROI)
        let bh = bandROI.h
        var wh = [Bool](repeating: false, count: W * bh)
        for idx in 0..<(W * bh) {
            let o = idx * 3
            let r = Int(rgb[o]), g = Int(rgb[o + 1]), b = Int(rgb[o + 2])
            let v = max(r, max(g, b))
            let mn = min(r, min(g, b))
            let s = v > 0 ? (255 * (v - mn) / v) : 0
            if (v > 205 && s < 65) || (v > 180 && s > 110) {
                wh[idx] = true
            }
        }
        let cc = connectedComponents(mask: wh, w: W, h: bh)
        var cands: [(Double, Double, Double, Double)] = []
        for c in 1..<cc.count {
            let st = cc.stats[c]
            let cw = Double(st.w), ch = Double(st.h)
            if 0.48 * glyphH <= ch && ch <= 1.35 * glyphH && 6.0 <= cw && cw <= glyphH * 1.3 && st.area >= 250 {
                cands.append((Double(st.x0), Double(bandROI.y0 + st.y0),
                              Double(st.x0 + st.w), Double(bandROI.y0 + st.y0 + st.h)))
            }
        }
        var nx0 = x0, ny0 = y0, nx1 = x1, ny1 = y1
        var changed = true
        while changed {
            changed = false
            for (cx0, cy0, cx1, cy1) in cands {
                if cx0 >= nx1 - 15.0 && cx0 <= nx1 + glyphH * 2.6 && cx1 > nx1 {
                    nx1 = cx1; ny0 = min(ny0, cy0); ny1 = max(ny1, cy1); changed = true
                } else if cx1 <= nx0 + 15.0 && cx1 >= nx0 - glyphH * 2.6 && cx0 < nx0 {
                    nx0 = cx0; ny0 = min(ny0, cy0); ny1 = max(ny1, cy1); changed = true
                }
            }
        }
        return (nx0, ny0, nx1, ny1)
    }

    // MARK: - Camera Homography & Scene-Anchored Sign Protection

    private static func computeCameraHomographies(store: MappedFrameStore, excludeBoxes: [ROI],
                                                  movingBoxesPerFrame: [[ROI]]) throws -> ([Mat3], [Int]) {
        let N = store.frameCount
        let W = store.width, H = store.height
        let hw = max(16, W / 2), hh = max(16, H / 2)

        func readHalfGray(_ idx: Int) -> [Float] {
            var g = [Float](repeating: 0, count: hw * hh)
            store.withFrameBytes(idx) { ptr in
                for y in 0..<hh {
                    let sy = min(H - 1, y * 2)
                    let rowBase = sy * W
                    let dBase = y * hw
                    for x in 0..<hw {
                        let o = (rowBase + min(W - 1, x * 2)) * 3
                        g[dBase + x] = 0.299 * Float(ptr[o]) + 0.587 * Float(ptr[o + 1]) + 0.114 * Float(ptr[o + 2])
                    }
                }
            }
            return g
        }

        var hCum = [Mat3.identity]
        var shotIds = [0]
        var curShot = 0
        var prevGray = readHalfGray(0)

        for t in 0..<(N - 1) {
            try Task.checkCancellation()
            let nextGray = readHalfGray(t + 1)
            defer { prevGray = nextGray }

            var diffSum: Float = 0
            let cnt = hw * hh
            for i in stride(from: 0, to: cnt, by: 4) {
                diffSum += abs(nextGray[i] - prevGray[i])
            }
            let meanDiff = Double(diffSum) / Double(max(1, cnt / 4))
            if meanDiff > 28.0 {
                curShot += 1
                hCum.append(.identity)
                shotIds.append(curShot)
                continue
            }

            var valid = [Bool](repeating: true, count: hw * hh)
            func maskOut(_ boxes: [ROI]) {
                for b in boxes where !b.isEmpty {
                    let x0 = max(0, min(hw, b.x0 / 2))
                    let y0 = max(0, min(hh, b.y0 / 2))
                    let x1 = max(x0, min(hw, (b.x1 + 1) / 2))
                    let y1 = max(y0, min(hh, (b.y1 + 1) / 2))
                    guard x1 > x0 && y1 > y0 else { continue }
                    for y in y0..<y1 {
                        let row = y * hw
                        for x in x0..<x1 { valid[row + x] = false }
                    }
                }
            }
            maskOut(excludeBoxes)
            if t < movingBoxesPerFrame.count { maskOut(movingBoxesPerFrame[t]) }

            let step = max(18, min(hw, hh) / 14)
            var pairs: [(Double, Double, Double, Double)] = []
            let margin = 18
            if hw > 2 * margin && hh > 2 * margin {
                var gy = margin
                while gy < hh - margin {
                    var gx = margin
                    while gx < hw - margin {
                        if valid[gy * hw + gx] {
                            let c0 = prevGray[gy * hw + gx]
                            let gxVal = abs(prevGray[gy * hw + gx + 1] - prevGray[gy * hw + gx - 1])
                            let gyVal = abs(prevGray[(gy + 1) * hw + gx] - prevGray[(gy - 1) * hw + gx])
                            if gxVal + gyVal > 14.0,
                               let (nx, ny) = trackFeatureLK(prev: prevGray, next: nextGray, w: hw, h: hh,
                                                             px: Double(gx), py: Double(gy), _unused: c0) {
                                pairs.append((Double(gx) * 2.0, Double(gy) * 2.0, nx * 2.0, ny * 2.0))
                            }
                        }
                        gx += step
                    }
                    gy += step
                }
            }

            guard pairs.count >= 12, let hm = ransacHomography(pairs: pairs, threshold: 1.8) else {
                curShot += 1
                hCum.append(.identity)
                shotIds.append(curShot)
                continue
            }
            hCum.append(hm.mul(hCum[hCum.count - 1]))
            shotIds.append(curShot)
        }
        return (hCum, shotIds)
    }

    private static func totalCameraDisplacement(_ hCum: [Mat3], W: Int, H: Int) -> Double {
        guard hCum.count >= 2 else { return 0 }
        let cx = Double(W) * 0.5, cy = Double(H) * 0.5
        var maxDist = 0.0
        for h in hCum {
            let (px, py) = h.apply(cx, cy)
            maxDist = max(maxDist, hypot(px - cx, py - cy))
        }
        return maxDist
    }

    /// True if a moving text track matches camera motion closely (i.e. real-world scene sign).
    private static func isSceneAnchoredTrack(items: [OCRDet], camMotion: ([Mat3], [Int])) -> Bool {
        let sorted = items.sorted { $0.frame < $1.frame }
        guard sorted.count >= 5, let anchor = sorted.first,
              anchor.frame < camMotion.0.count,
              let h0Inv = camMotion.0[anchor.frame].inv() else {
            return false
        }
        let anchorShot = camMotion.1[anchor.frame]
        var errors: [Double] = []
        var totalMove = 0.0
        for it in sorted.dropFirst() {
            guard it.frame < camMotion.0.count, camMotion.1[it.frame] == anchorShot else { continue }
            let h = camMotion.0[it.frame].mul(h0Inv)
            let (px, py) = h.apply(anchor.cx, anchor.cy)
            errors.append(hypot(px - it.cx, py - it.cy))
            totalMove = max(totalMove, hypot(it.cx - anchor.cx, it.cy - anchor.cy))
        }
        guard errors.count >= 4, totalMove > 14.0 else { return false }
        return percentile(errors, 50) < 4.5
    }

    /// Quick global motion check over sparsely sampled frames when no moving track triggered homography.
    private static func estimateGlobalMotionExceeds(store: MappedFrameStore, excludeBoxes: [ROI], threshold: Double) -> Bool {
        let N = store.frameCount
        guard N >= 6 else { return false }
        let W = store.width, H = store.height
        let hw = max(16, W / 4), hh = max(16, H / 4)
        let samples = linspaceInts(0, N - 1, count: min(6, N))
        func qGray(_ idx: Int) -> [Float] {
            var g = [Float](repeating: 0, count: hw * hh)
            store.withFrameBytes(idx) { ptr in
                for y in 0..<hh {
                    let sy = min(H - 1, y * 4)
                    for x in 0..<hw {
                        let o = (sy * W + min(W - 1, x * 4)) * 3
                        g[y * hw + x] = 0.299 * Float(ptr[o]) + 0.587 * Float(ptr[o + 1]) + 0.114 * Float(ptr[o + 2])
                    }
                }
            }
            return g
        }
        var valid = [Bool](repeating: true, count: hw * hh)
        for b in excludeBoxes where !b.isEmpty {
            let x0 = max(0, min(hw, b.x0 / 4)), y0 = max(0, min(hh, b.y0 / 4))
            let x1 = max(x0, min(hw, (b.x1 + 3) / 4)), y1 = max(y0, min(hh, (b.y1 + 3) / 4))
            for y in y0..<y1 {
                for x in x0..<x1 { valid[y * hw + x] = false }
            }
        }
        var cumDisp = 0.0
        var prev = qGray(samples[0])
        for sIdx in 1..<samples.count {
            let cur = qGray(samples[sIdx])
            defer { prev = cur }
            var dxs: [Double] = []
            let margin = 12
            if hw > 2 * margin && hh > 2 * margin {
                let step = max(12, min(hw, hh) / 8)
                var gy = margin
                while gy < hh - margin {
                    var gx = margin
                    while gx < hw - margin {
                        if valid[gy * hw + gx] {
                            let gxVal = abs(prev[gy * hw + gx + 1] - prev[gy * hw + gx - 1])
                            let gyVal = abs(prev[(gy + 1) * hw + gx] - prev[(gy - 1) * hw + gx])
                            if gxVal + gyVal > 14.0,
                               let (nx, ny) = trackFeatureLK(prev: prev, next: cur, w: hw, h: hh,
                                                             px: Double(gx), py: Double(gy), _unused: 0) {
                                dxs.append(hypot(nx - Double(gx), ny - Double(gy)) * 4.0)
                            }
                        }
                        gx += step
                    }
                    gy += step
                }
            }
            if dxs.count >= 6 {
                cumDisp += percentile(dxs, 50)
                if cumDisp >= threshold { return true }
            }
        }
        return false
    }

    private static func trackFeatureLK(prev: [Float], next: [Float], w: Int, h: Int,
                                       px: Double, py: Double, _unused: Float) -> (Double, Double)? {
        let hw = 6
        let ix = Int(px.rounded()), iy = Int(py.rounded())
        guard ix > hw + 1 && ix < w - hw - 1 && iy > hw + 1 && iy < h - hw - 1 else { return nil }

        var gxx = 0.0, gxy = 0.0, gyy = 0.0
        var tpl = [Double](repeating: 0, count: (2 * hw + 1) * (2 * hw + 1))
        var gradX = [Double](repeating: 0, count: tpl.count)
        var gradY = [Double](repeating: 0, count: tpl.count)
        let side = 2 * hw + 1
        for dy in -hw...hw {
            let row = (iy + dy) * w
            for dx in -hw...hw {
                let p = row + ix + dx
                let k = (dy + hw) * side + (dx + hw)
                tpl[k] = Double(prev[p])
                let vx = 0.5 * Double(prev[p + 1] - prev[p - 1])
                let vy = 0.5 * Double(prev[p + w] - prev[p - w])
                gradX[k] = vx; gradY[k] = vy
                gxx += vx * vx; gxy += vx * vy; gyy += vy * vy
            }
        }
        let det = gxx * gyy - gxy * gxy
        guard det > 1e-4 else { return nil }

        var ux = 0.0, uy = 0.0
        for _ in 0..<6 {
            var bx = 0.0, by = 0.0
            for dy in -hw...hw {
                let fy = py + Double(dy) + uy
                if fy < 1.0 || fy >= Double(h - 2) { return nil }
                for dx in -hw...hw {
                    let fx = px + Double(dx) + ux
                    if fx < 1.0 || fx >= Double(w - 2) { return nil }
                    let val = Double(sampleBilinearGray(next, w: w, h: h, x: Float(fx), y: Float(fy)))
                    let k = (dy + hw) * side + (dx + hw)
                    let it = val - tpl[k]
                    bx -= it * gradX[k]
                    by -= it * gradY[k]
                }
            }
            let dux = (gyy * bx - gxy * by) / det
            let duy = (-gxy * bx + gxx * by) / det
            ux += dux; uy += duy
            if abs(ux) > 18.0 || abs(uy) > 18.0 { return nil }
            if dux * dux + duy * duy < 1e-4 { break }
        }

        var ssd = 0.0
        for dy in -hw...hw {
            for dx in -hw...hw {
                let val = Double(sampleBilinearGray(next, w: w, h: h, x: Float(px + Double(dx) + ux), y: Float(py + Double(dy) + uy)))
                let d = val - tpl[(dy + hw) * side + (dx + hw)]
                ssd += d * d
            }
        }
        if ssd / Double(tpl.count) > 220.0 { return nil }
        return (px + ux, py + uy)
    }

    private static func ransacHomography(pairs: [(Double, Double, Double, Double)], threshold: Double) -> Mat3? {
        let n = pairs.count
        guard n >= 8 else { return nil }
        var state: UInt64 = 0x5EED_C0DE_1234_5678
        func nextInt(_ lim: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 33) % UInt64(lim))
        }

        var bestInliers: [Int] = []
        let thr2 = threshold * threshold
        for _ in 0..<180 {
            var chosen: [Int] = []
            var tries = 0
            while chosen.count < 4 && tries < 24 {
                tries += 1
                let idx = nextInt(n)
                if !chosen.contains(idx) { chosen.append(idx) }
            }
            if chosen.count < 4 { continue }
            guard let H = fitHomographyDLT(chosen.map { pairs[$0] }) else { continue }
            var inliers: [Int] = []
            for i in 0..<n {
                let (x, y, nx, ny) = pairs[i]
                let (px, py) = H.apply(x, y)
                let dx = px - nx, dy = py - ny
                if dx * dx + dy * dy < thr2 { inliers.append(i) }
            }
            if inliers.count > bestInliers.count {
                bestInliers = inliers
                if inliers.count > Int(Double(n) * 0.92) { break }
            }
        }
        guard bestInliers.count >= 8 else { return nil }
        return fitHomographyDLT(bestInliers.map { pairs[$0] })
    }

    private static func fitHomographyDLT(_ pts: [(Double, Double, Double, Double)]) -> Mat3? {
        let n = pts.count
        guard n >= 4 else { return nil }
        var sxm = 0.0, sym = 0.0, dxm = 0.0, dym = 0.0
        for p in pts { sxm += p.0; sym += p.1; dxm += p.2; dym += p.3 }
        let invN = 1.0 / Double(n)
        sxm *= invN; sym *= invN; dxm *= invN; dym *= invN
        var sd = 0.0, dd = 0.0
        for p in pts {
            sd += hypot(p.0 - sxm, p.1 - sym)
            dd += hypot(p.2 - dxm, p.3 - dym)
        }
        let sScale = sd > 1e-6 ? sqrt(2.0) / (sd * invN) : 1.0
        let dScale = dd > 1e-6 ? sqrt(2.0) / (dd * invN) : 1.0

        var ata = [Double](repeating: 0, count: 64)
        var atb = [Double](repeating: 0, count: 8)
        for p in pts {
            let x = (p.0 - sxm) * sScale, y = (p.1 - sym) * sScale
            let u = (p.2 - dxm) * dScale, v = (p.3 - dym) * dScale
            let r1: [Double] = [x, y, 1, 0, 0, 0, -u * x, -u * y]
            let r2: [Double] = [0, 0, 0, x, y, 1, -v * x, -v * y]
            for i in 0..<8 {
                atb[i] += r1[i] * u + r2[i] * v
                for j in 0..<8 {
                    ata[i * 8 + j] += r1[i] * r1[j] + r2[i] * r2[j]
                }
            }
        }
        for i in 0..<8 { ata[i * 8 + i] += 1e-9 }
        guard let h8 = solveLinear8x8(ata, atb) else { return nil }
        let Hnorm = Mat3(m: (h8[0], h8[1], h8[2], h8[3], h8[4], h8[5], h8[6], h8[7], 1.0))
        let Ts = Mat3(m: (sScale, 0, -sScale * sxm, 0, sScale, -sScale * sym, 0, 0, 1))
        let TdInv = Mat3(m: (1.0 / dScale, 0, dxm, 0, 1.0 / dScale, dym, 0, 0, 1))
        return TdInv.mul(Hnorm).mul(Ts)
    }

    private static func solveLinear8x8(_ A: [Double], _ b: [Double]) -> [Double]? {
        var M = A, rhs = b
        for col in 0..<8 {
            var piv = col
            var best = abs(M[col * 8 + col])
            for r in (col + 1)..<8 where abs(M[r * 8 + col]) > best {
                best = abs(M[r * 8 + col]); piv = r
            }
            guard best > 1e-12 else { return nil }
            if piv != col {
                for c in col..<8 { M.swapAt(col * 8 + c, piv * 8 + c) }
                rhs.swapAt(col, piv)
            }
            let div = M[col * 8 + col]
            for c in col..<8 { M[col * 8 + c] /= div }
            rhs[col] /= div
            for r in 0..<8 where r != col {
                let f = M[r * 8 + col]
                if f != 0 {
                    for c in col..<8 { M[r * 8 + c] -= f * M[col * 8 + c] }
                    rhs[r] -= f * rhs[col]
                }
            }
        }
        return rhs
    }

    // MARK: - Moving Watermark (Bounds-Clamped & Streaming Sparse Statistics)

    private static func computeMovingTrajectory(items: [OCRDet], nFrames: Int, W: Int, H: Int)
    -> (cx: [Double], cy: [Double], tw: Int, th: Int) {
        let sorted = items.sorted { $0.frame < $1.frame }
        guard !sorted.isEmpty, nFrames > 0 else { return ([], [], 0, 0) }
        let p90W = percentile(sorted.map(\.w), 90)
        let good = sorted.filter { $0.w >= 0.90 * p90W && $0.w <= 1.15 * p90W }
        let useItems = good.count >= 3 ? good : sorted
        let tw = max(1, min(W, Int(percentile(useItems.map(\.w), 95)) + 44))
        let th = max(1, min(H, Int(percentile(useItems.map(\.h), 85)) + 18))
        let gf = useItems.map { Double($0.frame) }
        let gx = useItems.map(\.cx)
        let gy = useItems.map(\.cy)

        var cx = (0..<nFrames).map { linearInterp(Double($0), xs: gf, ys: gx) }
        var cy = (0..<nFrames).map { linearInterp(Double($0), xs: gf, ys: gy) }
        if useItems.count >= 4 {
            let k = min(6, useItems.count)
            let (axL, bxL) = linearFit(Array(gf.prefix(k)), Array(gx.prefix(k)))
            let (ayL, byL) = linearFit(Array(gf.prefix(k)), Array(gy.prefix(k)))
            let (axR, bxR) = linearFit(Array(gf.suffix(k)), Array(gx.suffix(k)))
            let (ayR, byR) = linearFit(Array(gf.suffix(k)), Array(gy.suffix(k)))
            let maxOutX = Double(W) * 0.5 + Double(tw)
            let maxOutY = Double(H) * 0.5 + Double(th)
            for i in 0..<nFrames {
                if Double(i) < gf.first! {
                    cx[i] = max(-maxOutX, min(Double(W) + maxOutX, axL * Double(i) + bxL))
                    cy[i] = max(-maxOutY, min(Double(H) + maxOutY, ayL * Double(i) + byL))
                }
                if Double(i) > gf.last! {
                    cx[i] = max(-maxOutX, min(Double(W) + maxOutX, axR * Double(i) + bxR))
                    cy[i] = max(-maxOutY, min(Double(H) + maxOutY, ayR * Double(i) + byR))
                }
            }
        }
        return (cx, cy, tw, th)
    }

    private static func buildMovingWatermarkMasks(store: MappedFrameStore, track: OverlayTrack,
                                                  camMotion: ([Mat3], [Int]), masks: WindowMasks) throws {
        let N = store.frameCount
        let W = store.width, H = store.height
        let items = track.items.sorted { $0.frame < $1.frame }
        var (cx, cy, tw, th) = computeMovingTrajectory(items: items, nFrames: N, W: W, H: H)
        guard tw >= 8, th >= 8, cx.count == N, cy.count == N else { return }

        func isVisibleInFrame(_ x: Double, _ y: Double, w: Int, h: Int) -> Bool {
            let x0 = Int(floor(x - Double(w) * 0.5))
            let y0 = Int(floor(y - Double(h) * 0.5))
            let x1 = x0 + w, y1 = y0 + h
            let ix0 = max(0, x0), iy0 = max(0, y0)
            let ix1 = min(W, x1), iy1 = min(H, y1)
            return (ix1 - ix0) >= max(4, w / 4) && (iy1 - iy0) >= max(4, h / 4)
        }

        func extractSubpixelGrayHP(frame: Int, x: Double, y: Double, w: Int, h: Int) -> [Float]? {
            let pad = 2
            let ix0 = max(0, Int(floor(x - Double(w) * 0.5)) - pad)
            let iy0 = max(0, Int(floor(y - Double(h) * 0.5)) - pad)
            let ix1 = min(W, Int(ceil(x + Double(w) * 0.5)) + pad)
            let iy1 = min(H, Int(ceil(y + Double(h) * 0.5)) + pad)
            guard ix1 > ix0 + 2 && iy1 > iy0 + 2 else { return nil }
            let roi = ROI(x0: ix0, y0: iy0, x1: ix1, y1: iy1)
            let rw = roi.w, rh = roi.h
            let patchRGB = store.readRGBPatch(frame: frame, roi: roi)
            guard patchRGB.count == rw * rh * 3 else { return nil }
            var pGray = [Float](repeating: 0, count: rw * rh)
            for k in 0..<(rw * rh) {
                let o = k * 3
                pGray[k] = 0.299 * Float(patchRGB[o]) + 0.587 * Float(patchRGB[o + 1]) + 0.114 * Float(patchRGB[o + 2])
            }
            let lap = laplacian3x3(pGray, w: rw, h: rh)
            var out = [Float](repeating: 0, count: w * h)
            let ox = (x - Double(w) * 0.5) - Double(ix0)
            let oy = (y - Double(h) * 0.5) - Double(iy0)
            for r in 0..<h {
                let sy = Float(oy + Double(r))
                for c in 0..<w {
                    out[r * w + c] = sampleBilinearGray(lap, w: rw, h: rh, x: Float(ox + Double(c)), y: sy)
                }
            }
            return out
        }

        func extractSubpixelRGB(frame: Int, x: Double, y: Double, w: Int, h: Int) -> [Float]? {
            let pad = 2
            let ix0 = max(0, Int(floor(x - Double(w) * 0.5)) - pad)
            let iy0 = max(0, Int(floor(y - Double(h) * 0.5)) - pad)
            let ix1 = min(W, Int(ceil(x + Double(w) * 0.5)) + pad)
            let iy1 = min(H, Int(ceil(y + Double(h) * 0.5)) + pad)
            guard ix1 > ix0 && iy1 > iy0 else { return nil }
            let roi = ROI(x0: ix0, y0: iy0, x1: ix1, y1: iy1)
            let rw = roi.w, rh = roi.h
            let patchRGB = store.readRGBPatch(frame: frame, roi: roi)
            guard patchRGB.count == rw * rh * 3 else { return nil }
            var out = [Float](repeating: 0, count: w * h * 3)
            let ox = (x - Double(w) * 0.5) - Double(ix0)
            let oy = (y - Double(h) * 0.5) - Double(iy0)
            for r in 0..<h {
                let sy = max(0, min(Float(rh - 1), Float(oy + Double(r))))
                let sy0 = min(rh - 1, Int(sy)), sy1 = min(rh - 1, sy0 + 1)
                let fy = sy - Float(sy0)
                for c in 0..<w {
                    let sx = max(0, min(Float(rw - 1), Float(ox + Double(c))))
                    let sx0 = min(rw - 1, Int(sx)), sx1 = min(rw - 1, sx0 + 1)
                    let fx = sx - Float(sx0)
                    let w00 = (1 - fx) * (1 - fy), w01 = fx * (1 - fy), w10 = (1 - fx) * fy, w11 = fx * fy
                    let i00 = (sy0 * rw + sx0) * 3, i01 = (sy0 * rw + sx1) * 3
                    let i10 = (sy1 * rw + sx0) * 3, i11 = (sy1 * rw + sx1) * 3
                    let o = (r * w + c) * 3
                    out[o] = Float(patchRGB[i00]) * w00 + Float(patchRGB[i01]) * w01 + Float(patchRGB[i10]) * w10 + Float(patchRGB[i11]) * w11
                    out[o + 1] = Float(patchRGB[i00 + 1]) * w00 + Float(patchRGB[i01 + 1]) * w01 + Float(patchRGB[i10 + 1]) * w10 + Float(patchRGB[i11 + 1]) * w11
                    out[o + 2] = Float(patchRGB[i00 + 2]) * w00 + Float(patchRGB[i01 + 2]) * w01 + Float(patchRGB[i10 + 2]) * w10 + Float(patchRGB[i11 + 2]) * w11
                }
            }
            return out
        }

        // Bounded-memory template alignment (max 24 sampled frames per pass)
        var tmpl = [Float](repeating: 0, count: tw * th)
        for passIdx in 0..<3 {
            try Task.checkCancellation()
            let visFrames = (0..<N).filter { isVisibleInFrame(cx[$0], cy[$0], w: tw, h: th) }
            guard visFrames.count >= 3 else { break }
            let picked = linspaceInts(0, visFrames.count - 1, count: min(24, visFrames.count)).map { visFrames[$0] }
            let stack = picked.compactMap { extractSubpixelGrayHP(frame: $0, x: cx[$0], y: cy[$0], w: tw, h: th) }
            guard !stack.isEmpty else { break }
            tmpl = pixelwiseMedianFloat(stack, count: tw * th)
            let tmplMean = tmpl.reduce(0, +) / Float(tmpl.count)
            var varSum: Float = 0
            for v in tmpl { let d = v - tmplMean; varSum += d * d }
            if sqrt(varSum / Float(tmpl.count)) < 1e-3 { break }

            let sr = passIdx == 0 ? 14 : (passIdx == 1 ? 5 : 2)
            let sw = tw + 2 * sr, sh = th + 2 * sr
            var newCX = cx, newCY = cy
            for i in 0..<N where isVisibleInFrame(cx[i], cy[i], w: sw, h: sh) {
                if let patch = extractSubpixelGrayHP(frame: i, x: cx[i], y: cy[i], w: sw, h: sh),
                   let (dx, dy, corr) = matchTemplateNCCSubpixel(patch: patch, pw: sw, ph: sh, tmpl: tmpl, tw: tw, th: th),
                   corr > 0.15 {
                    newCX[i] = cx[i] + (dx - Double(sr))
                    newCY[i] = cy[i] + (dy - Double(sr))
                }
            }
            cx = newCX; cy = newCY
        }

        let visAll = (0..<N).filter { isVisibleInFrame(cx[$0], cy[$0], w: tw, h: th) }
        let hpPicked = linspaceInts(0, max(0, visAll.count - 1), count: min(24, visAll.count)).compactMap { idx -> [Float]? in
            guard idx < visAll.count else { return nil }
            let f = visAll[idx]
            return extractSubpixelGrayHP(frame: f, x: cx[f], y: cy[f], w: tw, h: th)
        }
        if !hpPicked.isEmpty {
            tmpl = pixelwiseMedianFloat(hpPicked, count: tw * th)
        }
        let absT = tmpl.map { abs($0) }
        let madT = percentile(absT.map(Double.init), 50) + 1e-3
        let edgeThr = Float(max(2.2, 3.0 * madT))
        let strokeEdge = absT.map { $0 > edgeThr }
        let strokeClosed = morphCloseBox(strokeEdge, w: tw, h: th, k: 5)
        let strokeSupport = dilateBox(strokeClosed, w: tw, h: th, k: 5)

        func runOpaqueFallback() {
            var byFrame: [Int: [OCRDet]] = [:]
            for it in items { byFrame[it.frame, default: []].append(it) }
            let detFs = byFrame.keys.sorted()
            for i in 0..<N {
                guard let nearest = detFs.min(by: { abs($0 - i) < abs($1 - i) }),
                      abs(nearest - i) <= 4, let detsAt = byFrame[nearest] else { continue }
                for it in detsAt {
                    let (ex0, ey0, ex1, ey1) = extendLargeBannerBox(store: store, frame: i,
                                                                     x0: it.x0, y0: it.y0, x1: it.x1, y1: it.y1)
                    let roi = ROI.clamped(x0: Int(ex0) - 18, y0: Int(ey0) - 18,
                                          x1: Int(ex1) + 18, y1: Int(ey1) + 18, width: W, height: H)
                    guard !roi.isEmpty else { continue }
                    let rgb = store.readRGBPatch(frame: i, roi: roi)
                    let fPatch = rgb.map(Float.init)
                    let tbLocal = ROI.clamped(x0: Int(ex0) - roi.x0, y0: Int(ey0) - roi.y0,
                                              x1: Int(ex1) - roi.x0, y1: Int(ey1) - roi.y0,
                                              width: roi.w, height: roi.h)
                    let st = detectBoxMask(medRGB: fPatch, stdMap: nil, otherMedRGB: nil,
                                           w: roi.w, h: roi.h, textBox: tbLocal, dilatePx: 4)
                    masks.orPatch(frame: i, roi: roi, mask: st)
                }
            }
        }

        let supIdx = (0..<(tw * th)).filter { strokeSupport[$0] }
        if supIdx.isEmpty {
            runOpaqueFallback()
            return
        }

        // Streaming sparse statistics: never retain full Float32 RGB patches in heap
        let (hCum, shotIds) = camMotion
        let strokeDil = dilateBox(strokeSupport, w: tw, h: th, k: 5)
        let centerFrames = visAll.count > 28
            ? linspaceInts(0, visAll.count - 1, count: 28).map { visAll[$0] }
            : visAll

        let supCount = supIdx.count
        var visCounts = [Int](repeating: 0, count: supCount)
        var drPairs: [[Int16]] = []
        var dgPairs: [[Int16]] = []
        var dbPairs: [[Int16]] = []
        var visPairs: [[Bool]] = []
        drPairs.reserveCapacity(centerFrames.count * 2)
        dgPairs.reserveCapacity(centerFrames.count * 2)
        dbPairs.reserveCapacity(centerFrames.count * 2)
        visPairs.reserveCapacity(centerFrames.count * 2)

        for i in centerFrames {
            try Task.checkCancellation()
            guard i < hCum.count, let hInv = hCum[i].inv(),
                  let iPatch = extractSubpixelRGB(frame: i, x: cx[i], y: cy[i], w: tw, h: th) else { continue }
            let tti = Mat3(m: (1, 0, cx[i] - Double(tw) * 0.5, 0, 1, cy[i] - Double(th) * 0.5, 0, 0, 1))
            for dt in [-6, 6] {
                let j = i + dt
                if j < 0 || j >= N || shotIds[j] != shotIds[i] { continue }
                let hI2J = hCum[j].mul(hInv)
                let mSrc = hI2J.mul(tti)
                let ttjInv = Mat3(m: (1, 0, -(cx[j] - Double(tw) * 0.5), 0, 1, -(cy[j] - Double(th) * 0.5), 0, 0, 1))
                let wmMap = ttjInv.mul(mSrc)

                let corners = [(0.0, 0.0), (Double(tw), 0.0), (0.0, Double(th)), (Double(tw), Double(th))]
                    .map { mSrc.apply($0.0, $0.1) }
                let jROI = ROI.clamped(
                    x0: Int(floor(corners.map(\.0).min() ?? 0)) - 2,
                    y0: Int(floor(corners.map(\.1).min() ?? 0)) - 2,
                    x1: Int(ceil(corners.map(\.0).max() ?? Double(W))) + 2,
                    y1: Int(ceil(corners.map(\.1).max() ?? Double(H))) + 2,
                    width: W, height: H
                )
                guard jROI.w >= 2 && jROI.h >= 2 else { continue }
                let jRGB = store.readRGBPatch(frame: j, roi: jROI)
                let jw = jROI.w, jh = jROI.h
                guard jRGB.count == jw * jh * 3 else { continue }

                var drRow = [Int16](repeating: 0, count: supCount)
                var dgRow = [Int16](repeating: 0, count: supCount)
                var dbRow = [Int16](repeating: 0, count: supCount)
                var vRow = [Bool](repeating: false, count: supCount)

                for (sPos, p) in supIdx.enumerated() {
                    let y = p / tw, x = p - y * tw
                    let (sx, sy) = mSrc.apply(Double(x), Double(y))
                    if sx < -0.5 || sy < -0.5 || sx >= Double(W) || sy >= Double(H) { continue }
                    let (wx, wy) = wmMap.apply(Double(x), Double(y))
                    let wix = Int(wx.rounded()), wiy = Int(wy.rounded())
                    if wix >= 0 && wix < tw && wiy >= 0 && wiy < th && strokeDil[wiy * tw + wix] {
                        continue
                    }
                    let fx = max(0, min(Float(jw - 1), Float(sx - Double(jROI.x0))))
                    let fy = max(0, min(Float(jh - 1), Float(sy - Double(jROI.y0))))
                    let sx0 = min(jw - 1, Int(fx)), sx1 = min(jw - 1, sx0 + 1)
                    let sy0 = min(jh - 1, Int(fy)), sy1 = min(jh - 1, sy0 + 1)
                    let dx = fx - Float(sx0), dy = fy - Float(sy0)
                    let w00 = (1 - dx) * (1 - dy), w01 = dx * (1 - dy), w10 = (1 - dx) * dy, w11 = dx * dy
                    let i00 = (sy0 * jw + sx0) * 3, i01 = (sy0 * jw + sx1) * 3
                    let i10 = (sy1 * jw + sx0) * 3, i11 = (sy1 * jw + sx1) * 3
                    let br = Float(jRGB[i00]) * w00 + Float(jRGB[i01]) * w01 + Float(jRGB[i10]) * w10 + Float(jRGB[i11]) * w11
                    let bg = Float(jRGB[i00 + 1]) * w00 + Float(jRGB[i01 + 1]) * w01 + Float(jRGB[i10 + 1]) * w10 + Float(jRGB[i11 + 1]) * w11
                    let bb = Float(jRGB[i00 + 2]) * w00 + Float(jRGB[i01 + 2]) * w01 + Float(jRGB[i10 + 2]) * w10 + Float(jRGB[i11 + 2]) * w11
                    let o = p * 3
                    drRow[sPos] = Int16((iPatch[o] - br).rounded())
                    dgRow[sPos] = Int16((iPatch[o + 1] - bg).rounded())
                    dbRow[sPos] = Int16((iPatch[o + 2] - bb).rounded())
                    vRow[sPos] = true
                    visCounts[sPos] += 1
                }
                drPairs.append(drRow)
                dgPairs.append(dgRow)
                dbPairs.append(dbRow)
                visPairs.append(vRow)
            }
        }

        if drPairs.count < 5 {
            runOpaqueFallback()
            return
        }
        let medVis = percentile(visCounts.map(Double.init), 50)
        if medVis < min(10.0, Double(drPairs.count) * 0.4) {
            runOpaqueFallback()
            return
        }

        var absMedD = [Float](repeating: 0, count: tw * th)
        var drBuf: [Float] = [], dgBuf: [Float] = [], dbBuf: [Float] = []
        drBuf.reserveCapacity(drPairs.count); dgBuf.reserveCapacity(drPairs.count); dbBuf.reserveCapacity(drPairs.count)
        for (sPos, p) in supIdx.enumerated() {
            drBuf.removeAll(keepingCapacity: true)
            dgBuf.removeAll(keepingCapacity: true)
            dbBuf.removeAll(keepingCapacity: true)
            for k in 0..<drPairs.count where visPairs[k][sPos] {
                drBuf.append(Float(drPairs[k][sPos]))
                dgBuf.append(Float(dgPairs[k][sPos]))
                dbBuf.append(Float(dbPairs[k][sPos]))
            }
            if !drBuf.isEmpty {
                let mr = abs(fastMedianFloat(&drBuf))
                let mg = abs(fastMedianFloat(&dgBuf))
                let mb = abs(fastMedianFloat(&dbBuf))
                absMedD[p] = max(mr, max(mg, mb))
            }
        }

        let supD = supIdx.map { Double(absMedD[$0]) }
        let p90 = percentile(supD, 90)
        if p90 < 8.0 {
            runOpaqueFallback()
            return
        }

        let thrD = Float(max(6.5, min(14.0, 0.24 * p90)))
        var coreD = [Bool](repeating: false, count: tw * th)
        for p in supIdx where absMedD[p] > thrD { coreD[p] = true }
        let cc = connectedComponents(mask: coreD, w: tw, h: th)
        var coreClean = [Bool](repeating: false, count: tw * th)
        for c in 1..<cc.count where cc.stats[c].area >= 6 {
            for p in 0..<(tw * th) where cc.labels[p] == Int32(c) { coreClean[p] = true }
        }
        if coreClean.filter({ $0 }).count < 50 {
            runOpaqueFallback()
            return
        }

        let glyphMask = dilateEllipse(coreClean, w: tw, h: th, k: 7)
        let glyphF = glyphMask.map { $0 ? Float(1.0) : Float(0.0) }
        for i in 0..<N {
            try Task.checkCancellation()
            let x0 = Int(floor(cx[i] - Double(tw) * 0.5))
            let y0 = Int(floor(cy[i] - Double(th) * 0.5))
            let fx = Float((cx[i] - Double(tw) * 0.5) - Double(x0))
            let fy = Float((cy[i] - Double(th) * 0.5) - Double(y0))
            let clamped = ROI.clamped(x0: x0, y0: y0, x1: x0 + tw + 2, y1: y0 + th + 2, width: W, height: H)
            guard !clamped.isEmpty else { continue }
            let rw = clamped.w, rh = clamped.h
            var patchMask = [Bool](repeating: false, count: rw * rh)
            for y in clamped.y0..<clamped.y1 {
                for x in clamped.x0..<clamped.x1 {
                    let gx = Float(x - x0) - fx
                    let gy = Float(y - y0) - fy
                    if sampleBilinearZeroBorder(glyphF, w: tw, h: th, x: gx, y: gy) > 0.25 {
                        patchMask[(y - clamped.y0) * rw + (x - clamped.x0)] = true
                    }
                }
            }
            masks.orPatch(frame: i, roi: clamped, mask: patchMask)
        }
    }

    // MARK: - Jumping Corner IDs & Companion Icons (Left + Above, Temporal Sequential Clustering)

    private struct JumpState { var cx: Double; var cy: Double; var items: [OCRDet] }

    private static func clusterJumpingStates(items: [OCRDet], W: Int, H: Int) -> [JumpState] {
        // Cluster strictly sequentially in time so A -> B -> A creates 3 distinct dwell segments
        // instead of merging both A segments across B's interval.
        let sorted = items.sorted { $0.frame < $1.frame }
        var states: [JumpState] = []
        let distThr = Double(max(W, H)) * 0.08
        for it in sorted {
            if let lastIdx = states.indices.last,
               hypot(it.cx - states[lastIdx].cx, it.cy - states[lastIdx].cy) < distThr {
                states[lastIdx].items.append(it)
                let cnt = Double(states[lastIdx].items.count)
                states[lastIdx].cx = states[lastIdx].items.map(\.cx).reduce(0, +) / cnt
                states[lastIdx].cy = states[lastIdx].items.map(\.cy).reduce(0, +) / cnt
            } else {
                states.append(JumpState(cx: it.cx, cy: it.cy, items: [it]))
            }
        }
        return states.filter { $0.items.count >= 2 }
    }

    private static func buildJumpingCornerMasks(store: MappedFrameStore, track: OverlayTrack, masks: WindowMasks) throws {
        let N = store.frameCount
        let W = store.width, H = store.height
        let states = clusterJumpingStates(items: track.items, W: W, H: H)
        guard !states.isEmpty else { return }

        for (idx, st) in states.enumerated() {
            try Task.checkCancellation()
            let fs = st.items.map(\.frame)
            let prevMax = idx == 0 ? 0 : (states[idx - 1].items.map(\.frame).max() ?? 0)
            let nextMin = idx == states.count - 1 ? (N - 1) : (states[idx + 1].items.map(\.frame).min() ?? (N - 1))
            let fStart = idx == 0 ? 0 : ((prevMax + (fs.min() ?? 0)) / 2 + 1)
            let fEnd = idx == states.count - 1 ? (N - 1) : (((fs.max() ?? N - 1) + nextMin) / 2)
            guard fStart <= fEnd else { continue }

            let bx0 = Int(st.items.map(\.x0).min() ?? 0)
            let by0 = Int(st.items.map(\.y0).min() ?? 0)
            let bx1 = Int(st.items.map(\.x1).max() ?? 0)
            let by1 = Int(st.items.map(\.y1).max() ?? 0)
            let bh = max(24, by1 - by0)

            let pureX0s: [Double] = st.items.map { it in
                let lead = it.text.trimmingCharacters(in: .whitespacesAndNewlines).first
                let hasB = lead.map { "●•·○◎⦿".contains($0) } ?? false
                return hasB ? (it.x0 + it.h * 1.35) : it.x0
            }
            let pureTextX0 = Int(percentile(pureX0s, 50).rounded())

            // Search both LEFT of text and ABOVE text (e.g. Douyin music-note icon above ID)
            let roi = ROI.clamped(
                x0: min(bx0, pureTextX0) - Int(Double(bh) * 2.6),
                y0: by0 - Int(Double(bh) * 2.5),
                x1: bx1 + Int(Double(bh) * 0.9),
                y1: by1 + Int(Double(bh) * 0.9),
                width: W, height: H
            )
            let sw = roi.w, sh = roi.h
            guard sw > 4 && sh > 4 else { continue }

            let actIdx = linspaceInts(fStart, fEnd, count: min(25, max(1, fEnd - fStart + 1)))
            let inactPool = (0..<N).filter { $0 < fStart - 2 || $0 > fEnd + 2 }
            guard inactPool.count >= 4 else { continue }
            let inactSample = linspaceInts(0, inactPool.count - 1, count: min(25, inactPool.count)).map { inactPool[$0] }

            let (medAct, actStd) = store.patchMedianAndStd(frames: actIdx, roi: roi)
            let (medClean, _) = store.patchMedianAndStd(frames: inactSample, roi: roi)

            let tbLocal = ROI.clamped(x0: pureTextX0 - roi.x0 - 6, y0: by0 - roi.y0 - 6,
                                      x1: bx1 - roi.x0 + 6, y1: by1 - roi.y0 + 6,
                                      width: sw, height: sh)
            let textStroke = detectBoxMask(medRGB: medAct, stdMap: actStd, otherMedRGB: medClean,
                                           w: sw, h: sh, textBox: tbLocal, dilatePx: 0)

            // Companion icon discovery: both left band and above band around the text column
            var diffImg = [Float](repeating: 0, count: sw * sh)
            var iconCand = [Bool](repeating: false, count: sw * sh)
            let iy0Left = max(0, (by0 - roi.y0) - Int(Double(bh) * 0.40))
            let iy1Left = min(sh, (by1 - roi.y0) + Int(Double(bh) * 0.40))
            let ix0Text = min(sw, max(0, pureTextX0 - roi.x0))
            let ix1Text = min(sw, max(0, bx1 - roi.x0))
            let iy0Text = min(sh, max(0, by0 - roi.y0))
            let aboveX0 = max(0, ix0Text - bh)
            let aboveX1 = min(sw, ix1Text + bh)
            let aboveY0 = max(0, iy0Text - Int(Double(bh) * 2.4))

            for y in 0..<sh {
                for x in 0..<sw {
                    let p = y * sw + x
                    let o = p * 3
                    let dm = max(abs(medAct[o] - medClean[o]),
                                 max(abs(medAct[o + 1] - medClean[o + 1]), abs(medAct[o + 2] - medClean[o + 2])))
                    diffImg[p] = dm
                    let inLeftBand = (y >= iy0Left && y < iy1Left && x < ix0Text)
                    let inAboveBand = (y >= aboveY0 && y < iy0Text && x >= aboveX0 && x < aboveX1)
                    if (inLeftBand || inAboveBand) && dm > 24.0 && actStd[p] < 16.0 {
                        iconCand[p] = true
                    }
                }
            }

            let dilCand = dilateBox(iconCand, w: sw, h: sh, k: 3)
            let cc = connectedComponents(mask: dilCand, w: sw, h: sh)
            var keepIcon = [Bool](repeating: false, count: sw * sh)
            for c in 1..<cc.count {
                let st = cc.stats[c]
                if st.area < 64 || st.area > (bh * bh * 5) { continue }
                if Double(st.w) > Double(bh) * 2.5 || Double(st.h) > Double(bh) * 2.2 { continue }
                if st.x0 == 0 && (st.x0 + st.w) < ix0Text - Int(Double(bh) * 0.8) { continue }
                if (st.x0 + st.w) >= sw - 1 && st.x0 >= ix1Text - 2 { continue }
                let ovX = min(st.x0 + st.w, tbLocal.x1 + Int(Double(bh) * 1.6)) - max(st.x0, tbLocal.x0 - Int(Double(bh) * 2.0))
                let ovY = min(st.y0 + st.h, tbLocal.y1 + 12) - max(st.y0, tbLocal.y0 - Int(Double(bh) * 2.3))
                if ovX > 0 && ovY > 0 {
                    for p in 0..<(sw * sh) where cc.labels[p] == Int32(c) { keepIcon[p] = true }
                }
            }

            var tight = [Bool](repeating: false, count: sw * sh)
            for p in 0..<(sw * sh) {
                tight[p] = textStroke[p] || (diffImg[p] > 18.0 && keepIcon[p])
            }
            tight = dilateEllipse(tight, w: sw, h: sh, k: 13)
            let tightIdx = (0..<(sw * sh)).filter { tight[$0] }
            guard !tightIdx.isEmpty else { continue }

            for i in 0..<N {
                try Task.checkCancellation()
                let pRGB = store.readRGBPatch(frame: i, roi: roi)
                guard pRGB.count == sw * sh * 3 else { continue }
                var sAct: Float = 0, sCln: Float = 0
                for p in tightIdx {
                    let o = p * 3
                    sAct += abs(Float(pRGB[o]) - medAct[o]) + abs(Float(pRGB[o + 1]) - medAct[o + 1]) + abs(Float(pRGB[o + 2]) - medAct[o + 2])
                    sCln += abs(Float(pRGB[o]) - medClean[o]) + abs(Float(pRGB[o + 1]) - medClean[o + 1]) + abs(Float(pRGB[o + 2]) - medClean[o + 2])
                }
                let denom = Float(tightIdx.count * 3)
                let dAct = sAct / denom
                let dCln = sCln / denom
                if dAct + 5.0 < dCln || (i >= fStart && i <= fEnd && dAct < dCln + 10.0) {
                    masks.orPatch(frame: i, roi: roi, mask: tight)
                }
            }
        }
    }

    // MARK: - Static Titles, Backing Plates (Capsules/Banners) & Unified Stroke Detector

    private static func buildStaticStrokeMasks(store: MappedFrameStore, staticRegions: [StaticRegion],
                                               sampleIndices: [Int], hasCameraMotion: Bool, masks: WindowMasks) throws {
        let N = store.frameCount
        let W = store.width, H = store.height
        let step = sampleIndices.count > 1 ? (sampleIndices[1] - sampleIndices[0]) : 1

        struct Seg { var text: String; var start: Int; var end: Int; var items: [OCRDet] }
        for r in staticRegions {
            try Task.checkCancellation()
            let items = r.items.sorted { $0.frame < $1.frame }
            var segs: [Seg] = []
            for it in items {
                if let last = segs.last, (it.frame - last.end <= step * 3) && textSim(it.text, last.text) >= 0.65 {
                    segs[segs.count - 1].items.append(it)
                    segs[segs.count - 1].end = it.frame
                } else {
                    segs.append(Seg(text: it.text, start: it.frame, end: it.frame, items: [it]))
                }
            }

            // When camera moves significantly across the window, verify whether a full-window static
            // region without backing plate actually tracks background texture (scene sign).
            if hasCameraMotion && segs.count == 1, let only = segs.first,
               only.start <= step && only.end >= N - 1 - step {
                let rawROI = ROI.clamped(x0: Int(r.x0) - 8, y0: Int(r.y0) - 8,
                                         x1: Int(r.x1) + 8, y1: Int(r.y1) + 8, width: W, height: H)
                if !rawROI.isEmpty,
                   !regionTextureLockedToStatic(store: store, roi: rawROI),
                   appearsToMoveWithBackground(store: store, roi: rawROI) {
                    continue
                }
            }

            for (sIdx, seg) in segs.enumerated() {
                try Task.checkCancellation()
                let rawX0 = seg.items.map(\.x0).min() ?? 0
                let rawY0 = seg.items.map(\.y0).min() ?? 0
                let rawX1 = seg.items.map(\.x1).max() ?? 0
                let rawY1 = seg.items.map(\.y1).max() ?? 0
                let midF = seg.items[seg.items.count / 2].frame
                let (ex0, ey0, ex1, ey1) = extendLargeBannerBox(store: store, frame: midF,
                                                                 x0: rawX0, y0: rawY0, x1: rawX1, y1: rawY1)
                let bh = max(18.0, ey1 - ey0)
                let padY = min(110, max(32, Int((bh * 1.45).rounded())))
                let padX = min(W / 3, max(160, max(Int((bh * 4.5).rounded()), Int(Double(W) * 0.28))))
                let roi = ROI.clamped(x0: Int(ex0) - padX, y0: Int(ey0) - padY,
                                      x1: Int(ex1) + padX, y1: Int(ey1) + padY, width: W, height: H)
                guard roi.w >= 4 && roi.h >= 4 else { continue }

                var f0 = max(0, seg.start - step)
                var f1 = min(N - 1, seg.end + step)
                if sIdx == 0 && seg.start <= step * 2 { f0 = 0 }
                if sIdx == segs.count - 1 && seg.end >= N - 1 - step * 2 { f1 = N - 1 }

                let sFrames = linspaceInts(seg.start, seg.end, count: min(20, max(1, seg.end - seg.start + 1)))
                let (med, stdMap) = store.patchMedianAndStd(frames: sFrames, roi: roi)

                let otherFrames = (0..<N).filter { $0 < f0 - 2 || $0 > f1 + 2 }
                let otherMed: [Float]?
                if otherFrames.count >= 5 {
                    let oSample = linspaceInts(0, otherFrames.count - 1, count: min(20, otherFrames.count)).map { otherFrames[$0] }
                    otherMed = store.patchMedianAndStd(frames: oSample, roi: roi).0
                } else {
                    otherMed = nil
                }

                let textBox = ROI.clamped(x0: Int(ex0) - roi.x0, y0: Int(ey0) - roi.y0,
                                          x1: Int(ex1) - roi.x0, y1: Int(ey1) - roi.y0,
                                          width: roi.w, height: roi.h)
                let strokeDilate = max(2, min(4, Int((bh * 0.09).rounded())))
                let tight = detectBoxMask(medRGB: med, stdMap: stdMap, otherMedRGB: otherMed,
                                          w: roi.w, h: roi.h, textBox: textBox, dilatePx: strokeDilate)
                let tightIdx = (0..<(roi.w * roi.h)).filter { tight[$0] }
                guard !tightIdx.isEmpty else { continue }

                // Expand frame span to catch fade-in/out or tail edge frames cleanly
                var activeStart = f0
                var activeEnd = f1
                let matchIdx = Array(stride(from: 0, to: tightIdx.count, by: max(1, tightIdx.count / 400)))
                func matchesSegTemplate(_ frameIdx: Int) -> Bool {
                    let cur = store.readRGBPatch(frame: frameIdx, roi: roi)
                    guard cur.count == roi.w * roi.h * 3 else { return false }
                    var diffMed: Float = 0
                    var diffOther: Float = 0
                    for idx in matchIdx {
                        let p = tightIdx[idx]
                        let o = p * 3
                        diffMed += abs(Float(cur[o]) - med[o]) + abs(Float(cur[o + 1]) - med[o + 1]) + abs(Float(cur[o + 2]) - med[o + 2])
                        if let otherMed {
                            diffOther += abs(Float(cur[o]) - otherMed[o]) + abs(Float(cur[o + 1]) - otherMed[o + 1]) + abs(Float(cur[o + 2]) - otherMed[o + 2])
                        }
                    }
                    let denom = Float(matchIdx.count * 3)
                    let mMean = diffMed / denom
                    if let otherMed {
                        _ = otherMed
                        let oMean = diffOther / denom
                        return mMean < 24.0 && mMean + 3.0 < oMean
                    }
                    return mMean < 24.0
                }

                while activeStart > 0 && (f0 - activeStart) < 6 && matchesSegTemplate(activeStart - 1) {
                    activeStart -= 1
                }
                while activeEnd < N - 1 && (activeEnd - f1) < 6 && matchesSegTemplate(activeEnd + 1) {
                    activeEnd += 1
                }

                for i in activeStart...activeEnd {
                    try Task.checkCancellation()
                    if i >= seg.start && i <= seg.end {
                        masks.orPatch(frame: i, roi: roi, mask: tight)
                    } else if matchesSegTemplate(i) {
                        masks.orPatch(frame: i, roi: roi, mask: tight)
                    }
                }
            }
        }
    }

    private static func regionTextureLockedToStatic(store: MappedFrameStore, roi: ROI) -> Bool {
        let N = store.frameCount
        guard N >= 4 else { return true }
        let p0 = store.readRGBPatch(frame: 0, roi: roi)
        let p1 = store.readRGBPatch(frame: N - 1, roi: roi)
        guard p0.count == p1.count, !p0.isEmpty else { return true }
        var sum = 0
        for i in stride(from: 0, to: p0.count, by: 3) {
            sum += abs(Int(p0[i]) - Int(p1[i]))
        }
        return (Double(sum) / Double(p0.count / 3)) < 10.0
    }

    private static func appearsToMoveWithBackground(store: MappedFrameStore, roi: ROI) -> Bool {
        let N = store.frameCount
        guard N >= 6, roi.w >= 16, roi.h >= 16 else { return false }
        let p0 = store.readRGBPatch(frame: 0, roi: roi)
        let p1 = store.readRGBPatch(frame: min(N - 1, 5), roi: roi)
        guard p0.count == p1.count else { return false }
        var diff = 0
        for i in stride(from: 0, to: p0.count, by: 3) {
            diff += abs(Int(p0[i]) - Int(p1[i]))
        }
        return (Double(diff) / Double(p0.count / 3)) > 22.0
    }

    // MARK: - Unified Backing-Plate + Multi-Color/Dark/Light Stroke Mask Detector (Shared)

    /// Detects both subtitle/banner backing plates (solid/translucent dark, white, or colored rounded bars +
    /// borders/shadows) and bare glyphs (white, thick bold black without hollow cores, colored, and outlined).
    /// NEVER deletes backing plates via `pruneBorderCC`.
    static func detectBoxMask(medRGB: [Float], stdMap: [Float]?, otherMedRGB: [Float]?,
                              w: Int, h: Int, textBox: ROI, dilatePx: Int,
                              tightGlyphBounds: Bool = false) -> [Bool] {
        let count = w * h
        guard count > 0, medRGB.count == count * 3 else { return [Bool](repeating: false, count: max(0, count)) }
        let hasTemporalStd = (stdMap?.count == count)
        let effectiveStd = stdMap ?? [Float](repeating: 0, count: count)

        var gray = [Float](repeating: 0, count: count)
        var sat = [UInt8](repeating: 0, count: count)
        var val = [UInt8](repeating: 0, count: count)
        for p in 0..<count {
            let o = p * 3
            let r = min(255, max(0, Int(medRGB[o].rounded())))
            let g = min(255, max(0, Int(medRGB[o + 1].rounded())))
            let b = min(255, max(0, Int(medRGB[o + 2].rounded())))
            gray[p] = 0.299 * Float(r) + 0.587 * Float(g) + 0.114 * Float(b)
            let mx = max(r, max(g, b)), mn = min(r, min(g, b))
            val[p] = UInt8(mx)
            sat[p] = mx > 0 ? UInt8((255 * (mx - mn)) / mx) : 0
        }
        let grad = sobelMagnitude(gray, w: w, h: h)

        // Outer clean border background reference (4px ring at searchROI perimeter)
        var bgRs: [Double] = [], bgGs: [Double] = [], bgBs: [Double] = [], bgGrays: [Double] = []
        bgRs.reserveCapacity(8 * (w + h)); bgGs.reserveCapacity(8 * (w + h))
        bgBs.reserveCapacity(8 * (w + h)); bgGrays.reserveCapacity(8 * (w + h))
        for y in 0..<h {
            for x in 0..<w where y < 4 || y >= h - 4 || x < 4 || x >= w - 4 {
                let p = y * w + x
                let o = p * 3
                bgRs.append(Double(medRGB[o]))
                bgGs.append(Double(medRGB[o + 1]))
                bgBs.append(Double(medRGB[o + 2]))
                bgGrays.append(Double(gray[p]))
            }
        }
        let bgR = Float(percentile(bgRs, 50))
        let bgG = Float(percentile(bgGs, 50))
        let bgB = Float(percentile(bgBs, 50))
        let bgMed = Float(percentile(bgGrays, 50))

        let tb = textBox.isEmpty ? ROI(x0: w / 6, y0: h / 4, x1: (w * 5) / 6, y1: (h * 3) / 4) : textBox
        let bh = max(12, tb.h), bw = max(12, tb.w)

        // ------------------------------------------------------------------
        // Path 1A: Temporal backing-plate detection (only when multi-frame stdMap confirms stasis)
        // ------------------------------------------------------------------
        var temporalPlateMask = [Bool](repeating: false, count: count)
        if hasTemporalStd, let otherMedRGB, otherMedRGB.count == count * 3 {
            var diffMap = [Float](repeating: 0, count: count)
            var borderDiffs: [Double] = []
            for p in 0..<count {
                let o = p * 3
                let dm = max(abs(medRGB[o] - otherMedRGB[o]),
                             max(abs(medRGB[o + 1] - otherMedRGB[o + 1]), abs(medRGB[o + 2] - otherMedRGB[o + 2])))
                diffMap[p] = dm
                let y = p / w, x = p - y * w
                if y < 3 || y >= h - 3 || x < 3 || x >= w - 3 {
                    borderDiffs.append(Double(dm))
                }
            }
            let bgDiffMed = Float(percentile(borderDiffs, 50))
            if bgDiffMed < 16.0 {
                let thr = max(Float(14.0), bgDiffMed + Float(10.0))
                var cand = [Bool](repeating: false, count: count)
                let padY = max(12, Int(Double(bh) * 1.1)), padX = max(16, Int(Double(bh) * 1.8))
                let bx0 = max(0, tb.x0 - padX), by0 = max(0, tb.y0 - padY)
                let bx1 = min(w, tb.x1 + padX), by1 = min(h, tb.y1 + padY)
                for y in by0..<by1 {
                    let row = y * w
                    for x in bx0..<bx1 {
                        let p = row + x
                        if diffMap[p] > thr && effectiveStd[p] < 24.0 { cand[p] = true }
                    }
                }
                let closed = morphCloseBox(cand, w: w, h: h, k: 5)
                let cc = connectedComponents(mask: closed, w: w, h: h)
                let maxPlateH = max(Int(Double(bh) * 2.2), bh + 44)
                let minTopY = max(0, tb.y0 - max(28, Int(Double(bh) * 0.95)))
                let maxBotY = min(h, tb.y1 + max(28, Int(Double(bh) * 0.95)))
                for c in 1..<cc.count {
                    let st = cc.stats[c]
                    let ovX = min(st.x0 + st.w, tb.x1 + 8) - max(st.x0, tb.x0 - 8)
                    let ovY = min(st.y0 + st.h, tb.y1 + 8) - max(st.y0, tb.y0 - 8)
                    let fillRatio = Double(st.area) / Double(max(1, st.w * st.h))
                    let fitsBandVertically = st.h <= maxPlateH && st.y0 >= minTopY && (st.y0 + st.h) <= maxBotY
                    let spansVertically = st.y0 <= tb.y0 + 6 && (st.y0 + st.h) >= tb.y1 - 6
                    let hasBarAspect = st.w >= st.h || bw <= bh * 2
                    if ovX > max(12, bw / 2) && ovY > max(6, bh / 3) &&
                       st.area >= max(80, (bw * bh) / 4) &&
                       fitsBandVertically && spansVertically && hasBarAspect && fillRatio >= 0.56 {
                        for p in 0..<count where cc.labels[p] == Int32(c) {
                            temporalPlateMask[p] = true
                        }
                    }
                }
            }
        }

        // ------------------------------------------------------------------
        // Path 1B: Spatial backing-plate / rounded-capsule detection (even if static all video!)
        // ------------------------------------------------------------------
        var spatialPlateMask = [Bool](repeating: false, count: count)
        if let plate = detectSpatialBackingPlate(medRGB: medRGB, gray: gray, grad: grad,
                                                 w: w, h: h, tb: tb, bgR: bgR, bgG: bgG, bgB: bgB,
                                                 tightGlyphBounds: tightGlyphBounds) {
            spatialPlateMask = plate
        }

        // ------------------------------------------------------------------
        // Path 2: Bare glyphs & strokes (white, bold dark w/ hole-fill, colored, shadows)
        // Strictly bounded inside `glyphROI` so padded context around `tb` NEVER leaks onto
        // adjacent faces, glasses, hair, clothing, AC louvers, or foreground props.
        // ------------------------------------------------------------------
        let glyphHPad = tightGlyphBounds ? min(8, max(3, bh / 6)) : min(22, max(8, bh / 2))
        let glyphVPad = tightGlyphBounds ? min(6, max(2, bh / 6)) : min(10, max(4, bh / 5))
        let glyphROI = ROI.clamped(x0: tb.x0 - glyphHPad, y0: tb.y0 - glyphVPad,
                                   x1: tb.x1 + glyphHPad, y1: tb.y1 + glyphVPad, width: w, height: h)
        let tbExpanded = ROI.clamped(x0: tb.x0 - 8, y0: tb.y0 - 4, x1: tb.x1 + 8, y1: tb.y1 + 4, width: w, height: h)
        @inline(__always)
        func inGlyphROI(_ x: Int, _ y: Int) -> Bool {
            x >= glyphROI.x0 && x < glyphROI.x1 && y >= glyphROI.y0 && y < glyphROI.y1
        }
        @inline(__always)
        func inTextBand(_ x: Int, _ y: Int) -> Bool {
            x >= tbExpanded.x0 && x < tbExpanded.x1 && y >= tbExpanded.y0 && y < tbExpanded.y1
        }
        @inline(__always)
        func inTightText(_ x: Int, _ y: Int) -> Bool {
            x >= tb.x0 - 2 && x < tb.x1 + 2 && y >= tb.y0 - 2 && y < tb.y1 + 2
        }

        var coloredRaw = [Bool](repeating: false, count: count)
        var whiteMidRaw = [Bool](repeating: false, count: count)
        var whitePeakRaw = [Bool](repeating: false, count: count)
        var darkCoreRaw = [Bool](repeating: false, count: count)

        let whiteThr = max(Float(172.0), bgMed + Float(32.0))
        let darkThr = min(Float(88.0), bgMed - Float(34.0))

        // Local max gradient within 1px (3x3) prevents sharp text outlines from bleeding into nearby smooth props/skin
        var nearGrad = [Float](repeating: 0, count: count)
        for y in glyphROI.y0..<glyphROI.y1 {
            let y0 = max(0, y - 1), y1 = min(h - 1, y + 1)
            for x in glyphROI.x0..<glyphROI.x1 {
                let x0 = max(0, x - 1), x1 = min(w - 1, x + 1)
                var mg: Float = 0
                for yy in y0...y1 {
                    let row = yy * w
                    for xx in x0...x1 {
                        let g = grad[row + xx]
                        if g > mg { mg = g }
                    }
                }
                nearGrad[y * w + x] = mg
            }
        }

        for y in glyphROI.y0..<glyphROI.y1 {
            let row = y * w
            for x in glyphROI.x0..<glyphROI.x1 {
                let p = row + x
                let o = p * 3
                let inside = inTextBand(x, y)
                let colDist = max(abs(medRGB[o] - bgR), max(abs(medRGB[o + 1] - bgG), abs(medRGB[o + 2] - bgB)))

                let highColorGlyph = sat[p] > 115 && val[p] > 175 && nearGrad[p] > 28.0
                let edgeColorGlyph = inside && grad[p] > 32.0 &&
                    ((sat[p] > 105 && val[p] > 168 && colDist > 45.0) || (colDist > 64.0 && grad[p] > 42.0))
                let isColored = highColorGlyph || edgeColorGlyph
                coloredRaw[p] = isColored

                whiteMidRaw[p] = (gray[p] > whiteThr && !isColored) ||
                    (inside && gray[p] > bgMed + 26.0 && grad[p] > 22.0 && !isColored)
                whitePeakRaw[p] = gray[p] > 228.0 && sat[p] < 45

                if inTightText(x, y) {
                    if (gray[p] < darkThr && colDist > 28.0 && nearGrad[p] > 28.0) || (gray[p] < 58.0 && grad[p] > 26.0) {
                        darkCoreRaw[p] = true
                    }
                } else if inGlyphROI(x, y) && gray[p] < min(Float(60.0), bgMed - Float(45.0)) && grad[p] > 40.0 {
                    darkCoreRaw[p] = true
                }
            }
        }

        // Only prune components touching outer searchROI edges when they are NOT inside a detected plate;
        // also reject large solid non-text colored foreground objects (e.g. colored clothing or moving props).
        let coloredNonBorder = pruneBorderCC(coloredRaw, w: w, h: h, minBorderPx: max(12, min(w, h) / 6))
        let coloredFill = filterNonTextSolidBlobs(coloredNonBorder, grad: grad,
                                                  stdMap: hasTemporalStd ? effectiveStd : nil,
                                                  tb: tb, w: w, h: h,
                                                  boxH: hasTemporalStd ? bh : min(bh, max(24, min(w, h) / 5)))
        let whiteMid = pruneBorderCC(whiteMidRaw, w: w, h: h, minBorderPx: max(12, min(w, h) / 6))
        let whitePeak = pruneBorderCC(whitePeakRaw, w: w, h: h, minBorderPx: max(14, min(w, h) / 5))

        // Prevent thick bold black characters from leaving hollow centers; reject giant dark clothing outside tb.
        // Crucially, suppress dark-ink capture whenever white/colored strokes dominate `tb` OR the surrounding
        // background is dark (hair, hoodie folds, or lip shadows behind white subtitles).
        var brightInsideCount = 0
        for y in tb.y0..<tb.y1 {
            let row = y * w
            for x in tb.x0..<tb.x1 {
                let p = row + x
                if whiteMid[p] || whitePeak[p] || coloredFill[p] { brightInsideCount += 1 }
            }
        }
        let tbPixelCount = max(1, tb.w * tb.h)
        let isBrightTextLine = (brightInsideCount * 100 >= tbPixelCount * 3)
        let allowDarkInk = !isBrightTextLine && (bgMed >= 95.0 || hasTemporalStd && otherMedRGB != nil)

        var darkText = [Bool](repeating: false, count: count)
        if allowDarkInk {
            let darkCloseK = hasTemporalStd ? max(3, min(9, (bh / 7) | 1)) : max(3, min(5, (min(w, h) / 45) | 1))
            let darkClosed = morphCloseBox(darkCoreRaw, w: w, h: h, k: darkCloseK)
            let darkCC = connectedComponents(mask: darkClosed, w: w, h: h)
            let maxDarkGlyphH = max(Double(bh) * 1.85, 64.0)
            for c in 1..<darkCC.count {
                let st = darkCC.stats[c]
                let touchesTopAndBot = (st.y0 <= 2 && st.y0 + st.h >= h - 2)
                let touchesExtremeLR = (st.x0 <= 2 && st.x0 + st.w >= w - 2)
                if touchesTopAndBot || touchesExtremeLR || Double(st.h) > maxDarkGlyphH {
                    continue
                }
                for p in 0..<count where darkCC.labels[p] == Int32(c) {
                    darkText[p] = true
                }
            }
            // Fill interior holes inside thick dark strokes
            darkText = fillSmallInteriorHoles(darkText, w: w, h: h, maxHoleArea: max(64, bh * bh / 2))
        }

        var hasPlate = false
        var plateMinX = w, plateMaxX = -1, plateMinY = h, plateMaxY = -1
        for y in 0..<h {
            let row = y * w
            for x in 0..<w {
                let p = row + x
                if temporalPlateMask[p] || spatialPlateMask[p] {
                    hasPlate = true
                    if x < plateMinX { plateMinX = x }; if x > plateMaxX { plateMaxX = x }
                    if y < plateMinY { plateMinY = y }; if y > plateMaxY { plateMaxY = y }
                }
            }
        }
        // Only apply large plate-edge dilation when a genuine backing plate is detected;
        // for bare glyphs without a plate, respect the caller's tight stroke radius so small
        // resolutions and adjacent moving objects suffer minimal collateral erosion.
        let nearScale = max(5, min(13, dilatePx * 2 + 1))
        let edgeScale = max(5, min(11, dilatePx * 2 - 1))

        var brightFill = [Bool](repeating: false, count: count)
        var brightOrDark = [Bool](repeating: false, count: count)
        for p in 0..<count {
            let bf = whiteMid[p] || whitePeak[p] || coloredFill[p]
            brightFill[p] = bf
            brightOrDark[p] = bf || darkText[p]
        }

        let nearBright = dilateEllipse(brightFill, w: w, h: h, k: nearScale)
        let nearStrokeEdge = dilateBox(brightOrDark, w: w, h: h, k: edgeScale)

        var strokeComb = [Bool](repeating: false, count: count)
        for p in 0..<count {
            let darkOutline = nearBright[p] && gray[p] < 98.0
            let strongEdge = grad[p] > 72.0 && nearStrokeEdge[p]
            let m = brightFill[p] || darkOutline || darkText[p] || strongEdge
            // Moving human hair / dark glasses have high temporal std (>= 24); require temporal stasis for dark ink
            strokeComb[p] = m && (effectiveStd[p] < 24.0 || (brightFill[p] && effectiveStd[p] < 36.0))
        }
        let strokeClosed = morphCloseBox(strokeComb, w: w, h: h, k: 3)
        let strokeCC = connectedComponents(mask: strokeClosed, w: w, h: h)
        var strokeClean = [Bool](repeating: false, count: count)
        for p in 0..<count {
            let lb = Int(strokeCC.labels[p])
            if lb > 0 && strokeCC.stats[lb].area >= 10 { strokeClean[p] = true }
        }

        // Merge plate masks (temporal OR spatial) with clean glyph strokes.
        // In manual selection mode (`tightGlyphBounds`) with a detected plate, trim isolated hoodie/lip
        // artifacts outside the plate bounds; in auto OCR mode, preserve all detected strokes across `tb`.
        // Note: Plate masks are NEVER passed through pruneBorderCC!
        var combined = [Bool](repeating: false, count: count)
        if hasPlate && tightGlyphBounds {
            let pX0 = max(0, plateMinX - 4), pX1 = min(w, plateMaxX + 5)
            let pY0 = max(0, plateMinY - 4), pY1 = min(h, plateMaxY + 5)
            for y in 0..<h {
                let row = y * w
                for x in 0..<w {
                    let p = row + x
                    let inPlateBand = (x >= pX0 && x < pX1 && y >= pY0 && y < pY1)
                    if temporalPlateMask[p] || spatialPlateMask[p] || (inPlateBand && strokeClean[p]) {
                        combined[p] = true
                    }
                }
            }
        } else {
            for p in 0..<count where temporalPlateMask[p] || spatialPlateMask[p] || strokeClean[p] {
                combined[p] = true
            }
        }

        let effectiveDilate = hasPlate ? max(min(dilatePx, 4), 3) : max(1, dilatePx)
        if effectiveDilate > 0 {
            combined = dilateEllipse(combined, w: w, h: h, k: effectiveDilate * 2 + 1)
        }
        return combined
    }

    /// Detects a geometric subtitle/banner backing plate (dark, translucent gray, white, or colored capsule)
    /// framing `tb` (full-width OR sub-width centered bar, with or without remaining glyphs, and even when
    /// one rail overlaps dark clothing) by locating paired straight horizontal boundary rails and verifying
    /// interior plate consistency + sharp outer border contrast.
    private static func detectSpatialBackingPlate(medRGB: [Float], gray: [Float], grad: [Float],
                                                  w: Int, h: Int, tb: ROI,
                                                  bgR: Float, bgG: Float, bgB: Float,
                                                  tightGlyphBounds: Bool) -> [Bool]? {
        let bh = max(12, tb.h), bw = max(12, tb.w)
        guard bw >= 24, h >= 16 else { return nil }

        // Test full span; only test sub-spans in manual box mode (`tightGlyphBounds`) where a wide
        // user-drawn box can enclose a narrower centered capsule without drowning it in wall pixels.
        var spans: [(Int, Int)] = []
        let fullS0 = max(2, tb.x0 + bw / 10), fullS1 = min(w - 2, tb.x1 - bw / 10)
        if fullS1 - fullS0 >= max(16, bw / 3) { spans.append((fullS0, fullS1)) }
        if tightGlyphBounds && bw >= 80 {
            let c0 = max(2, tb.x0 + bw / 4), c1 = min(w - 2, tb.x1 - bw / 4)
            if c1 - c0 >= 32 { spans.append((c0, c1)) }
            let m0 = max(2, tb.x0 + bw / 3), m1 = min(w - 2, tb.x1 - bw / 3)
            if m1 - m0 >= 32 { spans.append((m0, m1)) }
            let q0 = max(2, tb.x0 + (bw * 3) / 8), q1 = min(w - 2, tb.x1 - (bw * 3) / 8)
            if q1 - q0 >= 32 { spans.append((q0, q1)) }
            let l0 = max(2, tb.x0 + bw / 12), l1 = min(w - 2, tb.x0 + (bw * 6) / 10)
            if l1 - l0 >= 32 { spans.append((l0, l1)) }
            let r0 = max(2, tb.x0 + (bw * 4) / 10), r1 = min(w - 2, tb.x1 - bw / 12)
            if r1 - r0 >= 32 { spans.append((r0, r1)) }
        }
        guard !spans.isEmpty else { return nil }

        struct PlateCandidate {
            let leftX: Int, rightX: Int, topY: Int, botY: Int
            let pr: Float, pg: Float, pb: Float
            let score: Double
        }

        // In auto OCR mode (`!tightGlyphBounds`), the backing bar wraps OUTSIDE `tb`'s text glyphs;
        // never let rail search dive deep inside `tb` where gaps between thick characters look like rails.
        let searchTopStart = max(3, tb.y0 - min(64, Int(Double(bh) * 1.15)))
        let searchTopEnd = tightGlyphBounds
            ? min(h - 4, tb.y0 + max(8, Int(Double(bh) * 0.42)))
            : min(h - 4, tb.y0 + min(6, max(2, bh / 8)))
        let searchBotStart = tightGlyphBounds
            ? max(3, tb.y1 - max(8, Int(Double(bh) * 0.42)))
            : max(3, tb.y1 - min(6, max(2, bh / 8)))
        let searchBotEnd = min(h - 4, tb.y1 + min(64, Int(Double(bh) * 1.15)))
        guard searchTopStart <= searchTopEnd, searchBotStart <= searchBotEnd else { return nil }

        var bestCand: PlateCandidate?

        for (sx0, sx1) in spans {
            let span = sx1 - sx0
            let py0 = max(0, tb.y0 - max(4, bh / 4))
            let py1 = min(h, tb.y1 + max(4, bh / 4))
            var bins: [Int: (cnt: Int, sumR: Float, sumG: Float, sumB: Float)] = [:]
            for y in py0..<py1 {
                let row = y * w
                for x in sx0..<sx1 {
                    let p = row + x
                    if grad[p] > 32.0 { continue }
                    let o = p * 3
                    let r = min(255, max(0, Int(medRGB[o])))
                    let g = min(255, max(0, Int(medRGB[o + 1])))
                    let b = min(255, max(0, Int(medRGB[o + 2])))
                    // Coarse 32-step bins prevent smooth/gradient dark capsules from splitting across bins
                    let key = ((r >> 5) << 6) | ((g >> 5) << 3) | (b >> 5)
                    var cur = bins[key] ?? (0, 0, 0, 0)
                    cur.cnt += 1
                    cur.sumR += Float(r); cur.sumG += Float(g); cur.sumB += Float(b)
                    bins[key] = cur
                }
            }
            guard let topBin = bins.values.max(by: { $0.cnt < $1.cnt }),
                  topBin.cnt >= max(24, (span * bh) / 10) else { continue }
            let pr = topBin.sumR / Float(topBin.cnt)
            let pg = topBin.sumG / Float(topBin.cnt)
            let pb = topBin.sumB / Float(topBin.cnt)
            let plateGray = 0.299 * pr + 0.587 * pg + 0.114 * pb
            let plateVsOuterDist = max(abs(pr - bgR), max(abs(pg - bgG), abs(pb - bgB)))

            func rowBoundaryScores(y: Int, goingInsideDown: Bool) -> (strong: Double, subtle: Double) {
                var strongHits = 0
                var subtleHits = 0
                var sameSignDarker = 0
                var sameSignBrighter = 0
                let stepPx = max(1, span / 80)
                var total = 0
                var x = sx0
                while x < sx1 {
                    let outY = goingInsideDown ? max(0, y - 3) : min(h - 1, y + 3)
                    let inY = goingInsideDown ? min(h - 1, y + 3) : max(0, y - 3)
                    let oOut = (outY * w + x) * 3
                    let oIn = (inY * w + x) * 3
                    let stepDiff = max(abs(medRGB[oIn] - medRGB[oOut]),
                                       max(abs(medRGB[oIn + 1] - medRGB[oOut + 1]),
                                           abs(medRGB[oIn + 2] - medRGB[oOut + 2])))
                    let inPlateDiff = max(abs(medRGB[oIn] - pr),
                                          max(abs(medRGB[oIn + 1] - pg), abs(medRGB[oIn + 2] - pb)))
                    let outPlateDiff = max(abs(medRGB[oOut] - pr),
                                           max(abs(medRGB[oOut + 1] - pg), abs(medRGB[oOut + 2] - pb)))
                    let gIn = gray[inY * w + x], gOut = gray[outY * w + x]
                    let darkenedInside = (gIn + 10.0 < gOut) && gIn < 65.0
                    if (stepDiff > 14.0 && inPlateDiff < 38.0 && outPlateDiff > inPlateDiff + 8.0) ||
                       (darkenedInside && inPlateDiff < 42.0) {
                        strongHits += 1
                    }
                    // Detect subtle straight horizontal step across dark clothing (e.g. hoodie under dark bar)
                    if inPlateDiff < 32.0 && (stepDiff >= 4.5 || grad[y * w + x] >= 7.0) {
                        subtleHits += 1
                        if gIn < gOut { sameSignDarker += 1 } else if gIn > gOut { sameSignBrighter += 1 }
                    }
                    total += 1
                    x += stepPx
                }
                guard total > 0 else { return (0, 0) }
                let strongSc = Double(strongHits) / Double(total)
                let signConsistent = Double(max(sameSignDarker, sameSignBrighter)) / Double(total)
                let subtleSc = max(strongSc, min(Double(subtleHits) / Double(total), signConsistent + 0.12))
                return (strongSc, subtleSc)
            }

            var bestTopY = -1, bestTopStrong = 0.0, bestTopSubtle = 0.0
            for y in searchTopStart...searchTopEnd {
                let (st, sb) = rowBoundaryScores(y: y, goingInsideDown: true)
                let comb = st * 1.2 + sb * 0.4
                let bestComb = bestTopStrong * 1.2 + bestTopSubtle * 0.4
                if comb > bestComb {
                    bestTopStrong = st; bestTopSubtle = sb; bestTopY = y
                }
            }
            var bestBotY = -1, bestBotStrong = 0.0, bestBotSubtle = 0.0
            for y in searchBotStart...searchBotEnd {
                let (st, sb) = rowBoundaryScores(y: y, goingInsideDown: false)
                let comb = st * 1.2 + sb * 0.4
                let bestComb = bestBotStrong * 1.2 + bestBotSubtle * 0.4
                if comb > bestComb {
                    bestBotStrong = st; bestBotSubtle = sb; bestBotY = y
                }
            }

            let minStrong = min(bestTopStrong, bestBotStrong)
            let maxStrong = max(bestTopStrong, bestBotStrong)
            let avgStrong = 0.5 * (bestTopStrong + bestBotStrong)
            let oppSubtle = bestTopStrong >= bestBotStrong ? bestBotSubtle : bestTopSubtle
            let passesTwoSided = (minStrong >= 0.46 && avgStrong >= 0.54)
            let passesDarkSubtle = (plateGray < 68.0 && maxStrong >= 0.54 && oppSubtle >= 0.42)
            guard bestTopY >= 0, bestBotY > bestTopY, passesTwoSided || passesDarkSubtle else { continue }

            let plateH = bestBotY - bestTopY
            let minPlateH = tightGlyphBounds ? max(12, Int(Double(bh) * 0.30)) : max(12, bh - 4)
            guard plateH >= minPlateH,
                  plateH <= max(Int(Double(bh) * 2.5), bh + 80) else { continue }

            // Verify consistent plate interior color across horizontal center (excluding thick bright/colored glyph cores)
            let midY0 = min(h - 1, bestTopY + max(2, plateH / 5))
            let midY1 = max(midY0 + 1, bestBotY - max(2, plateH / 5))
            let midY = (bestTopY + bestBotY) / 2
            var midPlateHits = 0, midTotal = 0
            var plateOnlyDists: [Double] = []
            for ySample in Set([midY0, midY, midY1 - 1]) {
                for x in stride(from: sx0, to: sx1, by: max(1, span / 32)) {
                    let o = (ySample * w + x) * 3
                    let r = medRGB[o], g = medRGB[o + 1], b = medRGB[o + 2]
                    let d = max(abs(r - pr), max(abs(g - pg), abs(b - pb)))
                    let mx = max(r, max(g, b)), mn = min(r, min(g, b))
                    let pxSat = mx > 1 ? ((mx - mn) / mx) : 0
                    let looksLikeGlyph = grad[ySample * w + x] > 28.0 ||
                        (d > 55.0 && (mx > plateGray + 45.0 || pxSat > 0.35))
                    if d < 36.0 {
                        midPlateHits += 1
                        if grad[ySample * w + x] <= 24.0 { plateOnlyDists.append(Double(d)) }
                    } else if !looksLikeGlyph {
                        if grad[ySample * w + x] <= 24.0 { plateOnlyDists.append(Double(d)) }
                    }
                    midTotal += 1
                }
            }
            guard midTotal > 0, Double(midPlateHits) / Double(midTotal) >= 0.42 else { continue }
            if plateOnlyDists.count >= 6 && percentile(plateOnlyDists, 70) > 22.0 { continue }

            // Sweep horizontally across [bestTopY+2 ..< bestBotY-1] to locate rounded left & right capsule ends
            // (allowing interior glyph strokes inside tb while requiring both rail continuity and non-text plate fit).
            func hasRailStep(_ x: Int) -> Bool {
                let tOut = max(0, bestTopY - 3), tIn = min(h - 1, bestTopY + 3)
                let bOut = min(h - 1, bestBotY + 3), bIn = max(0, bestBotY - 3)
                let oTO = (tOut * w + x) * 3, oTI = (tIn * w + x) * 3
                let oBO = (bOut * w + x) * 3, oBI = (bIn * w + x) * 3
                let topStep = max(abs(medRGB[oTI] - medRGB[oTO]),
                                  max(abs(medRGB[oTI + 1] - medRGB[oTO + 1]), abs(medRGB[oTI + 2] - medRGB[oTO + 2])))
                let botStep = max(abs(medRGB[oBI] - medRGB[oBO]),
                                  max(abs(medRGB[oBI + 1] - medRGB[oBO + 1]), abs(medRGB[oBI + 2] - medRGB[oBO + 2])))
                return max(topStep, botStep) >= 6.0 || grad[bestTopY * w + x] >= 9.0 || grad[bestBotY * w + x] >= 9.0
            }
            let scanY0 = min(h - 1, bestTopY + 2)
            let scanY1 = max(scanY0 + 1, bestBotY - 1)
            func colColorFits(_ x: Int) -> Bool {
                var plateHits = 0, glyphSkips = 0, total = 0
                for y in scanY0..<scanY1 {
                    let p = y * w + x
                    let o = p * 3
                    let r = medRGB[o], g = medRGB[o + 1], b = medRGB[o + 2]
                    let dPlate = max(abs(r - pr), max(abs(g - pg), abs(b - pb)))
                    let mx = max(r, max(g, b)), mn = min(r, min(g, b))
                    let pxSat = mx > 1 ? ((mx - mn) / mx) : 0
                    if dPlate < 34.0 {
                        plateHits += 1
                    } else if x >= tb.x0 && x < tb.x1 &&
                              (grad[p] > 28.0 || mx > plateGray + 45.0 || pxSat > 0.35) {
                        glyphSkips += 1
                    }
                    total += 1
                }
                let effective = total - min(glyphSkips, (total * 2) / 3)
                return effective > 0 && (Double(plateHits + glyphSkips) / Double(total) >= 0.48) &&
                       (Double(plateHits) / Double(max(1, total)) >= 0.18)
            }
            func colMatchesPlate(_ x: Int) -> Bool {
                colColorFits(x) && hasRailStep(x)
            }

            // Allow bridging brief <=28px dark collar/strap crossings if rail step + plate color cleanly resume.
            let maxBridge = 28
            var leftX = sx0
            while leftX > 0 {
                if colMatchesPlate(leftX - 1) {
                    leftX -= 1
                } else if colColorFits(leftX - 1) {
                    var found = -1
                    for step in 2...maxBridge {
                        let cx = leftX - step
                        if cx < 0 || !colColorFits(cx) { break }
                        if hasRailStep(cx) { found = cx; break }
                    }
                    if found >= 0 { leftX = found } else { break }
                } else {
                    break
                }
            }
            var rightX = sx1
            while rightX < w {
                if colMatchesPlate(rightX) {
                    rightX += 1
                } else if colColorFits(rightX) {
                    var found = -1
                    for step in 1..<maxBridge {
                        let cx = rightX + step
                        if cx >= w || !colColorFits(cx) { break }
                        if hasRailStep(cx) { found = cx + 1; break }
                    }
                    if found >= 0 { rightX = found } else { break }
                } else {
                    break
                }
            }
            while leftX < rightX && !colMatchesPlate(leftX) { leftX += 1 }
            while rightX > leftX && !colMatchesPlate(rightX - 1) { rightX -= 1 }
            let plateW = rightX - leftX
            guard plateW >= max(36, plateH * 2) else { continue }
            if !tightGlyphBounds {
                let horizTol = max(10, bh / 3)
                guard leftX <= tb.x0 + horizTol && rightX >= tb.x1 - horizTol else { continue }
            }

            // Verify at least 2 of 4 immediate outer boundaries (top/bot/left/right) clearly contrast against plate
            func stripDiff(xs: Range<Int>, ys: Range<Int>) -> Double? {
                guard xs.lowerBound < xs.upperBound, ys.lowerBound < ys.upperBound else { return nil }
                var ds: [Double] = []
                for y in ys {
                    for x in stride(from: xs.lowerBound, to: xs.upperBound, by: max(1, (xs.upperBound - xs.lowerBound) / 24)) {
                        let o = (y * w + x) * 3
                        let d = max(abs(medRGB[o] - pr), max(abs(medRGB[o + 1] - pg), abs(medRGB[o + 2] - pb)))
                        ds.append(Double(d))
                    }
                }
                return ds.isEmpty ? nil : percentile(ds, 50)
            }
            var contrastEdges = 0
            if let dTop = stripDiff(xs: leftX..<rightX, ys: max(0, bestTopY - 8)..<max(1, bestTopY - 2)), dTop >= 18.0 { contrastEdges += 1 }
            if let dBot = stripDiff(xs: leftX..<rightX, ys: min(h - 1, bestBotY + 3)..<min(h, bestBotY + 9)), dBot >= 18.0 { contrastEdges += 1 }
            if let dLeft = stripDiff(xs: max(0, leftX - 10)..<max(1, leftX - 2), ys: bestTopY..<bestBotY), dLeft >= 18.0 { contrastEdges += 1 }
            if let dRight = stripDiff(xs: min(w - 1, rightX + 2)..<min(w, rightX + 10), ys: bestTopY..<bestBotY), dRight >= 18.0 { contrastEdges += 1 }
            if contrastEdges < 2 && plateVsOuterDist < 22.0 { continue }

            let candScore = Double(contrastEdges) * 2.0 + bestTopStrong + bestBotStrong + oppSubtle + Double(plateW) / Double(max(1, w))
            if bestCand == nil || candScore > bestCand!.score {
                bestCand = PlateCandidate(leftX: leftX, rightX: rightX, topY: bestTopY, botY: bestBotY,
                                          pr: pr, pg: pg, pb: pb, score: candScore)
            }
        }

        guard let best = bestCand else { return nil }

        // Step 4: Fill solid plate mask + capture colored rim/border (e.g. orange outline around black capsule)
        var mask = [Bool](repeating: false, count: w * h)
        let boxY0 = max(0, best.topY - 2), boxY1 = min(h, best.botY + 3)
        let boxX0 = max(0, best.leftX - 2), boxX1 = min(w, best.rightX + 2)
        for y in boxY0..<boxY1 {
            let row = y * w
            for x in boxX0..<boxX1 {
                let p = row + x
                let o = p * 3
                let dPlate = max(abs(medRGB[o] - best.pr), max(abs(medRGB[o + 1] - best.pg), abs(medRGB[o + 2] - best.pb)))
                let dOuter = max(abs(medRGB[o] - bgR), max(abs(medRGB[o + 1] - bgG), abs(medRGB[o + 2] - bgB)))
                let insideCore = (x >= best.leftX && x < best.rightX && y >= best.topY && y <= best.botY)
                let rimEdge = (y <= best.topY + 4 || y >= best.botY - 4 || x <= best.leftX + 5 || x >= best.rightX - 5) &&
                    (grad[p] > 16.0 || dOuter > 18.0)
                if insideCore || dPlate < 36.0 || rimEdge {
                    mask[p] = true
                }
            }
        }
        // Close interior glyphs & preserve solid rounded capsule
        mask = morphCloseBox(mask, w: w, h: h, k: 7)
        // Absorb immediate 4px rim right outside capsule (e.g. bright orange outline + anti-aliasing halo)
        let rim = dilateBox(mask, w: w, h: h, k: 9)
        for y in max(0, boxY0 - 5)..<min(h, boxY1 + 5) {
            let row = y * w
            for x in max(0, boxX0 - 5)..<min(w, boxX1 + 5) {
                let p = row + x
                if rim[p] && !mask[p] {
                    let o = p * 3
                    let dOuter = max(abs(medRGB[o] - bgR), max(abs(medRGB[o + 1] - bgG), abs(medRGB[o + 2] - bgB)))
                    if grad[p] > 16.0 || dOuter > 16.0 {
                        mask[p] = true
                    }
                }
            }
        }
        return mask.contains(true) ? mask : nil
    }

    private static func fillSmallInteriorHoles(_ mask: [Bool], w: Int, h: Int, maxHoleArea: Int) -> [Bool] {
        var inv = [Bool](repeating: false, count: w * h)
        for i in 0..<(w * h) { inv[i] = !mask[i] }
        let cc = connectedComponents(mask: inv, w: w, h: h)
        var out = mask
        for c in 1..<cc.count {
            let st = cc.stats[c]
            let touchesEdge = (st.x0 == 0 || st.y0 == 0 || st.x0 + st.w >= w || st.y0 + st.h >= h)
            if !touchesEdge && st.area <= maxHoleArea {
                for i in 0..<(w * h) where cc.labels[i] == Int32(c) { out[i] = true }
            }
        }
        return out
    }

    /// Rejects thick, solid non-text colored blobs (e.g. saturated clothing, fruit, or moving props)
    /// while retaining thin/hollow colored subtitle glyphs and small static corner-badge dots.
    private static func filterNonTextSolidBlobs(_ mask: [Bool], grad: [Float], stdMap: [Float]?,
                                                tb: ROI, w: Int, h: Int, boxH: Int) -> [Bool] {
        guard mask.contains(true) else { return mask }
        let cc = connectedComponents(mask: mask, w: w, h: h)
        let ek = max(9, min(23, max(boxH / 3, min(w, h) / 14)))
        let eroded = erodeBox(mask, w: w, h: h, k: ek)
        var coreCounts = [Int](repeating: 0, count: cc.count)
        var stdSums = [Float](repeating: 0, count: cc.count)
        for i in 0..<(w * h) {
            let lb = Int(cc.labels[i])
            if lb > 0 {
                if eroded[i] { coreCounts[lb] += 1 }
                if let stdMap { stdSums[lb] += stdMap[i] }
            }
        }
        var keepLabel = [Bool](repeating: true, count: cc.count)
        for c in 1..<cc.count {
            let st = cc.stats[c]
            let bboxArea = max(1, st.w * st.h)
            let fillRatio = Double(st.area) / Double(bboxArea)
            let coreRatio = Double(coreCounts[c]) / Double(max(1, st.area))
            let meanStd = stdMap != nil ? Double(stdSums[c]) / Double(max(1, st.area)) : 999.0
            let isSmallStaticCornerDot = stdMap != nil &&
                max(st.w, st.h) <= max(32, Int(Double(boxH) * 0.85)) &&
                st.x0 >= tb.x0 - 6 && st.x0 + st.w <= tb.x1 + 6 &&
                st.y0 >= tb.y0 - 6 && st.y0 + st.h <= tb.y1 + 6 &&
                meanStd < 16.0
            if !isSmallStaticCornerDot &&
               min(st.w, st.h) >= max(16, ek + 4) && coreRatio >= 0.18 && fillRatio >= 0.52 {
                keepLabel[c] = false
            }
        }
        var out = [Bool](repeating: false, count: w * h)
        for i in 0..<(w * h) {
            let lb = Int(cc.labels[i])
            if lb > 0 && keepLabel[lb] { out[i] = true }
        }
        return out
    }

    private static func pruneBorderCC(_ mask: [Bool], w: Int, h: Int, minBorderPx: Int) -> [Bool] {
        guard mask.contains(true) else { return mask }
        let cc = connectedComponents(mask: mask, w: w, h: h)
        var borderHits = [Int](repeating: 0, count: cc.count)
        for y in 0..<h {
            for x in 0..<w {
                if y < 2 || y >= h - 2 || x < 2 || x >= w - 2 {
                    let lb = Int(cc.labels[y * w + x])
                    if lb > 0 { borderHits[lb] += 1 }
                }
            }
        }
        var keep = [Bool](repeating: false, count: w * h)
        for i in 0..<(w * h) {
            let lb = Int(cc.labels[i])
            if lb > 0 && borderHits[lb] < minBorderPx { keep[i] = true }
        }
        return keep
    }

    // MARK: - Hybrid Restoration (Stage 0 Global Clean Ref + Stage 1 Donor + Multi-Tile 512 MI-GAN + Temporal Stabilization)

    /// Restores slant-aligned vertical high-frequency luminance detail (hair strands / vertical texture)
    /// across wide bottom subtitle bands using correlated clean top/bottom strips directly outside the hole.
    private static func restoreBottomVerticalTexture(
        resRGB: inout [UInt8],
        imgW: Int,
        imgH: Int,
        compMaskROI: [Bool],
        roi: ROI,
        hy0: Int,
        hy1: Int,
        hx0: Int,
        hx1: Int
    ) {
        let rh = hy1 - hy0
        guard rh >= 40 && hx1 > hx0 + 24, resRGB.count == imgW * imgH * 3 else { return }
        let yT0 = max(0, hy0 - 14), yT1 = max(0, hy0 - 2)
        let yB0 = min(imgH, hy1 + 2), yB1 = min(imgH, hy1 + 14)
        guard yT1 - yT0 >= 6 && yB1 - yB0 >= 6 else { return }

        let padX0 = max(0, hx0 - 24), padX1 = min(imgW, hx1 + 24)
        guard padX1 > padX0 else { return }

        func computeMeanRGBCols(_ y0: Int, _ y1: Int) -> ([Float], [Float], [Float]) {
            var rCol = [Float](repeating: 0, count: imgW)
            var gCol = [Float](repeating: 0, count: imgW)
            var bCol = [Float](repeating: 0, count: imgW)
            let yCnt = Float(max(1, y1 - y0))
            for x in padX0..<padX1 {
                var sr: Float = 0, sg: Float = 0, sb: Float = 0
                for y in y0..<y1 {
                    let go = (y * imgW + x) * 3
                    sr += Float(resRGB[go])
                    sg += Float(resRGB[go + 1])
                    sb += Float(resRGB[go + 2])
                }
                rCol[x] = sr / yCnt
                gCol[x] = sg / yCnt
                bCol[x] = sb / yCnt
            }
            if padX0 > 0 {
                let rL = rCol[padX0], gL = gCol[padX0], bL = bCol[padX0]
                for x in 0..<padX0 { rCol[x] = rL; gCol[x] = gL; bCol[x] = bL }
            }
            if padX1 < imgW {
                let rR = rCol[padX1 - 1], gR = gCol[padX1 - 1], bR = bCol[padX1 - 1]
                for x in padX1..<imgW { rCol[x] = rR; gCol[x] = gR; bCol[x] = bR }
            }
            return (rCol, gCol, bCol)
        }

        func boxSmooth1D(_ vals: [Float], radius: Int) -> [Float] {
            var out = [Float](repeating: 0, count: imgW)
            let inv = Float(1.0) / Float(2 * radius + 1)
            for x in 0..<imgW {
                var sum: Float = 0
                for dx in -radius...radius {
                    let sx = min(imgW - 1, max(0, x + dx))
                    sum += vals[sx]
                }
                out[x] = sum * inv
            }
            return out
        }

        var hairApplied = [Float](repeating: 0, count: imgW)
        if rh >= 54 {
            let yT0_10 = max(0, hy0 - 11), yT1_10 = max(0, hy0 - 1)
            let yB0_10 = min(imgH, hy1 + 1), yB1_10 = min(imgH, hy1 + 11)
            let yT0_4 = max(0, hy0 - 5), yT1_4 = max(0, hy0 - 1)
            let yB0_4 = min(imgH, hy1 + 1), yB1_4 = min(imgH, hy1 + 5)
            let nT = yT1_10 - yT0_10
            let nB = yB1_10 - yB0_10
            if nT >= 6 && nB >= 6 && (yT1_4 - yT0_4) >= 3 && (yB1_4 - yB0_4) >= 3 {
                let (t10R, t10G, t10B) = computeMeanRGBCols(yT0_10, yT1_10)
                let (b10R, b10G, b10B) = computeMeanRGBCols(yB0_10, yB1_10)
                let (t4R, t4G, t4B) = computeMeanRGBCols(yT0_4, yT1_4)
                let (b4R, b4G, b4B) = computeMeanRGBCols(yB0_4, yB1_4)
                let sT8R = boxSmooth1D(t10R, radius: 8), sT8G = boxSmooth1D(t10G, radius: 8), sT8B = boxSmooth1D(t10B, radius: 8)
                let sB8R = boxSmooth1D(b10R, radius: 8), sB8G = boxSmooth1D(b10G, radius: 8), sB8B = boxSmooth1D(b10B, radius: 8)
                var isHairCol = [Bool](repeating: false, count: imgW)
                for x in hx0..<hx1 {
                    var mCnt = 0
                    for y in hy0..<hy1 {
                        if compMaskROI[(y - roi.y0) * roi.w + (x - roi.x0)] { mCnt += 1 }
                    }
                    guard mCnt >= rh - 6 else { continue }
                    let sTL = 0.2126 * sT8R[x] + 0.7152 * sT8G[x] + 0.0722 * sT8B[x]
                    let sBL = 0.2126 * sB8R[x] + 0.7152 * sB8G[x] + 0.0722 * sB8B[x]
                    let sTRB = abs(sT8R[x] - sT8B[x])
                    let sBRB = abs(sB8R[x] - sB8B[x])
                    if sTL < 54.0 && sBL < 54.0 && abs(sTL - sBL) < 14.0 && sTRB < 32.0 && sBRB < 32.0 {
                        isHairCol[x] = true
                    }
                }
                var rawHairW = [Float](repeating: 0, count: imgW)
                var rx = hx0
                while rx < hx1 {
                    if !isHairCol[rx] { rx += 1; continue }
                    let r0 = rx
                    while rx < hx1 && isHairCol[rx] { rx += 1 }
                    if rx - r0 >= 24 {
                        let e0 = r0 + 3, e1 = rx - 3
                        if e1 > e0 {
                            for k in e0..<e1 { rawHairW[k] = 1.0 }
                        }
                    }
                }
                let hairW = boxSmooth1D(rawHairW, radius: 8)
                if hairW.contains(where: { $0 > 0.01 }) {
                    let lpTR = boxSmooth1D(t10R, radius: 10), lpTG = boxSmooth1D(t10G, radius: 10), lpTB = boxSmooth1D(t10B, radius: 10)
                    let lpBR = boxSmooth1D(b10R, radius: 10), lpBG = boxSmooth1D(b10G, radius: 10), lpBB = boxSmooth1D(b10B, radius: 10)
                    let smT4R = boxSmooth1D(t4R, radius: 10), smT4G = boxSmooth1D(t4G, radius: 10), smT4B = boxSmooth1D(t4B, radius: 10)
                    let smB4R = boxSmooth1D(b4R, radius: 10), smB4G = boxSmooth1D(b4G, radius: 10), smB4B = boxSmooth1D(b4B, radius: 10)
                    var hpTR = [Float](repeating: 0, count: imgW), hpTG = [Float](repeating: 0, count: imgW), hpTB = [Float](repeating: 0, count: imgW)
                    var hpBR = [Float](repeating: 0, count: imgW), hpBG = [Float](repeating: 0, count: imgW), hpBB = [Float](repeating: 0, count: imgW)
                    for x in padX0..<padX1 {
                        hpTR[x] = t4R[x] - smT4R[x]; hpTG[x] = t4G[x] - smT4G[x]; hpTB[x] = t4B[x] - smT4B[x]
                        hpBR[x] = b4R[x] - smB4R[x]; hpBG[x] = b4G[x] - smB4G[x]; hpBB[x] = b4B[x] - smB4B[x]
                    }
                    var topVR = [Float](repeating: 0, count: nT * imgW), topVG = [Float](repeating: 0, count: nT * imgW), topVB = [Float](repeating: 0, count: nT * imgW)
                    for k in 0..<nT {
                        let gRow = (yT0_10 + k) * imgW
                        let dRow = k * imgW
                        for x in padX0..<padX1 {
                            let go = (gRow + x) * 3
                            topVR[dRow + x] = Float(resRGB[go]) - t10R[x]
                            topVG[dRow + x] = Float(resRGB[go + 1]) - t10G[x]
                            topVB[dRow + x] = Float(resRGB[go + 2]) - t10B[x]
                        }
                    }
                    var botVR = [Float](repeating: 0, count: nB * imgW), botVG = [Float](repeating: 0, count: nB * imgW), botVB = [Float](repeating: 0, count: nB * imgW)
                    for k in 0..<nB {
                        let gRow = (yB0_10 + k) * imgW
                        let dRow = k * imgW
                        for x in padX0..<padX1 {
                            let go = (gRow + x) * 3
                            botVR[dRow + x] = Float(resRGB[go]) - b10R[x]
                            botVG[dRow + x] = Float(resRGB[go + 1]) - b10G[x]
                            botVB[dRow + x] = Float(resRGB[go + 2]) - b10B[x]
                        }
                    }
                    let hStep = 4
                    let hSamples = (hx1 - hx0 + hStep - 1) / hStep
                    if hSamples >= 1 {
                        var hShift = [Float](repeating: 0, count: hSamples)
                        var hMadW = [Float](repeating: 0, count: hSamples)
                        for sIdx in 0..<hSamples {
                            let cx = min(imgW - 1, hx0 + sIdx * hStep)
                            var bestMAD = Float.greatestFiniteMagnitude
                            var bestS = 0
                            for s in -16...16 {
                                var errSum: Float = 0
                                for dx in -12...12 {
                                    let sxT = min(imgW - 1, max(0, cx + dx))
                                    let sxB = min(imgW - 1, max(0, cx + s + dx))
                                    errSum += abs(t4R[sxT] - b4R[sxB]) + abs(t4G[sxT] - b4G[sxB]) + abs(t4B[sxT] - b4B[sxB])
                                }
                                let mad = errSum / Float(75.0)
                                if mad < bestMAD {
                                    bestMAD = mad
                                    bestS = s
                                }
                            }
                            hShift[sIdx] = Float(bestS)
                            hMadW[sIdx] = min(Float(1.0), max(Float(0.0), (Float(9.5) - bestMAD) / Float(3.5)))
                        }
                        var smHShift = hShift
                        var hWin: [Float] = []
                        hWin.reserveCapacity(5)
                        for sIdx in 0..<hSamples {
                            hWin.removeAll(keepingCapacity: true)
                            for k in -2...2 {
                                let idx = min(hSamples - 1, max(0, sIdx + k))
                                hWin.append(hShift[idx])
                            }
                            hWin.sort()
                            smHShift[sIdx] = hWin[hWin.count / 2]
                        }
                        var smHMadW = hMadW
                        if hSamples >= 2 {
                            for sIdx in 0..<hSamples {
                                let wL = hMadW[max(0, sIdx - 1)]
                                let wC = hMadW[sIdx]
                                let wR = hMadW[min(hSamples - 1, sIdx + 1)]
                                smHMadW[sIdx] = 0.25 * wL + 0.5 * wC + 0.25 * wR
                            }
                        }
                        var topEdgeR = [Float](repeating: 0, count: imgW), topEdgeG = [Float](repeating: 0, count: imgW), topEdgeB = [Float](repeating: 0, count: imgW)
                        var botEdgeR = [Float](repeating: 0, count: imgW), botEdgeG = [Float](repeating: 0, count: imgW), botEdgeB = [Float](repeating: 0, count: imgW)
                        let yTopEdge = max(0, hy0 - 1)
                        let yBotEdge = min(imgH - 1, hy1)
                        for x in padX0..<padX1 {
                            let goT = (yTopEdge * imgW + x) * 3
                            topEdgeR[x] = Float(resRGB[goT]); topEdgeG[x] = Float(resRGB[goT + 1]); topEdgeB[x] = Float(resRGB[goT + 2])
                            let goB = (yBotEdge * imgW + x) * 3
                            botEdgeR[x] = Float(resRGB[goB]); botEdgeG[x] = Float(resRGB[goB + 1]); botEdgeB[x] = Float(resRGB[goB + 2])
                        }
                        let periodT = 2 * nT - 2
                        let periodB = 2 * nB - 2
                        for y in hy0..<hy1 {
                            let r = y - hy0
                            let fy = (Float(r) + 0.5) / Float(rh)
                            let iy = 1.0 - fy
                            let vGain = min(Float(1.40), Float(1.0) / sqrt(max(Float(0.48), iy * iy + fy * fy + Float(0.55) * fy * iy)))
                            let pTopRaw = r % periodT
                            let pTop = pTopRaw < nT ? pTopRaw : (periodT - pTopRaw)
                            let pBotRaw = r % periodB
                            let pBot = pBotRaw < nB ? pBotRaw : (periodB - pBotRaw)
                            let rOff = (y - roi.y0) * roi.w - roi.x0
                            let gRow = y * imgW
                            let topVRow = pTop * imgW
                            let botVRow = pBot * imgW
                            for x in hx0..<hx1 where compMaskROI[rOff + x] && hairW[x] > 0.01 {
                                let pos = Float(x - hx0) / Float(hStep)
                                let s0 = min(hSamples - 1, Int(pos))
                                let s1 = min(hSamples - 1, s0 + 1)
                                let tf = pos - Float(s0)
                                let sh = (1.0 - tf) * smHShift[s0] + tf * smHShift[s1]
                                let mw = (1.0 - tf) * smHMadW[s0] + tf * smHMadW[s1]
                                let alpha = Float(0.95) * hairW[x] * mw
                                guard alpha > 0.01 else { continue }
                                if alpha > hairApplied[x] { hairApplied[x] = alpha }
                                let xt = min(Float(imgW - 2), max(Float(0), Float(x) - fy * sh))
                                let xb = min(Float(imgW - 2), max(Float(0), Float(x) + iy * sh))
                                let xti = Int(xt), xtf = xt - Float(xti)
                                let xbi = Int(xb), xbf = xb - Float(xbi)
                                let lpTRv = (1.0 - xtf) * lpTR[xti] + xtf * lpTR[xti + 1]
                                let lpTGv = (1.0 - xtf) * lpTG[xti] + xtf * lpTG[xti + 1]
                                let lpTBv = (1.0 - xtf) * lpTB[xti] + xtf * lpTB[xti + 1]
                                let lpBRv = (1.0 - xbf) * lpBR[xbi] + xbf * lpBR[xbi + 1]
                                let lpBGv = (1.0 - xbf) * lpBG[xbi] + xbf * lpBG[xbi + 1]
                                let lpBBv = (1.0 - xbf) * lpBB[xbi] + xbf * lpBB[xbi + 1]
                                let hpTRv = (1.0 - xtf) * hpTR[xti] + xtf * hpTR[xti + 1]
                                let hpTGv = (1.0 - xtf) * hpTG[xti] + xtf * hpTG[xti + 1]
                                let hpTBv = (1.0 - xtf) * hpTB[xti] + xtf * hpTB[xti + 1]
                                let hpBRv = (1.0 - xbf) * hpBR[xbi] + xbf * hpBR[xbi + 1]
                                let hpBGv = (1.0 - xbf) * hpBG[xbi] + xbf * hpBG[xbi + 1]
                                let hpBBv = (1.0 - xbf) * hpBB[xbi] + xbf * hpBB[xbi + 1]
                                let vgR = iy * topVR[topVRow + xti] + fy * botVR[botVRow + xbi]
                                let vgG = iy * topVG[topVRow + xti] + fy * botVG[botVRow + xbi]
                                let vgB = iy * topVB[topVRow + xti] + fy * botVB[botVRow + xbi]
                                var synR = (iy * lpTRv + fy * lpBRv) + (iy * hpTRv + fy * hpBRv) * vGain + Float(0.70) * vgR
                                var synG = (iy * lpTGv + fy * lpBGv) + (iy * hpTGv + fy * hpBGv) * vGain + Float(0.70) * vgG
                                var synB = (iy * lpTBv + fy * lpBBv) + (iy * hpTBv + fy * hpBBv) * vGain + Float(0.70) * vgB
                                if r < 3 {
                                    let bF = Float(r + 1) / Float(4.0)
                                    synR = (1.0 - bF) * topEdgeR[x] + bF * synR
                                    synG = (1.0 - bF) * topEdgeG[x] + bF * synG
                                    synB = (1.0 - bF) * topEdgeB[x] + bF * synB
                                } else if rh - 1 - r < 3 {
                                    let bF = Float(rh - r) / Float(4.0)
                                    synR = (1.0 - bF) * botEdgeR[x] + bF * synR
                                    synG = (1.0 - bF) * botEdgeG[x] + bF * synG
                                    synB = (1.0 - bF) * botEdgeB[x] + bF * synB
                                }
                                let go = (gRow + x) * 3
                                let outR = alpha * synR + (1.0 - alpha) * Float(resRGB[go])
                                let outG = alpha * synG + (1.0 - alpha) * Float(resRGB[go + 1])
                                let outB = alpha * synB + (1.0 - alpha) * Float(resRGB[go + 2])
                                resRGB[go] = UInt8(min(255, max(0, Int(outR + 0.5))))
                                resRGB[go + 1] = UInt8(min(255, max(0, Int(outG + 0.5))))
                                resRGB[go + 2] = UInt8(min(255, max(0, Int(outB + 0.5))))
                            }
                        }
                    }
                }
            }
        }

        let yM0 = hy0 + rh / 4, yM1 = max(yM0 + 1, hy1 - rh / 4)
        let (topRawR, topRawG, topRawB) = computeMeanRGBCols(yT0, yT1)
        let (botRawR, botRawG, botRawB) = computeMeanRGBCols(yB0, yB1)
        let (midRawR, midRawG, midRawB) = computeMeanRGBCols(yM0, yM1)
        let smTopR = boxSmooth1D(topRawR, radius: 12), smTopG = boxSmooth1D(topRawG, radius: 12), smTopB = boxSmooth1D(topRawB, radius: 12)
        let smBotR = boxSmooth1D(botRawR, radius: 12), smBotG = boxSmooth1D(botRawG, radius: 12), smBotB = boxSmooth1D(botRawB, radius: 12)
        let smMidR = boxSmooth1D(midRawR, radius: 12), smMidG = boxSmooth1D(midRawG, radius: 12), smMidB = boxSmooth1D(midRawB, radius: 12)

        var rawDCW = [Float](repeating: 0, count: imgW)
        for x in hx0..<hx1 {
            let smTopL = 0.2126 * smTopR[x] + 0.7152 * smTopG[x] + 0.0722 * smTopB[x]
            let smBotL = 0.2126 * smBotR[x] + 0.7152 * smBotG[x] + 0.0722 * smBotB[x]
            let smRB = max(abs(smTopR[x] - smTopB[x]), abs(smBotR[x] - smBotB[x]))
            if smTopL < 58.0 && smBotL < 58.0 && abs(smTopL - smBotL) < 12.0 && smRB < 30.0 {
                rawDCW[x] = 1.0
            }
        }
        let dcW = boxSmooth1D(rawDCW, radius: 8)
        let denomYDC = Float(max(1, rh - 1))
        for y in hy0..<hy1 {
            let fy = Float(y - hy0) / denomYDC
            let env = sin(Float.pi * fy)
            let dcGain = Float(0.90) * env
            let rOff = (y - roi.y0) * roi.w - roi.x0
            let gRow = y * imgW
            for x in hx0..<hx1 where compMaskROI[rOff + x] && dcW[x] > 0.01 {
                let wt = dcGain * dcW[x] * max(Float(0.0), Float(1.0) - hairApplied[x])
                let sagR = min(Float(6.0), max(Float(-6.0), 0.5 * (smTopR[x] + smBotR[x]) - smMidR[x]))
                let sagG = min(Float(6.0), max(Float(-6.0), 0.5 * (smTopG[x] + smBotG[x]) - smMidG[x]))
                let sagB = min(Float(6.0), max(Float(-6.0), 0.5 * (smTopB[x] + smBotB[x]) - smMidB[x]))
                let go = (gRow + x) * 3
                resRGB[go] = UInt8(min(255, max(0, Int(Float(resRGB[go]) + wt * sagR + 0.5))))
                resRGB[go + 1] = UInt8(min(255, max(0, Int(Float(resRGB[go + 1]) + wt * sagG + 0.5))))
                resRGB[go + 2] = UInt8(min(255, max(0, Int(Float(resRGB[go + 2]) + wt * sagB + 0.5))))
            }
        }

        func computeBands(_ y0: Int, _ y1: Int) -> ([Float], [Float]) {
            var meanRow = [Float](repeating: 0, count: imgW)
            var hpRow = [Float](repeating: 0, count: imgW)
            let yCnt = Float(max(1, y1 - y0))
            for x in padX0..<padX1 {
                var sumY: Float = 0
                for y in y0..<y1 {
                    let go = (y * imgW + x) * 3
                    sumY += 0.2126 * Float(resRGB[go]) + 0.7152 * Float(resRGB[go + 1]) + 0.0722 * Float(resRGB[go + 2])
                }
                meanRow[x] = sumY / yCnt
            }
            if padX0 > 0 {
                let vL = meanRow[padX0]
                for x in 0..<padX0 { meanRow[x] = vL }
            }
            if padX1 < imgW {
                let vR = meanRow[padX1 - 1]
                for x in padX1..<imgW { meanRow[x] = vR }
            }
            let rBox = 9
            let invBox = Float(1.0) / Float(2 * rBox + 1)
            for x in padX0..<padX1 {
                var bSum: Float = 0
                for dx in -rBox...rBox {
                    let sx = min(imgW - 1, max(0, x + dx))
                    bSum += meanRow[sx]
                }
                hpRow[x] = meanRow[x] - bSum * invBox
            }
            if padX0 > 0 {
                let hL = hpRow[padX0]
                for x in 0..<padX0 { hpRow[x] = hL }
            }
            if padX1 < imgW {
                let hR = hpRow[padX1 - 1]
                for x in padX1..<imgW { hpRow[x] = hR }
            }
            return (meanRow, hpRow)
        }

        let (meanTop, hpTop) = computeBands(yT0, yT1)
        let (meanBot, hpBot) = computeBands(yB0, yB1)
        let (_, hpMid) = computeBands(yM0, yM1)

        func highPass1D(_ raw: [Float]) -> [Float] {
            let sm = boxSmooth1D(raw, radius: 9)
            var hp = [Float](repeating: 0, count: imgW)
            for x in 0..<imgW { hp[x] = raw[x] - sm[x] }
            if padX0 > 0 {
                let hL = hp[padX0]
                for x in 0..<padX0 { hp[x] = hL }
            }
            if padX1 < imgW {
                let hR = hp[padX1 - 1]
                for x in padX1..<imgW { hp[x] = hR }
            }
            return hp
        }
        let hpTopR = highPass1D(topRawR), hpTopG = highPass1D(topRawG), hpTopB = highPass1D(topRawB)
        let hpBotR = highPass1D(botRawR), hpBotG = highPass1D(botRawG), hpBotB = highPass1D(botRawB)

        let step = 4
        let nSamples = (hx1 - hx0 + step - 1) / step
        guard nSamples >= 1 else { return }

        var rawShift = [Float](repeating: 0, count: nSamples)
        var rawGain = [Float](repeating: 0, count: nSamples)

        for sIdx in 0..<nSamples {
            let cx = min(imgW - 1, hx0 + sIdx * step)
            let wLo = max(0, cx - 20), wHi = min(imgW, cx + 20)
            let wCnt = Float(max(1, wHi - wLo))

            var sumT: Float = 0, sumT2: Float = 0
            var sumM: Float = 0, sumM2: Float = 0
            var avgMeanT: Float = 0, avgMeanB: Float = 0
            for x in wLo..<wHi {
                let ht = hpTop[x], hm = hpMid[x]
                sumT += ht; sumT2 += ht * ht
                sumM += hm; sumM2 += hm * hm
                avgMeanT += meanTop[x]
                avgMeanB += meanBot[x]
            }
            let stdTop = sqrt(max(Float(0), sumT2 / wCnt - (sumT / wCnt) * (sumT / wCnt)))
            let curStd = sqrt(max(Float(0), sumM2 / wCnt - (sumM / wCnt) * (sumM / wCnt)))
            avgMeanT /= wCnt
            avgMeanB /= wCnt
            let meanDiff = abs(avgMeanT - avgMeanB)

            var sumRBTop: Float = 0
            for y in yT0..<yT1 {
                let rowOff = y * imgW
                for x in wLo..<wHi {
                    let go = (rowOff + x) * 3
                    sumRBTop += abs(Float(resRGB[go]) - Float(resRGB[go + 2]))
                }
            }
            let avgRBTop = sumRBTop / max(Float(1.0), Float(yT1 - yT0) * wCnt)

            var bestCorr: Float = -1.0
            var bestS = 0
            var bestStdBot: Float = 0
            for shift in -20...20 {
                var dot: Float = 0, nB: Float = 0, sumB: Float = 0
                for x in wLo..<wHi {
                    let sx = min(imgW - 1, max(0, x + shift))
                    let hb = hpBot[sx]
                    dot += hpTop[x] * hb
                    nB += hb * hb
                    sumB += hb
                }
                let denom = sqrt(max(Float(1e-6), sumT2 * nB))
                let corr = dot / denom
                if corr > bestCorr {
                    bestCorr = corr
                    bestS = shift
                    bestStdBot = sqrt(max(Float(0), nB / wCnt - (sumB / wCnt) * (sumB / wCnt)))
                }
            }
            rawShift[sIdx] = Float(bestS)
            let refStd = 0.5 * (stdTop + bestStdBot)
            let minCorr: Float = (avgMeanT < 58.0 && avgMeanB < 58.0) ? 0.18 : 0.25
            if bestCorr >= minCorr && refStd >= 0.40 && curStd < refStd * 0.90 && meanDiff < 22.0 && avgRBTop < 36.0 && max(stdTop, bestStdBot) <= 3.0 * min(stdTop, bestStdBot) + 1.5 {
                let boost = min(Float(1.0), sqrt(max(Float(0.0), refStd * refStd - curStd * curStd)) / max(Float(0.25), refStd))
                let corrW = min(Float(1.0), (bestCorr - (minCorr - 0.05)) / 0.30)
                rawGain[sIdx] = boost * corrW
            } else {
                rawGain[sIdx] = 0
            }
        }

        var smShift = rawShift
        var winShift: [Float] = []
        winShift.reserveCapacity(5)
        for sIdx in 0..<nSamples {
            winShift.removeAll(keepingCapacity: true)
            for k in -2...2 {
                let idx = min(nSamples - 1, max(0, sIdx + k))
                winShift.append(rawShift[idx])
            }
            winShift.sort()
            smShift[sIdx] = winShift[winShift.count / 2]
        }

        var smGain = rawGain
        if nSamples >= 2 {
            for sIdx in 0..<nSamples {
                let gL = rawGain[max(0, sIdx - 1)]
                let gC = rawGain[sIdx]
                let gR = rawGain[min(nSamples - 1, sIdx + 1)]
                smGain[sIdx] = 0.25 * gL + 0.5 * gC + 0.25 * gR
            }
        }

        let denomY = Float(max(1, rh - 1))
        for y in hy0..<hy1 {
            let fy = Float(y - hy0) / denomY
            let env = min(Float(1.0), sin(Float.pi * fy) * Float(1.35))
            let rOff = (y - roi.y0) * roi.w - roi.x0
            let gRow = y * imgW
            for x in hx0..<hx1 where compMaskROI[rOff + x] {
                let pos = Float(x - hx0) / Float(step)
                let s0 = min(nSamples - 1, Int(pos))
                let s1 = min(nSamples - 1, s0 + 1)
                let tf = pos - Float(s0)
                let sh = (1.0 - tf) * smShift[s0] + tf * smShift[s1]
                let g = ((1.0 - tf) * smGain[s0] + tf * smGain[s1]) * max(Float(0.0), Float(1.0) - hairApplied[x])
                guard g > 0.01 else { continue }
                let xTop = min(imgW - 1, max(0, x - Int((fy * sh).rounded())))
                let xBot = min(imgW - 1, max(0, x + Int(((1.0 - fy) * sh).rounded())))
                let detR = (1.0 - fy) * hpTopR[xTop] + fy * hpBotR[xBot]
                let detG = (1.0 - fy) * hpTopG[xTop] + fy * hpBotG[xBot]
                let detB = (1.0 - fy) * hpTopB[xTop] + fy * hpBotB[xBot]
                let gainEnv = g * env
                let dR = min(Float(14.0), max(Float(-14.0), gainEnv * detR))
                let dG = min(Float(14.0), max(Float(-14.0), gainEnv * detG))
                let dB = min(Float(14.0), max(Float(-14.0), gainEnv * detB))
                let go = (gRow + x) * 3
                resRGB[go] = UInt8(min(255, max(0, Int(Float(resRGB[go]) + dR + 0.5))))
                resRGB[go + 1] = UInt8(min(255, max(0, Int(Float(resRGB[go + 1]) + dG + 0.5))))
                resRGB[go + 2] = UInt8(min(255, max(0, Int(Float(resRGB[go + 2]) + dB + 0.5))))
            }
        }
    }

    private struct BilinearScrimModel {
        let minX: Int
        let maxX: Int
        let minY: Int
        let maxY: Int
        let rC: (Double, Double, Double, Double)
        let gC: (Double, Double, Double, Double)
        let bC: (Double, Double, Double, Double)

        @inline(__always)
        func offsetAt(x: Int, y: Int) -> (Int, Int, Int) {
            let nx = (2.0 * Double(x - minX) / Double(max(1, maxX - minX))) - 1.0
            let ny = (2.0 * Double(y - minY) / Double(max(1, maxY - minY))) - 1.0
            let nxy = nx * ny
            let dr = rC.0 + rC.1 * nx + rC.2 * ny + rC.3 * nxy
            let dg = gC.0 + gC.1 * nx + gC.2 * ny + gC.3 * nxy
            let db = bC.0 + bC.1 * nx + bC.2 * ny + bC.3 * nxy
            return (
                min(55, max(-55, Int(dr.rounded()))),
                min(55, max(-55, Int(dg.rounded()))),
                min(55, max(-55, Int(db.rounded())))
            )
        }
    }

    private static func solveLinear4x4(_ aIn: [Double], _ bIn: [Double]) -> (Double, Double, Double, Double)? {
        var M = aIn
        var rhs = bIn
        for col in 0..<4 {
            var piv = col
            var best = abs(M[col * 4 + col])
            for r in (col + 1)..<4 where abs(M[r * 4 + col]) > best {
                best = abs(M[r * 4 + col]); piv = r
            }
            guard best > 1e-10 else { return nil }
            if piv != col {
                for c in col..<4 { M.swapAt(col * 4 + c, piv * 4 + c) }
                rhs.swapAt(col, piv)
            }
            let inv = 1.0 / M[col * 4 + col]
            for c in col..<4 { M[col * 4 + c] *= inv }
            rhs[col] *= inv
            for r in 0..<4 where r != col {
                let f = M[r * 4 + col]
                if f != 0 {
                    for c in col..<4 { M[r * 4 + c] -= f * M[col * 4 + c] }
                    rhs[r] -= f * rhs[col]
                }
            }
        }
        return (rhs[0], rhs[1], rhs[2], rhs[3])
    }

    private static func fitBilinearScrimModel(
        samples: [(x: Int, y: Int, dr: Double, dg: Double, db: Double)],
        minX: Int, maxX: Int, minY: Int, maxY: Int
    ) -> BilinearScrimModel {
        let spanX = Double(max(1, maxX - minX))
        let spanY = Double(max(1, maxY - minY))
        var mR = (0.0, 0.0, 0.0, 0.0), mG = (0.0, 0.0, 0.0, 0.0), mB = (0.0, 0.0, 0.0, 0.0)
        guard !samples.isEmpty else {
            return BilinearScrimModel(minX: minX, maxX: maxX, minY: minY, maxY: maxY, rC: mR, gC: mG, bC: mB)
        }

        func fitSubset(_ sub: [(x: Int, y: Int, dr: Double, dg: Double, db: Double)]) -> ((Double, Double, Double, Double), (Double, Double, Double, Double), (Double, Double, Double, Double)) {
            let n = Double(max(1, sub.count))
            let meanR = max(-55.0, min(55.0, sub.map(\.dr).reduce(0, +) / n))
            let meanG = max(-55.0, min(55.0, sub.map(\.dg).reduce(0, +) / n))
            let meanB = max(-55.0, min(55.0, sub.map(\.db).reduce(0, +) / n))
            var ata = [Double](repeating: 0, count: 16)
            var bR = [Double](repeating: 0, count: 4)
            var bG = [Double](repeating: 0, count: 4)
            var bB = [Double](repeating: 0, count: 4)
            for s in sub {
                let nx = (2.0 * Double(s.x - minX) / spanX) - 1.0
                let ny = (2.0 * Double(s.y - minY) / spanY) - 1.0
                let f = [1.0, nx, ny, nx * ny]
                for r in 0..<4 {
                    bR[r] += f[r] * s.dr
                    bG[r] += f[r] * s.dg
                    bB[r] += f[r] * s.db
                    for c in 0..<4 { ata[r * 4 + c] += f[r] * f[c] }
                }
            }
            let reg = max(0.5, Double(sub.count) * 0.02)
            ata[0] += 0.05; ata[5] += reg; ata[10] += reg; ata[15] += reg * 1.5
            let cR = solveLinear4x4(ata, bR) ?? (meanR, 0, 0, 0)
            let cG = solveLinear4x4(ata, bG) ?? (meanG, 0, 0, 0)
            let cB = solveLinear4x4(ata, bB) ?? (meanB, 0, 0, 0)
            return (cR, cG, cB)
        }

        (mR, mG, mB) = fitSubset(samples)
        if samples.count >= 24 {
            let model1 = BilinearScrimModel(minX: minX, maxX: maxX, minY: minY, maxY: maxY, rC: mR, gC: mG, bC: mB)
            let withErr = samples.map { s -> (item: (x: Int, y: Int, dr: Double, dg: Double, db: Double), err: Double) in
                let p = model1.offsetAt(x: s.x, y: s.y)
                let e = abs(s.dr - Double(p.0)) + abs(s.dg - Double(p.1)) + abs(s.db - Double(p.2))
                return (s, e)
            }.sorted { $0.err < $1.err }
            let keepCount = max(16, (withErr.count * 85) / 100)
            (mR, mG, mB) = fitSubset(withErr.prefix(keepCount).map(\.item))
        }
        return BilinearScrimModel(minX: minX, maxX: maxX, minY: minY, maxY: maxY, rC: mR, gC: mG, bC: mB)
    }

    private struct SlantRayFill {
        let bandROI: ROI
        let fillMask: [Bool]
        let origHoleMask: [Bool]
        let minX: Int
        let maxX: Int
        let minY: Int
        let maxY: Int
        let mKnots: [(x: Int, m: Double)]
        let maxAnchorY: Int
        let hairCut: Double
        let vertDelta: (Double, Double, Double)
        let grainDonor: TopBandDonorSnapshot?
        let grainDx: Int
        let grainDy: Int
        let grainScale: Float

        @inline(__always)
        func slopeAt(_ x: Int) -> Double {
            Self.evalKnotSlope(mKnots, x: x)
        }

        @inline(__always)
        static func evalKnotSlope(_ knots: [(x: Int, m: Double)], x: Int) -> Double {
            guard let first = knots.first else { return 0.0 }
            if knots.count == 1 || x <= first.x { return first.m }
            if let last = knots.last, x >= last.x { return last.m }
            for idx in 0..<(knots.count - 1) {
                let k0 = knots[idx], k1 = knots[idx + 1]
                if x <= k1.x {
                    let span = max(1, k1.x - k0.x)
                    let t = Double(x - k0.x) / Double(span)
                    return k0.m * (1.0 - t) + k1.m * t
                }
            }
            return knots.last?.m ?? 0.0
        }
    }

    private struct DeShadowModel {
        let bandROI: ROI
        let donor: TopBandDonorSnapshot
        let origHoleMask: [Bool]
        let actualUIMask: [Bool]
        let applyUIMask: [Bool]
        let cardLockRect: ROI?
        let dx: Int
        let dy: Int
        let gR: Float
        let gG: Float
        let gB: Float
        let sx0: Int
        let sx1: Int
        let sy0: Int
        let sy1: Int
        let ratioGrid: [Float]
        let gridW: Int
        let gridH: Int
        let cellSize: Int
    }

    @inline(__always)
    private static func sampleRGBBilinear(_ rgb: [UInt8], W: Int, H: Int, fx: Double, fy: Double) -> (Double, Double, Double) {
        let cx = min(Double(W - 1), max(0.0, fx))
        let cy = min(Double(H - 1), max(0.0, fy))
        let x0 = Int(floor(cx)), y0 = Int(floor(cy))
        let x1 = min(W - 1, x0 + 1), y1 = min(H - 1, y0 + 1)
        let tx = cx - Double(x0), ty = cy - Double(y0)
        let w00 = (1.0 - tx) * (1.0 - ty)
        let w10 = tx * (1.0 - ty)
        let w01 = (1.0 - tx) * ty
        let w11 = tx * ty
        let p00 = (y0 * W + x0) * 3
        let p10 = (y0 * W + x1) * 3
        let p01 = (y1 * W + x0) * 3
        let p11 = (y1 * W + x1) * 3
        let r = w00 * Double(rgb[p00]) + w10 * Double(rgb[p10]) + w01 * Double(rgb[p01]) + w11 * Double(rgb[p11])
        let g = w00 * Double(rgb[p00 + 1]) + w10 * Double(rgb[p10 + 1]) + w01 * Double(rgb[p01 + 1]) + w11 * Double(rgb[p11 + 1])
        let b = w00 * Double(rgb[p00 + 2]) + w10 * Double(rgb[p10 + 2]) + w01 * Double(rgb[p01 + 2]) + w11 * Double(rgb[p11 + 2])
        return (r, g, b)
    }

    private static func fitDirectionalSlantModel(
        bandROI: ROI, compMask: [Bool], origHoleMask: [Bool],
        bandPatchRGB: [UInt8], bw: Int, bh: Int,
        minX: Int, maxX: Int, minY: Int, maxY: Int, maxAnchorY: Int,
        grainDonor: TopBandDonorSnapshot? = nil, grainDx: Int = 0, grainDy: Int = 0, grainScale: Float = 1.0
    ) -> SlantRayFill? {
        guard minY >= 6, maxX - minX >= 24, maxY - minY >= 20 else { return nil }
        let yTop = max(4, minY - 12)
        let yBot = min(maxAnchorY - 2, maxY + 10)
        guard yBot > maxY else { return nil }

        var topLumas: [Double] = []
        topLumas.reserveCapacity(maxX - minX + 1)
        let topRow = yTop * bw
        for x in minX...maxX where !origHoleMask[topRow + x] {
            let o = (topRow + x) * 3
            let l = 0.299 * Double(bandPatchRGB[o]) + 0.587 * Double(bandPatchRGB[o + 1]) + 0.114 * Double(bandPatchRGB[o + 2])
            topLumas.append(l)
        }
        guard topLumas.count >= 12 else { return nil }
        topLumas.sort()
        let topP05 = topLumas[(topLumas.count * 5) / 100]
        let hairCut = max(0.0, min(68.0, topP05 - 32.0))

        @inline(__always)
        func isCleanInt(_ x: Int, _ y: Int) -> Bool {
            x >= 0 && x < bw && y >= 0 && y < bh && !origHoleMask[y * bw + x]
        }

        let spanX = Double(max(1, maxX - minX))
        let dy = Double(yBot - yTop)

        func evalSlant(_ m0: Double, _ m1: Double) -> (biasMAD: Double, corr: Double, vertDelta: (Double, Double, Double))? {
            var tVals: [(Double, Double, Double)] = []
            var bVals: [(Double, Double, Double)] = []
            var sTR = 0.0, sTG = 0.0, sTB = 0.0
            var sBR = 0.0, sBG = 0.0, sBB = 0.0
            for x in stride(from: minX, through: maxX, by: 4) {
                guard isCleanInt(x, yTop) else { continue }
                let u = Double(x - minX) / spanX
                let m = m0 * (1.0 - u) + m1 * u
                let bx = Double(x) + m * dy
                guard bx >= 2.0 && bx < Double(bw - 2) else { continue }
                let bxi = Int(bx.rounded())
                guard isCleanInt(bxi, yBot) else { continue }
                let tc = sampleRGBBilinear(bandPatchRGB, W: bw, H: bh, fx: Double(x), fy: Double(yTop))
                let bc = sampleRGBBilinear(bandPatchRGB, W: bw, H: bh, fx: bx, fy: Double(yBot))
                let dLuma = 0.299 * bc.0 + 0.587 * bc.1 + 0.114 * bc.2
                guard dLuma >= hairCut else { continue }
                tVals.append(tc); bVals.append(bc)
                sTR += tc.0; sTG += tc.1; sTB += tc.2
                sBR += bc.0; sBG += bc.1; sBB += bc.2
            }
            guard tVals.count >= 14 else { return nil }
            let n = Double(tVals.count)
            let mTR = sTR / n, mTG = sTG / n, mTB = sTB / n
            let mBR = sBR / n, mBG = sBG / n, mBB = sBB / n
            let dR = mBR - mTR, dG = mBG - mTG, dB = mBB - mTB
            let meanLT = (mTR + mTG + mTB) / 3.0
            let meanLB = (mBR + mBG + mBB) / 3.0

            var mad = 0.0
            var num = 0.0, denT = 0.0, denB = 0.0
            for i in 0..<tVals.count {
                mad += (abs((bVals[i].0 - dR) - tVals[i].0) +
                        abs((bVals[i].1 - dG) - tVals[i].1) +
                        abs((bVals[i].2 - dB) - tVals[i].2)) / 3.0
                let lt = (tVals[i].0 + tVals[i].1 + tVals[i].2) / 3.0 - meanLT
                let lb = (bVals[i].0 + bVals[i].1 + bVals[i].2) / 3.0 - meanLB
                num += lt * lb
                denT += lt * lt
                denB += lb * lb
            }
            let varT = denT / n, varB = denB / n
            let corr = (varT < 25.0 && varB < 25.0)
                ? 1.0
                : ((denT > 1e-4 && denB > 1e-4) ? (num / sqrt(denT * denB)) : 0.0)
            return (mad / n, corr, (dR, dG, dB))
        }

        var bestM0 = 0.0, bestM1 = 0.0, bestMAD = 1e9, bestCorr = -1.0
        var bestVertDelta = (0.0, 0.0, 0.0)
        for m0 in stride(from: -0.24, through: 0.28, by: 0.04) {
            for m1 in stride(from: -0.24, through: 0.28, by: 0.04) {
                if let r = evalSlant(m0, m1), r.biasMAD < bestMAD {
                    bestMAD = r.biasMAD; bestM0 = m0; bestM1 = m1
                    bestCorr = r.corr; bestVertDelta = r.vertDelta
                }
            }
        }
        guard bestMAD < 1e8 else { return nil }

        let c0 = bestM0, c1 = bestM1
        for m0 in stride(from: c0 - 0.04, through: c0 + 0.04, by: 0.01) {
            for m1 in stride(from: c1 - 0.04, through: c1 + 0.04, by: 0.01) {
                if let r = evalSlant(m0, m1), r.biasMAD < bestMAD {
                    bestMAD = r.biasMAD; bestM0 = m0; bestM1 = m1
                    bestCorr = r.corr; bestVertDelta = r.vertDelta
                }
            }
        }

        // Refine local fold slopes with piecewise linear knots so S-curved curtain pleats stay pixel-aligned
        let knotCount = min(9, max(3, (maxX - minX) / 48 + 1))
        var mKnots: [(x: Int, m: Double)] = []
        mKnots.reserveCapacity(knotCount)
        for kIdx in 0..<knotCount {
            let kx = knotCount == 1 ? (minX + maxX) / 2 : (minX + (kIdx * (maxX - minX)) / (knotCount - 1))
            let u = Double(kx - minX) / spanX
            let mLin = bestM0 * (1.0 - u) + bestM1 * u
            let wx0 = max(minX, kx - 55), wx1 = min(maxX, kx + 55)
            var bestLocalM = mLin
            var bestObj = 1e9
            for kStep in -12...12 {
                let dm = Double(kStep) * 0.005
                let mCand = mLin + dm
                var sumDR = 0.0, sumDG = 0.0, sumDB = 0.0
                var pairs: [(t: (Double, Double, Double), b: (Double, Double, Double))] = []
                pairs.reserveCapacity(40)
                for x in stride(from: wx0, through: wx1, by: 3) {
                    guard isCleanInt(x, yTop) else { continue }
                    let bx = Double(x) + mCand * dy
                    guard bx >= 2.0 && bx < Double(bw - 2) else { continue }
                    let bxi = Int(bx.rounded())
                    guard isCleanInt(bxi, yBot) else { continue }
                    let tc = sampleRGBBilinear(bandPatchRGB, W: bw, H: bh, fx: Double(x), fy: Double(yTop))
                    let bc = sampleRGBBilinear(bandPatchRGB, W: bw, H: bh, fx: bx, fy: Double(yBot))
                    let dLuma = 0.299 * bc.0 + 0.587 * bc.1 + 0.114 * bc.2
                    guard dLuma >= hairCut else { continue }
                    pairs.append((tc, bc))
                    sumDR += bc.0 - tc.0
                    sumDG += bc.1 - tc.1
                    sumDB += bc.2 - tc.2
                }
                guard pairs.count >= 8 else { continue }
                let pn = Double(pairs.count)
                let dR = sumDR / pn, dG = sumDG / pn, dB = sumDB / pn
                var mad = 0.0
                for pr in pairs {
                    mad += (abs((pr.b.0 - dR) - pr.t.0) +
                            abs((pr.b.1 - dG) - pr.t.1) +
                            abs((pr.b.2 - dB) - pr.t.2)) / 3.0
                }
                let obj = mad / pn + 25.0 * dm * dm
                if obj < bestObj {
                    bestObj = obj
                    bestLocalM = mCand
                }
            }
            mKnots.append((x: kx, m: bestLocalM))
        }

        // Verify side continuity on clean curtain borders alongside the title box
        var sideErrs: [Double] = []
        let sideXs = [max(4, minX - 8), max(4, minX - 4), min(bw - 5, maxX + 4), min(bw - 5, maxX + 8)]
        for sx in sideXs where isCleanInt(sx, yTop) {
            let m = SlantRayFill.evalKnotSlope(mKnots, x: sx)
            for sy in stride(from: minY + 10, to: maxY - 10, by: 8) {
                guard isCleanInt(sx, sy) else { continue }
                let gt = sampleRGBBilinear(bandPatchRGB, W: bw, H: bh, fx: Double(sx), fy: Double(sy))
                let gtLuma = 0.299 * gt.0 + 0.587 * gt.1 + 0.114 * gt.2
                guard gtLuma >= hairCut else { continue }
                let tx = Double(sx) - m * Double(sy - yTop)
                let bx = Double(sx) + m * Double(yBot - sy)
                guard tx >= 1.0 && tx < Double(bw - 1) && bx >= 1.0 && bx < Double(bw - 1) else { continue }
                guard isCleanInt(Int(tx.rounded()), yTop) && isCleanInt(Int(bx.rounded()), yBot) else { continue }
                let tc = sampleRGBBilinear(bandPatchRGB, W: bw, H: bh, fx: tx, fy: Double(yTop))
                let bc = sampleRGBBilinear(bandPatchRGB, W: bw, H: bh, fx: bx, fy: Double(yBot))
                let bLuma = 0.299 * bc.0 + 0.587 * bc.1 + 0.114 * bc.2
                guard bLuma >= hairCut else { continue }
                let t = Double(sy - yTop) / max(1.0, dy)
                let pr = (1.0 - t) * tc.0 + t * bc.0
                let pg = (1.0 - t) * tc.1 + t * bc.1
                let pb = (1.0 - t) * tc.2 + t * bc.2
                sideErrs.append((abs(gt.0 - pr) + abs(gt.1 - pg) + abs(gt.2 - pb)) / 3.0)
            }
        }
        sideErrs.sort()
        let sideTrimMAD: Double = {
            guard !sideErrs.isEmpty else { return 0.0 }
            let keep = max(1, (sideErrs.count * 80) / 100)
            return sideErrs.prefix(keep).reduce(0.0, +) / Double(keep)
        }()

        if sideErrs.count >= 12 {
            guard bestMAD < 13.5 && (bestCorr >= 0.72 || bestMAD < 6.5) && sideTrimMAD < 14.0 else { return nil }
        } else {
            guard bestMAD < 9.5 && (bestCorr >= 0.78 || bestMAD < 5.5) else { return nil }
        }

        return SlantRayFill(
            bandROI: bandROI, fillMask: compMask, origHoleMask: origHoleMask,
            minX: minX, maxX: maxX, minY: minY, maxY: maxY,
            mKnots: mKnots, maxAnchorY: maxAnchorY,
            hairCut: hairCut, vertDelta: bestVertDelta,
            grainDonor: grainDonor, grainDx: grainDx, grainDy: grainDy, grainScale: grainScale
        )
    }

    private static func applySlantRayFill(resRGB: inout [UInt8], origRGB: [UInt8], imgW: Int, fill: SlantRayFill) {
        let bw = fill.bandROI.w, bh = fill.bandROI.h
        guard bw > 0 && bh > 0, fill.fillMask.count == bw * bh, fill.origHoleMask.count == bw * bh else { return }

        let boxMaxY = min(fill.maxY, fill.maxAnchorY - 2)
        guard boxMaxY >= fill.minY else { return }

        let outPad = 8
        let ex0 = max(0, fill.minX - outPad), ex1 = min(bw - 1, fill.maxX + outPad)
        let ey0 = max(0, fill.minY - outPad)
        let ey1 = min(fill.maxAnchorY - 2, boxMaxY + outPad)
        guard ex1 >= ex0 && ey1 >= ey0 else { return }

        let roiW = ex1 - ex0 + 1, roiH = ey1 - ey0 + 1
        var distFromHole = [UInt8](repeating: UInt8.max, count: roiW * roiH)
        var bfsQueue: [Int] = []
        bfsQueue.reserveCapacity(roiW * roiH / 3)
        for ry in 0..<roiH {
            let y = ey0 + ry
            let lRow = y * bw
            let rRow = ry * roiW
            for rx in 0..<roiW {
                let x = ex0 + rx
                let lp = lRow + x
                if fill.fillMask[lp] || fill.origHoleMask[lp] {
                    let rp = rRow + rx
                    distFromHole[rp] = 0
                    bfsQueue.append(rp)
                }
            }
        }
        var bfsHead = 0
        while bfsHead < bfsQueue.count {
            let rp = bfsQueue[bfsHead]
            bfsHead += 1
            let d = distFromHole[rp]
            if d >= UInt8(outPad) { continue }
            let nd = d + 1
            let ry = rp / roiW, rx = rp - ry * roiW
            if rx > 0 { let np = rp - 1; if distFromHole[np] > nd { distFromHole[np] = nd; bfsQueue.append(np) } }
            if rx + 1 < roiW { let np = rp + 1; if distFromHole[np] > nd { distFromHole[np] = nd; bfsQueue.append(np) } }
            if ry > 0 { let np = rp - roiW; if distFromHole[np] > nd { distFromHole[np] = nd; bfsQueue.append(np) } }
            if ry + 1 < roiH { let np = rp + roiW; if distFromHole[np] > nd { distFromHole[np] = nd; bfsQueue.append(np) } }
        }

        let spanY = Double(max(1, boxMaxY - fill.minY))
        let maxCleanY = Double(fill.maxAnchorY - 1)
        let origH = max(fill.bandROI.y1, origRGB.count / max(1, imgW * 3))
        let gDonor = fill.grainDonor

        let cleanLimitY = min(bh, fill.maxAnchorY)
        var cleanMask = [Bool](repeating: false, count: bw * bh)
        for y in 0..<cleanLimitY {
            let row = y * bw
            let gRowOrig = (fill.bandROI.y0 + y) * imgW + fill.bandROI.x0
            for x in 0..<bw {
                let lp = row + x
                if !fill.origHoleMask[lp] {
                    let go = (gRowOrig + x) * 3
                    let r = Double(origRGB[go]), g = Double(origRGB[go + 1]), b = Double(origRGB[go + 2])
                    let l = 0.299 * r + 0.587 * g + 0.114 * b
                    let chroma = max(r, max(g, b)) - min(r, min(g, b))
                    if l < 247.0 || chroma > 10.0 { cleanMask[lp] = true }
                }
            }
        }

        @inline(__always)
        func isCleanPoint(_ fx: Double, _ fy: Double) -> Bool {
            guard fx >= 0.0 && fx < Double(bw) && fy >= 0.0 && fy < maxCleanY else { return false }
            let ix = min(bw - 1, max(0, Int(fx.rounded())))
            let iy = min(bh - 1, max(0, Int(fy.rounded())))
            return cleanMask[iy * bw + ix]
        }

        @inline(__always)
        func isHoleFreePoint(_ fx: Double, _ fy: Double) -> Bool {
            guard fx >= 0.0 && fx < Double(bw) && fy >= 0.0 && fy < maxCleanY else { return false }
            let ix = min(bw - 1, max(0, Int(fx.rounded())))
            let iy = min(bh - 1, max(0, Int(fy.rounded())))
            return !fill.origHoleMask[iy * bw + ix]
        }

        for ry in 0..<roiH {
            let y = ey0 + ry
            let lRow = y * bw
            let rRow = ry * roiW
            let gRow = (fill.bandROI.y0 + y) * imgW + fill.bandROI.x0

            for rx in 0..<roiW {
                let dHole = distFromHole[rRow + rx]
                guard dHole <= UInt8(outPad) else { continue }
                let x = ex0 + rx
                let lp = lRow + x
                let go = (gRow + x) * 3
                let m0 = fill.slopeAt(x)
                let xTopEst = Int((Double(x) - m0 * Double(max(0, y - fill.minY))).rounded())
                let m = fill.slopeAt(min(fill.maxX, max(fill.minX, xTopEst)))

                // Local per-line Ray UP: march along (-m, -1) until finding 12 consecutive clean pixels (skips hollow glyph interiors)
                var ux = Double(x), uy = min(Double(y), Double(fill.minY))
                var firstCleanX = ux, firstCleanY = uy
                var cleanRun = 0
                var foundLocalUp = false
                let maxStepsUp = max(1, y - max(0, fill.minY - 12))
                for s in 1...maxStepsUp {
                    let fx = Double(x) - m * Double(s)
                    let fy = Double(y) - Double(s)
                    if fx < 0.0 || fx >= Double(bw) || fy < 0.0 { break }
                    if isCleanPoint(fx, fy) {
                        if cleanRun == 0 { firstCleanX = fx; firstCleanY = fy }
                        cleanRun += 1
                        if cleanRun >= 12 {
                            ux = firstCleanX; uy = firstCleanY
                            foundLocalUp = true
                            break
                        }
                    } else {
                        cleanRun = 0
                    }
                }
                if !foundLocalUp {
                    let dyUpBase = max(0.0, Double(y) - Double(fill.minY))
                    ux = Double(x) - m * dyUpBase
                    uy = min(Double(y), Double(fill.minY))
                    if ux < 1.0 && abs(m) > 1e-4 {
                        let xSide = max(1.0, Double(min(x, fill.minX)) - 1.0)
                        ux = xSide
                        uy = min(Double(y), max(0.0, Double(y) - abs((Double(x) - xSide) / m)))
                    } else if ux >= Double(bw - 1) && abs(m) > 1e-4 {
                        let xSide = min(Double(bw - 2), Double(max(x, fill.maxX)) + 1.0)
                        ux = xSide
                        uy = min(Double(y), max(0.0, Double(y) - abs((Double(x) - xSide) / m)))
                    }
                    ux = min(Double(bw - 1), max(0.0, ux))
                }

                var uR = 0.0, uG = 0.0, uB = 0.0, sumUpY = 0.0, upCnt = 0
                func sampleUp(_ range: Range<Int>) {
                    for k in range {
                        let sx = ux - m * Double(k), sy = uy - Double(k)
                        guard isCleanPoint(sx, sy) else { continue }
                        let c = sampleRGBBilinear(origRGB, W: imgW, H: origH,
                                                  fx: Double(fill.bandROI.x0) + sx,
                                                  fy: Double(fill.bandROI.y0) + sy)
                        uR += c.0; uG += c.1; uB += c.2; sumUpY += sy; upCnt += 1
                    }
                }
                sampleUp(3..<7)
                if upCnt == 0 { sampleUp(1..<5) }
                if upCnt == 0 { sampleUp(0..<3) }
                if upCnt == 0 {
                    for k in 0..<8 {
                        let sx = ux - m * Double(k), sy = uy - Double(k)
                        guard isHoleFreePoint(sx, sy) else { continue }
                        let c = sampleRGBBilinear(origRGB, W: imgW, H: origH,
                                                  fx: Double(fill.bandROI.x0) + sx,
                                                  fy: Double(fill.bandROI.y0) + sy)
                        uR += c.0; uG += c.1; uB += c.2; sumUpY += sy; upCnt += 1
                    }
                }
                var meanUpY = uy
                var distUp = max(1.0, Double(y) - meanUpY)
                if upCnt > 0 {
                    uR /= Double(upCnt); uG /= Double(upCnt); uB /= Double(upCnt)
                    meanUpY = sumUpY / Double(upCnt)
                    distUp = max(1.0, Double(y) - meanUpY)
                }

                // Local per-line Ray DOWN: march along (+m, +1) strictly < maxCleanY until 12 consecutive clean pixels
                var dx2 = Double(x), dy2 = max(Double(y), Double(boxMaxY))
                var firstDnX = dx2, firstDnY = dy2
                var dnRun = 0
                var foundLocalDn = false
                let maxStepsDn = max(1, Int(maxCleanY) - y)
                for s in 1...maxStepsDn {
                    let fx = Double(x) + m * Double(s)
                    let fy = Double(y) + Double(s)
                    if fx < 0.0 || fx >= Double(bw) || fy >= maxCleanY { break }
                    if isCleanPoint(fx, fy) {
                        if dnRun == 0 { firstDnX = fx; firstDnY = fy }
                        dnRun += 1
                        if dnRun >= 12 {
                            dx2 = firstDnX; dy2 = firstDnY
                            foundLocalDn = true
                            break
                        }
                    } else {
                        dnRun = 0
                    }
                }
                if !foundLocalDn {
                    let dyDnBase = max(0.0, Double(boxMaxY) - Double(y))
                    dx2 = Double(x) + m * dyDnBase
                    dy2 = max(Double(y), Double(boxMaxY))
                    if dx2 < 1.0 && abs(m) > 1e-4 {
                        let xSide = max(1.0, Double(min(x, fill.minX)) - 1.0)
                        dx2 = xSide
                        dy2 = max(Double(y), min(maxCleanY - 1.0, Double(y) + abs((xSide - Double(x)) / m)))
                    } else if dx2 >= Double(bw - 1) && abs(m) > 1e-4 {
                        let xSide = min(Double(bw - 2), Double(max(x, fill.maxX)) + 1.0)
                        dx2 = xSide
                        dy2 = max(Double(y), min(maxCleanY - 1.0, Double(y) + abs((xSide - Double(x)) / m)))
                    }
                    dx2 = min(Double(bw - 1), max(0.0, dx2))
                }

                var dR = 0.0, dG = 0.0, dB = 0.0, sumDnY = 0.0, dnCnt = 0
                func sampleDn(_ range: Range<Int>) {
                    for k in range {
                        let sx = dx2 + m * Double(k), sy = dy2 + Double(k)
                        guard isCleanPoint(sx, sy) else { continue }
                        let c = sampleRGBBilinear(origRGB, W: imgW, H: origH,
                                                  fx: Double(fill.bandROI.x0) + sx,
                                                  fy: Double(fill.bandROI.y0) + sy)
                        dR += c.0; dG += c.1; dB += c.2; sumDnY += sy; dnCnt += 1
                    }
                }
                sampleDn(3..<7)
                if dnCnt == 0 { sampleDn(1..<5) }
                if dnCnt == 0 { sampleDn(0..<3) }
                if dnCnt == 0 {
                    for k in 0..<6 {
                        let sx = dx2 + m * Double(k), sy = dy2 + Double(k)
                        guard isHoleFreePoint(sx, sy) else { continue }
                        let c = sampleRGBBilinear(origRGB, W: imgW, H: origH,
                                                  fx: Double(fill.bandROI.x0) + sx,
                                                  fy: Double(fill.bandROI.y0) + sy)
                        dR += c.0; dG += c.1; dB += c.2; sumDnY += sy; dnCnt += 1
                    }
                }
                guard upCnt > 0 || dnCnt > 0 else { continue }

                var predR: Double
                var predG: Double
                var predB: Double
                if upCnt == 0 {
                    dR /= Double(dnCnt); dG /= Double(dnCnt); dB /= Double(dnCnt)
                    let meanDnY = sumDnY / Double(dnCnt)
                    let tBack = min(1.0, max(0.0, (meanDnY - Double(y)) / spanY))
                    predR = min(255.0, max(0.0, dR - tBack * fill.vertDelta.0))
                    predG = min(255.0, max(0.0, dG - tBack * fill.vertDelta.1))
                    predB = min(255.0, max(0.0, dB - tBack * fill.vertDelta.2))
                } else {
                    let tGlobal = min(1.0, max(0.0, (Double(y) - meanUpY) / spanY))
                    let p1R = uR + tGlobal * fill.vertDelta.0
                    let p1G = uG + tGlobal * fill.vertDelta.1
                    let p1B = uB + tGlobal * fill.vertDelta.2

                    var botW = 0.0
                    var p2R = p1R, p2G = p1G, p2B = p1B
                    if dnCnt > 0 {
                        dR /= Double(dnCnt); dG /= Double(dnCnt); dB /= Double(dnCnt)
                        let uLuma = 0.299 * uR + 0.587 * uG + 0.114 * uB
                        let dLuma = 0.299 * dR + 0.587 * dG + 0.114 * dB
                        let wHair = min(1.0, max(0.0, (dLuma - fill.hairCut) / 16.0))
                        let wDrop = min(1.0, max(0.0, (55.0 - (uLuma - dLuma)) / 20.0))
                        botW = min(wHair, wDrop)
                        let meanDnY = sumDnY / Double(dnCnt)
                        let distDn = max(1.0, meanDnY - Double(y))
                        let t = distUp / max(1.0, distUp + distDn)
                        p2R = (1.0 - t) * uR + t * dR
                        p2G = (1.0 - t) * uG + t * dG
                        p2B = (1.0 - t) * uB + t * dB
                    }

                    predR = min(255.0, max(0.0, botW * p2R + (1.0 - botW) * p1R))
                    predG = min(255.0, max(0.0, botW * p2G + (1.0 - botW) * p1G))
                    predB = min(255.0, max(0.0, botW * p2B + (1.0 - botW) * p1B))
                }

                let alpha: Float
                if dHole == 0 || fill.origHoleMask[lp] || fill.fillMask[lp] {
                    alpha = 1.0
                } else {
                    let ramp = 0.5 * (1.0 + cos(Double.pi * Double(dHole) / Double(outPad + 1)))
                    let origLuma = 0.299 * Double(origRGB[go]) + 0.587 * Double(origRGB[go + 1]) + 0.114 * Double(origRGB[go + 2])
                    let wHairOrig = min(1.0, max(0.0, (origLuma - fill.hairCut) / 14.0))
                    alpha = Float(ramp * wHairOrig)
                }
                guard alpha > 0.001 else { continue }

                if let gd = gDonor {
                    let nx = x + fill.grainDx, ny = y + fill.grainDy
                    if nx >= 0 && nx < gd.roi.w && ny >= 2 && ny < gd.roi.h - 2 {
                        let sp = ny * gd.roi.w + nx
                        if gd.shadowSafe[sp] {
                            let dRgb = gd.rgb
                            let dw = gd.roi.w
                            var sr: Float = 0, sg: Float = 0, sb: Float = 0
                            for ky in -2...2 {
                                let ko = ((ny + ky) * dw + nx) * 3
                                sr += Float(dRgb[ko]); sg += Float(dRgb[ko + 1]); sb += Float(dRgb[ko + 2])
                            }
                            let so = sp * 3
                            let sc = fill.grainScale
                            let hpR = Double(min(18.0, max(-18.0, (Float(dRgb[so]) - sr * 0.2) * sc))) * 0.85
                            let hpG = Double(min(18.0, max(-18.0, (Float(dRgb[so + 1]) - sg * 0.2) * sc))) * 0.85
                            let hpB = Double(min(18.0, max(-18.0, (Float(dRgb[so + 2]) - sb * 0.2) * sc))) * 0.85
                            predR = min(255.0, max(0.0, predR + hpR))
                            predG = min(255.0, max(0.0, predG + hpG))
                            predB = min(255.0, max(0.0, predB + hpB))
                        }
                    }
                }

                if alpha >= 0.999 {
                    resRGB[go] = UInt8(predR.rounded())
                    resRGB[go + 1] = UInt8(predG.rounded())
                    resRGB[go + 2] = UInt8(predB.rounded())
                } else {
                    let inv = 1.0 - alpha
                    resRGB[go] = UInt8(min(255, max(0, Int((alpha * Float(predR) + inv * Float(origRGB[go])) + 0.5))))
                    resRGB[go + 1] = UInt8(min(255, max(0, Int((alpha * Float(predG) + inv * Float(origRGB[go + 1])) + 0.5))))
                    resRGB[go + 2] = UInt8(min(255, max(0, Int((alpha * Float(predB) + inv * Float(origRGB[go + 2])) + 0.5))))
                }
            }
        }
    }

    private static func fitMultiplicativeDeShadow(
        bandROI: ROI,
        origHoleMask: [Bool],
        bandRGB: [UInt8],
        donors: [TopBandDonorSnapshot],
        protectedUI: ROI?,
        minX: Int,
        maxX: Int,
        minY: Int,
        maxY: Int,
        hint: (donorIdx: Int, dx: Int, dy: Int)?
    ) -> (model: DeShadowModel, hintOut: (donorIdx: Int, dx: Int, dy: Int))? {
        guard !donors.isEmpty else { return nil }
        let bw = bandROI.w, bh = bandROI.h
        guard bw > 32 && bh > 32, bandRGB.count == bw * bh * 3, origHoleMask.count == bw * bh else { return nil }

        let holeDil = dilateBox(origHoleMask, w: bw, h: bh, k: 5)

        @inline(__always)
        func luma(_ arr: [UInt8], _ o: Int) -> Double {
            0.299 * Double(arr[o]) + 0.587 * Double(arr[o + 1]) + 0.114 * Double(arr[o + 2])
        }

        @inline(__always)
        func inProtectedUI(_ x: Int, _ y: Int, pad: Int = 4) -> Bool {
            guard let ui = protectedUI, !ui.isEmpty else { return false }
            return x >= ui.x0 - pad && x < ui.x1 + pad && y >= ui.y0 - pad && y < ui.y1 + pad
        }

        var rawWhite = [Bool](repeating: false, count: bw * bh)
        for y in 0..<bh {
            let row = y * bw
            for x in 0..<bw {
                let lp = row + x
                if !origHoleMask[lp] {
                    let o = lp * 3
                    let r = Double(bandRGB[o]), g = Double(bandRGB[o + 1]), b = Double(bandRGB[o + 2])
                    let l = 0.299 * r + 0.587 * g + 0.114 * b
                    let chroma = max(r, max(g, b)) - min(r, min(g, b))
                    if l >= 244.0 && chroma <= 12.0 { rawWhite[lp] = true }
                }
            }
        }
        let whiteMask = dilateBox(rawWhite, w: bw, h: bh, k: 5)

        let titleMidX = (minX + maxX) / 2
        var ax0 = titleMidX < (bw / 2) ? min(bw - 40, maxX + 120) : 12
        var ax1 = titleMidX < (bw / 2) ? (bw - 12) : max(40, minX - 120)
        if ax1 - ax0 < 160 {
            ax0 = 12
            ax1 = bw - 12
        }

        let yAlignEnd = min(bh - 8, 320)
        guard yAlignEnd > 24 else { return nil }

        var rawOpp: [(x: Int, y: Int, hGrad: Double)] = []
        rawOpp.reserveCapacity(400)
        for y in stride(from: 16, to: yAlignEnd, by: 4) {
            let row = y * bw
            for x in stride(from: ax0, to: ax1, by: 6) {
                guard !inProtectedUI(x, y) else { continue }
                let lp = row + x
                guard !holeDil[lp] else { continue }
                let cl = luma(bandRGB, lp * 3)
                guard cl >= 68.0 && cl < 228.0 else { continue }
                let hg = luma(bandRGB, (row + min(bw - 1, x + 6)) * 3) - luma(bandRGB, (row + max(0, x - 6)) * 3)
                rawOpp.append((x, y, hg))
            }
        }
        let oppStep = max(1, rawOpp.count / 220)
        let oppAnchors = stride(from: 0, to: rawOpp.count, by: oppStep).map { rawOpp[$0] }

        var rawFull: [(x: Int, y: Int, hGrad: Double)] = []
        rawFull.reserveCapacity(400)
        for y in stride(from: 16, to: yAlignEnd, by: 6) {
            let row = y * bw
            for x in stride(from: 12, to: bw - 12, by: 8) {
                guard !inProtectedUI(x, y) else { continue }
                let lp = row + x
                guard !holeDil[lp] else { continue }
                let cl = luma(bandRGB, lp * 3)
                guard cl >= 68.0 && cl < 228.0 else { continue }
                let hg = luma(bandRGB, (row + min(bw - 1, x + 6)) * 3) - luma(bandRGB, (row + max(0, x - 6)) * 3)
                rawFull.append((x, y, hg))
            }
        }
        let fullStep = max(1, rawFull.count / 220)
        let fullAnchors = stride(from: 0, to: rawFull.count, by: fullStep).map { rawFull[$0] }
        guard fullAnchors.count >= 40 else { return nil }

        var boxCheckPts: [(x: Int, y: Int)] = []
        boxCheckPts.reserveCapacity(120)
        for y in stride(from: minY, through: min(bh - 1, maxY), by: 8) {
            for x in stride(from: minX, through: min(bw - 1, maxX), by: 8) {
                boxCheckPts.append((x, y))
            }
        }
        guard !boxCheckPts.isEmpty else { return nil }

        func evalGradShift(donorIdx: Int, dx: Int, dy: Int) -> (score: Double, bothClean: Bool)? {
            let donor = donors[donorIdx]
            var boxSafeCnt = 0
            for bp in boxCheckPts {
                let nx = bp.x + dx, ny = bp.y + dy
                guard nx >= 0 && nx < bw && ny >= 0 && ny < bh else { continue }
                let sp = ny * bw + nx
                guard donor.shadowSafe[sp] else { continue }
                let dl = luma(donor.rgb, sp * 3)
                if dl >= 75.0 && dl < 235.0 { boxSafeCnt += 1 }
            }
            guard Double(boxSafeCnt) >= Double(boxCheckPts.count) * 0.70 else { return nil }

            var oppErrs: [Double] = []
            oppErrs.reserveCapacity(oppAnchors.count)
            for a in oppAnchors {
                let nx = a.x + dx, ny = a.y + dy
                guard nx >= 6 && nx < bw - 6 && ny >= 0 && ny < bh else { continue }
                let sp = ny * bw + nx
                guard donor.shadowSafe[sp] else { continue }
                let dRow = ny * bw
                let dhg = luma(donor.rgb, (dRow + nx + 6) * 3) - luma(donor.rgb, (dRow + nx - 6) * 3)
                oppErrs.append(abs(a.hGrad - dhg))
            }
            let bothClean = oppAnchors.count >= 40 && oppErrs.count >= max(40, oppAnchors.count / 2)

            var errs: [Double]
            let srcCount: Int
            if bothClean {
                errs = oppErrs
                srcCount = oppAnchors.count
            } else {
                errs = []
                errs.reserveCapacity(fullAnchors.count)
                for a in fullAnchors {
                    let nx = a.x + dx, ny = a.y + dy
                    guard nx >= 6 && nx < bw - 6 && ny >= 0 && ny < bh else { continue }
                    let sp = ny * bw + nx
                    guard donor.shadowSafe[sp] else { continue }
                    let dRow = ny * bw
                    let dhg = luma(donor.rgb, (dRow + nx + 6) * 3) - luma(donor.rgb, (dRow + nx - 6) * 3)
                    errs.append(abs(a.hGrad - dhg))
                }
                srcCount = fullAnchors.count
            }
            let minReq = max(40, (srcCount * 2) / 5)
            guard errs.count >= minReq else { return nil }
            errs.sort()
            let keep = max(1, (errs.count * 80) / 100)
            let score = (errs.prefix(keep).reduce(0.0, +) / Double(keep)) + 0.04 * Double(abs(dy))
            return (score, bothClean)
        }

        func computeExposureAndCleanMAD(donorIdx: Int, dx: Int, dy: Int, bothClean: Bool, gradScore: Double) -> (gRGB: (Float, Float, Float), cleanMAD: Double) {
            guard bothClean else { return ((1.0, 1.0, 1.0), gradScore * 1.6) }
            let donor = donors[donorIdx]
            var sumCR = 0.0, sumCG = 0.0, sumCB = 0.0
            var sumDR = 0.0, sumDG = 0.0, sumDB = 0.0
            var pairs: [(co: Int, so: Int)] = []
            pairs.reserveCapacity(220)
            for y in stride(from: 40, to: yAlignEnd, by: 6) {
                let row = y * bw
                let ny = y + dy
                guard ny >= 0 && ny < bh else { continue }
                let sRow = ny * bw
                for x in stride(from: ax0, to: ax1, by: 8) {
                    guard !inProtectedUI(x, y) else { continue }
                    let lp = row + x
                    guard !holeDil[lp] else { continue }
                    let nx = x + dx
                    guard nx >= 0 && nx < bw else { continue }
                    let sp = sRow + nx
                    guard donor.shadowSafe[sp] else { continue }
                    let co = lp * 3, so = sp * 3
                    let cl = luma(bandRGB, co), dl = luma(donor.rgb, so)
                    guard cl >= 68.0 && cl < 226.0 && dl >= 75.0 && dl < 242.0 else { continue }
                    sumCR += Double(bandRGB[co]); sumCG += Double(bandRGB[co + 1]); sumCB += Double(bandRGB[co + 2])
                    sumDR += Double(donor.rgb[so]); sumDG += Double(donor.rgb[so + 1]); sumDB += Double(donor.rgb[so + 2])
                    pairs.append((co, so))
                }
            }
            guard pairs.count >= 24 else { return ((1.0, 1.0, 1.0), gradScore * 1.6) }
            let gR = min(1.12, max(0.88, sumCR / max(1.0, sumDR)))
            let gG = min(1.12, max(0.88, sumCG / max(1.0, sumDG)))
            let gB = min(1.12, max(0.88, sumCB / max(1.0, sumDB)))
            var madSum = 0.0
            for p in pairs {
                let er = abs(Double(bandRGB[p.co]) - Double(donor.rgb[p.so]) * gR)
                let eg = abs(Double(bandRGB[p.co + 1]) - Double(donor.rgb[p.so + 1]) * gG)
                let eb = abs(Double(bandRGB[p.co + 2]) - Double(donor.rgb[p.so + 2]) * gB)
                madSum += (er + eg + eb) / 3.0
            }
            return ((Float(gR), Float(gG), Float(gB)), madSum / Double(pairs.count))
        }

        var candidates: [(donorIdx: Int, dx: Int, dy: Int, score: Double, gRGB: (Float, Float, Float), cleanMAD: Double)] = []
        if let h = hint, h.donorIdx >= 0 && h.donorIdx < donors.count {
            var hBestScore = 1e9, hDx = h.dx, hDy = h.dy, hBothClean = false
            for dy in (h.dy - 3)...(h.dy + 3) {
                for dx in (h.dx - 6)...(h.dx + 6) {
                    if let r = evalGradShift(donorIdx: h.donorIdx, dx: dx, dy: dy), r.score < hBestScore {
                        hBestScore = r.score; hDx = dx; hDy = dy; hBothClean = r.bothClean
                    }
                }
            }
            if hBestScore < 7.2 {
                let exp = computeExposureAndCleanMAD(donorIdx: h.donorIdx, dx: hDx, dy: hDy, bothClean: hBothClean, gradScore: hBestScore)
                if exp.cleanMAD < 13.0 {
                    candidates.append((h.donorIdx, hDx, hDy, hBestScore, exp.gRGB, exp.cleanMAD))
                }
            }
        }

        if candidates.isEmpty {
            candidates.reserveCapacity(donors.count)
            for dIdx in 0..<donors.count {
                var cBestScore = 1e9, cBestDx = 0, cBestDy = 0
                for dy in stride(from: -16, through: 16, by: 4) {
                    for dx in stride(from: -128, through: 128, by: 8) {
                        if let r = evalGradShift(donorIdx: dIdx, dx: dx, dy: dy), r.score < cBestScore {
                            cBestScore = r.score; cBestDx = dx; cBestDy = dy
                        }
                    }
                }
                guard cBestScore < 1e8 else { continue }
                var s1BestScore = 1e9, s1Dx = cBestDx, s1Dy = cBestDy
                for dy in stride(from: cBestDy - 4, through: cBestDy + 4, by: 2) where abs(dy) <= 20 {
                    for dx in stride(from: cBestDx - 8, through: cBestDx + 8, by: 2) {
                        if let r = evalGradShift(donorIdx: dIdx, dx: dx, dy: dy), r.score < s1BestScore {
                            s1BestScore = r.score; s1Dx = dx; s1Dy = dy
                        }
                    }
                }
                guard s1BestScore < 1e8 else { continue }
                var s2BestScore = 1e9, s2Dx = s1Dx, s2Dy = s1Dy, s2BothClean = false
                for dy in (s1Dy - 1)...(s1Dy + 1) where abs(dy) <= 20 {
                    for dx in (s1Dx - 2)...(s1Dx + 2) {
                        if let r = evalGradShift(donorIdx: dIdx, dx: dx, dy: dy), r.score < s2BestScore {
                            s2BestScore = r.score; s2Dx = dx; s2Dy = dy; s2BothClean = r.bothClean
                        }
                    }
                }
                if s2BestScore < 8.5 {
                    let exp = computeExposureAndCleanMAD(donorIdx: dIdx, dx: s2Dx, dy: s2Dy, bothClean: s2BothClean, gradScore: s2BestScore)
                    if exp.cleanMAD < 16.0 {
                        candidates.append((dIdx, s2Dx, s2Dy, s2BestScore, exp.gRGB, exp.cleanMAD))
                    }
                }
            }
        }

        guard let picked = candidates.min(by: { $0.cleanMAD < $1.cleanMAD }) else { return nil }
        let donor = donors[picked.donorIdx]
        let bestDx = picked.dx, bestDy = picked.dy
        let gR = Double(picked.gRGB.0), gG = Double(picked.gRGB.1), gB = Double(picked.gRGB.2)

        var actualUIMask: [Bool] = []
        var applyUIMask: [Bool] = []
        var cardLockRect: ROI? = nil
        if let ui = protectedUI, !ui.isEmpty {
            var rawUI = [Bool](repeating: false, count: bw * bh)
            let ux0 = max(0, ui.x0 - 6), ux1 = min(bw, ui.x1 + 6)
            let uy0 = max(0, ui.y0 - 4), uy1 = min(bh, ui.y1 + 4)
            if ux1 > ux0 && uy1 > uy0 {
                for y in uy0..<uy1 {
                    let row = y * bw
                    let ny = y + bestDy
                    let validNY = (ny >= 0 && ny < bh)
                    let sRow = ny * bw
                    for x in ux0..<ux1 {
                        let lp = row + x
                        let co = lp * 3
                        let cR = Double(bandRGB[co]), cG = Double(bandRGB[co + 1]), cB = Double(bandRGB[co + 2])
                        let cl = 0.299 * cR + 0.587 * cG + 0.114 * cB
                        let chroma = max(cR, max(cG, cB)) - min(cR, min(cG, cB))
                        if cl >= 242.0 && chroma <= 14.0 {
                            rawUI[lp] = true
                            continue
                        }
                        if validNY {
                            let nx = x + bestDx
                            if nx >= 0 && nx < bw {
                                let sp = sRow + nx
                                if donor.shadowSafe[sp] {
                                    let so = sp * 3
                                    let dR = Double(donor.rgb[so]) * gR
                                    let dG = Double(donor.rgb[so + 1]) * gG
                                    let dB = Double(donor.rgb[so + 2]) * gB
                                    let dl = 0.299 * dR + 0.587 * dG + 0.114 * dB
                                    if dl >= 60.0 {
                                        let rL = min(1.05, max(0.42, cl / dl))
                                        if cl > dl + 9.0 ||
                                            max(abs(cR - rL * dR), max(abs(cG - rL * dG), abs(cB - rL * dB))) > 16.0 ||
                                            cl < 48.0 {
                                            rawUI[lp] = true
                                        }
                                        continue
                                    }
                                }
                            }
                        }
                        if cl >= 232.0 || cl < 52.0 {
                            rawUI[lp] = true
                        }
                    }
                }
            }
            actualUIMask = dilateBox(rawUI, w: bw, h: bh, k: 7)
            applyUIMask = dilateBox(rawUI, w: bw, h: bh, k: 3)
            let scanX0 = max(0, ui.x0 - 4), scanX1 = min(bw, ui.x1 + 4)
            let scanY0 = max(0, ui.y0 - 2), scanY1 = min(bh, ui.y0 + 48)
            let hdrY0 = max(0, ui.y0 + 6), hdrY1 = min(bh, ui.y0 + 46)
            var firstCardRow: Int? = nil
            var hdrRawCnt = 0, hdrTotCnt = 0
            if scanX1 > scanX0 && scanY1 > scanY0 {
                let rowW = scanX1 - scanX0
                for y in scanY0..<scanY1 {
                    let row = y * bw
                    var rCnt = 0
                    for x in scanX0..<scanX1 where rawUI[row + x] { rCnt += 1 }
                    if firstCardRow == nil && rCnt * 5 >= rowW {
                        firstCardRow = y
                    }
                    if y >= hdrY0 && y < hdrY1 {
                        hdrRawCnt += rCnt
                        hdrTotCnt += rowW
                    }
                }
            }
            if hdrTotCnt > 0 && Double(hdrRawCnt) / Double(hdrTotCnt) >= 0.12 {
                let lockY0 = firstCardRow ?? min(bh - 1, ui.y0 + 10)
                let lockY1 = min(bh, ui.y1 + 4)
                if lockY1 > lockY0 {
                    cardLockRect = ROI(x0: scanX0, y0: lockY0, x1: scanX1, y1: lockY1)
                }
            }
        }

        @inline(__always)
        func hasNearActualUI(_ cx: Int, _ cy: Int, rad: Int = 16) -> Bool {
            guard !actualUIMask.isEmpty else { return false }
            let x0 = max(0, cx - rad), x1 = min(bw - 1, cx + rad)
            let y0 = max(0, cy - rad), y1 = min(bh - 1, cy + rad)
            guard x1 >= x0 && y1 >= y0 else { return false }
            for y in stride(from: y0, through: y1, by: 4) {
                let row = y * bw
                for x in stride(from: x0, through: x1, by: 4) {
                    if actualUIMask[row + x] { return true }
                }
            }
            return false
        }

        let padX = 240, padY = (protectedUI != nil) ? 140 : 96
        let sx0 = max(0, minX - padX)
        let sx1 = min(bw - 1, maxX + padX)
        let sy0 = max(0, minY - padY)
        let sy1 = min(bh - 1, maxY + padY)
        guard sx1 >= sx0 && sy1 >= sy0 else { return nil }

        let cellSize = 24
        let sw = sx1 - sx0 + 1, sh = sy1 - sy0 + 1
        let gw = max(2, (sw + cellSize - 1) / cellSize + 1)
        let gh = max(2, (sh + cellSize - 1) / cellSize + 1)
        var rGrid = [Float](repeating: 1.0, count: gw * gh)
        var gValid = [Bool](repeating: false, count: gw * gh)
        var boxRatios: [Double] = []
        boxRatios.reserveCapacity(120)

        for gy in 0..<gh {
            let cy = min(sy1, sy0 + gy * cellSize)
            let yStart = max(sy0, cy - cellSize / 2), yEnd = min(sy1, cy + cellSize / 2)
            for gx in 0..<gw {
                let cx = min(sx1, sx0 + gx * cellSize)
                let xStart = max(sx0, cx - cellSize / 2), xEnd = min(sx1, cx + cellSize / 2)
                var ratios: [Double] = []
                ratios.reserveCapacity(144)
                for y in stride(from: yStart, through: yEnd, by: 2) {
                    let row = y * bw
                    let ny = y + bestDy
                    guard ny >= 0 && ny < bh else { continue }
                    let sRow = ny * bw
                    for x in stride(from: xStart, through: xEnd, by: 2) {
                        let lp = row + x
                        guard actualUIMask.isEmpty || !actualUIMask[lp] else { continue }
                        guard !holeDil[lp] && !whiteMask[lp] else { continue }
                        let nx = x + bestDx
                        guard nx >= 0 && nx < bw else { continue }
                        let sp = sRow + nx
                        guard donor.shadowSafe[sp] else { continue }
                        let co = lp * 3, so = sp * 3
                        let cl = luma(bandRGB, co)
                        guard cl >= 66.0 && cl < 226.0 else { continue }
                        let dR = Double(donor.rgb[so]) * gR
                        let dG = Double(donor.rgb[so + 1]) * gG
                        let dB = Double(donor.rgb[so + 2]) * gB
                        let dl = 0.299 * dR + 0.587 * dG + 0.114 * dB
                        guard dl >= 78.0 && dl < 242.0 else { continue }
                        let rRaw = min(1.24, max(0.48, cl / dl))
                        if abs(Double(bandRGB[co]) - rRaw * dR) > 14.0 ||
                            abs(Double(bandRGB[co + 1]) - rRaw * dG) > 14.0 ||
                            abs(Double(bandRGB[co + 2]) - rRaw * dB) > 14.0 {
                            continue
                        }
                        ratios.append(min(1.0, rRaw))
                    }
                }
                let gp = gy * gw + gx
                if ratios.count >= 12 {
                    ratios.sort()
                    let med = ratios[ratios.count / 2]
                    rGrid[gp] = Float(min(1.0, max(0.48, med)))
                    gValid[gp] = true
                    if cx >= minX - 60 && cx <= maxX + 60 && cy >= max(0, minY - 60) && cy <= min(bh - 1, maxY + 60) {
                        boxRatios.append(med)
                    }
                }
            }
        }

        guard boxRatios.count >= 4 else { return nil }
        boxRatios.sort()
        let p25Ratio = boxRatios[(boxRatios.count * 25) / 100]
        guard p25Ratio <= 0.89 else { return nil }

        // Seed invalid cells near the title box with median shadow ratio; keep outer un-shadowed cells anchored near 1.0
        let initR = Float(boxRatios[boxRatios.count / 2])
        for gy in 0..<gh {
            let cy = min(sy1, sy0 + gy * cellSize)
            for gx in 0..<gw {
                let gp = gy * gw + gx
                guard !gValid[gp] else { continue }
                let cx = min(sx1, sx0 + gx * cellSize)
                let nearTitle = (cx >= minX - 64 && cx <= maxX + 64 && cy >= max(0, minY - 64) && cy <= min(bh - 1, maxY + 64))
                rGrid[gp] = nearTitle ? initR : 1.0
                if protectedUI == nil {
                    if cy > maxY + 60 {
                        rGrid[gp] = 1.0
                        gValid[gp] = true
                    }
                } else if cy > maxY + 140 && !hasNearActualUI(cx, cy, rad: 12) {
                    rGrid[gp] = 1.0
                    gValid[gp] = true
                }
            }
        }

        // Pin only genuine outer-curtain invalid perimeter cells to 1.0 (never UI-occluded borders)
        for gy in 0..<gh {
            let cy = min(sy1, sy0 + gy * cellSize)
            for gx in 0..<gw {
                let gp = gy * gw + gx
                if !gValid[gp] {
                    let cx = min(sx1, sx0 + gx * cellSize)
                    let isOuterPerim = (gx == 0 && sx0 > 0) || (gx == gw - 1 && sx1 < bw - 1) ||
                        (gy == 0 && sy0 > 0) || (gy == gh - 1 && sy1 < bh - 1)
                    if isOuterPerim && !hasNearActualUI(cx, cy, rad: 8) && !whiteMask[cy * bw + cx] {
                        rGrid[gp] = 1.0
                        gValid[gp] = true
                    }
                }
            }
        }

        for _ in 0..<48 {
            let prev = rGrid
            for gy in 0..<gh {
                for gx in 0..<gw {
                    let gp = gy * gw + gx
                    guard !gValid[gp] else { continue }
                    var sum: Float = 0, cnt = 0
                    if gx > 0 { sum += prev[gp - 1]; cnt += 1 }
                    if gx + 1 < gw { sum += prev[gp + 1]; cnt += 1 }
                    if gy > 0 { sum += prev[gp - gw]; cnt += 1 }
                    if gy + 1 < gh { sum += prev[gp + gw]; cnt += 1 }
                    if cnt > 0 { rGrid[gp] = sum / Float(cnt) }
                }
            }
        }

        // 3 passes of 3x3 Gaussian smooth
        for _ in 0..<3 {
            let p = rGrid
            for gy in 0..<gh {
                for gx in 0..<gw {
                    var sum: Float = 0, wSum: Float = 0
                    for dy in -1...1 {
                        let ny = min(gh - 1, max(0, gy + dy))
                        let wy: Float = (dy == 0) ? 2.0 : 1.0
                        for dx in -1...1 {
                            let nx = min(gw - 1, max(0, gx + dx))
                            let w = wy * ((dx == 0) ? 2.0 : 1.0)
                            sum += p[ny * gw + nx] * w
                            wSum += w
                        }
                    }
                    rGrid[gy * gw + gx] = sum / wSum
                }
            }
        }

        // Taper non-frame-edge outer 72px smoothly toward 1.0 (skipping bottom taper only when directly occluded by actual UI)
        let fadeW = 72.0
        for gy in 0..<gh {
            let py = Double(min(sy1, sy0 + gy * cellSize))
            let fyT = (sy0 == 0 || (py - Double(sy0)) >= fadeW) ? 1.0 : 0.5 * (1.0 - cos(Double.pi * (py - Double(sy0)) / fadeW))
            for gx in 0..<gw {
                let cx = min(sx1, sx0 + gx * cellSize)
                let px = Double(cx)
                let yCheckLo = max(minY, sy1 - 24)
                var suppressBotFade = false
                for cyProbe in stride(from: yCheckLo, through: sy1, by: 4) {
                    let probeIdx = cyProbe * bw + cx
                    if (!actualUIMask.isEmpty && actualUIMask[probeIdx]) || whiteMask[probeIdx] {
                        suppressBotFade = true
                        break
                    }
                }
                let fyB = (suppressBotFade || (Double(sy1) - py) >= fadeW)
                    ? 1.0
                    : 0.5 * (1.0 - cos(Double.pi * (Double(sy1) - py) / fadeW))
                let fxL = (sx0 == 0 || (px - Double(sx0)) >= fadeW) ? 1.0 : 0.5 * (1.0 - cos(Double.pi * (px - Double(sx0)) / fadeW))
                let fxR = (sx1 >= bw - 1 || (Double(sx1) - px) >= fadeW) ? 1.0 : 0.5 * (1.0 - cos(Double.pi * (Double(sx1) - px) / fadeW))
                let wFade = Float(fxL * fxR * fyT * fyB)
                let gp = gy * gw + gx
                rGrid[gp] = wFade * rGrid[gp] + (1.0 - wFade) * 1.0
            }
        }

        let model = DeShadowModel(
            bandROI: bandROI, donor: donor, origHoleMask: origHoleMask, actualUIMask: actualUIMask, applyUIMask: applyUIMask,
            cardLockRect: cardLockRect, dx: bestDx, dy: bestDy,
            gR: picked.gRGB.0, gG: picked.gRGB.1, gB: picked.gRGB.2,
            sx0: sx0, sx1: sx1, sy0: sy0, sy1: sy1,
            ratioGrid: rGrid, gridW: gw, gridH: gh, cellSize: cellSize
        )
        return (model, (picked.donorIdx, bestDx, bestDy))
    }

    private static func applyMultiplicativeDeShadow(
        resRGB: inout [UInt8],
        imgW: Int,
        model: DeShadowModel,
        protectedUI: ROI?
    ) {
        let bw = model.bandROI.w, bh = model.bandROI.h
        guard bw > 0 && bh > 0, model.origHoleMask.count == bw * bh else { return }
        let gw = model.gridW, gh = model.gridH, cellSize = model.cellSize
        guard gw >= 2 && gh >= 2, model.ratioGrid.count == gw * gh else { return }

        let invStep = 1.0 / Double(cellSize)
        let dRgb = model.donor.rgb
        let dSafe = model.donor.shadowSafe
        let gR = Double(model.gR), gG = Double(model.gG), gB = Double(model.gB)

        for y in model.sy0...model.sy1 {
            let lRow = y * bw
            let gRow = (model.bandROI.y0 + y) * imgW + model.bandROI.x0
            let fgy = Double(y - model.sy0) * invStep
            let gy0 = min(gh - 2, max(0, Int(fgy)))
            let fy = Float(fgy - Double(gy0)), iy = 1.0 - fy
            let ny = y + model.dy
            let validNY = (ny >= 0 && ny < bh)
            let sRow = ny * bw

            for x in model.sx0...model.sx1 {
                let lp = lRow + x
                if let lock = model.cardLockRect,
                   x >= lock.x0 && x < lock.x1 && y >= lock.y0 && y < lock.y1 {
                    continue
                }
                if !model.applyUIMask.isEmpty && model.applyUIMask[lp] {
                    continue
                }
                let go = (gRow + x) * 3
                let cR = Double(resRGB[go]), cG = Double(resRGB[go + 1]), cB = Double(resRGB[go + 2])
                let curLuma = 0.299 * cR + 0.587 * cG + 0.114 * cB
                let chroma = max(cR, max(cG, cB)) - min(cR, min(cG, cB))
                if !model.origHoleMask[lp] && curLuma >= 245.0 && chroma <= 12.0 { continue }
                let wBright: Double = (!model.origHoleMask[lp] && chroma <= 14.0)
                    ? min(1.0, max(0.0, (245.0 - curLuma) / 10.0))
                    : 1.0

                let fgx = Double(x - model.sx0) * invStep
                let gx0 = min(gw - 2, max(0, Int(fgx)))
                let fx = Float(fgx - Double(gx0)), ix = 1.0 - fx
                let w00 = ix * iy, w10 = fx * iy, w01 = ix * fy, w11 = fx * fy
                let i00 = gy0 * gw + gx0, i10 = i00 + 1, i01 = i00 + gw, i11 = i01 + 1
                let r = Double(w00 * model.ratioGrid[i00] + w10 * model.ratioGrid[i10] +
                               w01 * model.ratioGrid[i01] + w11 * model.ratioGrid[i11])
                if r >= 0.996 { continue }

                var wFg = 1.0
                if !model.origHoleMask[lp] && validNY {
                    let nx = x + model.dx
                    if nx >= 0 && nx < bw {
                        let sp = sRow + nx
                        if dSafe[sp] {
                            let so = sp * 3
                            let dR = Double(dRgb[so]) * gR, dG = Double(dRgb[so + 1]) * gG, dB = Double(dRgb[so + 2]) * gB
                            let dl = 0.299 * dR + 0.587 * dG + 0.114 * dB
                            if curLuma >= 60.0 && dl >= 78.0 {
                                let tintErr = max(
                                    abs(cR / curLuma - dR / dl),
                                    max(abs(cG / curLuma - dG / dl), abs(cB / curLuma - dB / dl))
                                )
                                if tintErr > 0.14 {
                                    wFg = min(1.0, max(0.0, (0.26 - tintErr) / 0.12))
                                }
                            }
                        }
                    }
                }
                if wFg <= 0.001 { continue }

                let wDark = min(1.0, max(0.0, (curLuma - 28.0) / 26.0))
                let effR = 1.0 - wDark * wFg * wBright * (1.0 - r)
                if effR >= 0.996 { continue }
                let invR = Float(1.0 / effR)

                resRGB[go] = UInt8(min(255, max(0, Int((Float(resRGB[go]) * invR) + 0.5))))
                resRGB[go + 1] = UInt8(min(255, max(0, Int((Float(resRGB[go + 1]) * invR) + 0.5))))
                resRGB[go + 2] = UInt8(min(255, max(0, Int((Float(resRGB[go + 2]) * invR) + 0.5))))
            }
        }
    }

    private static func applyAlignedDonorFill(resRGB: inout [UInt8], origRGB: [UInt8], imgW: Int,
                                              donor: TopBandDonorSnapshot, fillMask: [Bool],
                                              origHoleMask: [Bool],
                                              dx: Int, dy: Int, scrim: BilinearScrimModel,
                                              lowLumaCut: Float, highLumaCut: Float,
                                              maxAnchorY: Int,
                                              featherPx: Int = 10) {
        let bw = donor.roi.w, bh = donor.roi.h
        guard bw > 0 && bh > 0, fillMask.count == bw * bh, origHoleMask.count == bw * bh else { return }

        var minX = bw, maxX = -1, minY = bh, maxY = -1
        for y in 0..<bh {
            let row = y * bw
            for x in 0..<bw where fillMask[row + x] {
                if x < minX { minX = x }; if x > maxX { maxX = x }
                if y < minY { minY = y }; if y > maxY { maxY = y }
            }
        }
        guard maxX >= minX && maxY >= minY else { return }

        // Build Dirichlet harmonic residual field over the sub-box + 6px clean perimeter collar
        // so curved vignette/exposure shifts vanish with zero brightness jump along mask borders.
        let sx0 = max(0, minX - 6), sx1 = min(bw, maxX + 7)
        let sy0 = max(0, minY - 6), sy1 = min(bh, maxY + 7)
        let sw = sx1 - sx0, sh = sy1 - sy0
        let sCount = sw * sh
        var isHole = [Bool](repeating: false, count: sCount)
        var rawAnchor = [Bool](repeating: false, count: sCount)
        var rawErrR = [Float](repeating: 0, count: sCount)
        var rawErrG = [Float](repeating: 0, count: sCount)
        var rawErrB = [Float](repeating: 0, count: sCount)

        for ry in 0..<sh {
            let y = sy0 + ry
            let lRow = y * bw
            let slRow = ry * sw
            let sy = y + dy
            let gRow = (donor.roi.y0 + y) * imgW + donor.roi.x0
            let syValid = sy >= 0 && sy < bh
            let sRow = sy * bw
            for rx in 0..<sw {
                let x = sx0 + rx
                let lp = lRow + x
                let slp = slRow + rx
                if fillMask[lp] {
                    isHole[slp] = true
                    continue
                }
                guard !origHoleMask[lp], y < maxAnchorY, syValid else { continue }
                let sx = x + dx
                guard sx >= 0 && sx < bw else { continue }
                let sp = sRow + sx
                guard donor.safe[sp] else { continue }
                let so = sp * 3
                let go = (gRow + x) * 3
                let dr = Float(donor.rgb[so]), dg = Float(donor.rgb[so + 1]), db = Float(donor.rgb[so + 2])
                let or = Float(origRGB[go]), og = Float(origRGB[go + 1]), ob = Float(origRGB[go + 2])
                let dLuma = 0.299 * dr + 0.587 * dg + 0.114 * db
                let oLuma = 0.299 * or + 0.587 * og + 0.114 * ob
                guard dLuma >= lowLumaCut && dLuma <= highLumaCut &&
                      oLuma >= lowLumaCut && oLuma <= highLumaCut else { continue }
                let (sOffR, sOffG, sOffB) = scrim.offsetAt(x: x, y: y)
                rawAnchor[slp] = true
                rawErrR[slp] = max(Float(sOffR) - 18.0, min(Float(sOffR) + 18.0, or - dr))
                rawErrG[slp] = max(Float(sOffG) - 18.0, min(Float(sOffG) + 18.0, og - dg))
                rawErrB[slp] = max(Float(sOffB) - 18.0, min(Float(sOffB) + 18.0, ob - db))
            }
        }

        // Lightly denoise collar residuals (3x3 box over valid anchors) and extract perimeter samples
        var errR = [Float](repeating: 0, count: sCount)
        var errG = [Float](repeating: 0, count: sCount)
        var errB = [Float](repeating: 0, count: sCount)
        var borderPts: [(rx: Int, ry: Int, r: Float, g: Float, b: Float)] = []
        borderPts.reserveCapacity(sw * 4)

        for ry in 0..<sh {
            let rLo = max(0, ry - 1), rHi = min(sh - 1, ry + 1)
            for rx in 0..<sw {
                let slp = ry * sw + rx
                guard rawAnchor[slp] else { continue }
                let cLo = max(0, rx - 1), cHi = min(sw - 1, rx + 1)
                var sr: Float = 0, sg: Float = 0, sb: Float = 0, cnt = 0
                var touchesHole = false
                for ny in rLo...rHi {
                    let nrow = ny * sw
                    for nx in cLo...cHi {
                        let np = nrow + nx
                        if isHole[np] { touchesHole = true }
                        if rawAnchor[np] {
                            sr += rawErrR[np]; sg += rawErrG[np]; sb += rawErrB[np]; cnt += 1
                        }
                    }
                }
                if cnt > 0 {
                    let inv = 1.0 / Float(cnt)
                    let ar = sr * inv, ag = sg * inv, ab = sb * inv
                    errR[slp] = ar; errG[slp] = ag; errB[slp] = ab
                    if touchesHole {
                        borderPts.append((rx, ry, ar, ag, ab))
                    }
                }
            }
        }

        if borderPts.count >= 6 {
            let maxSamples = 180
            let strideStep = max(1, borderPts.count / maxSamples)
            let samples = strideStep == 1
                ? borderPts
                : stride(from: 0, to: borderPts.count, by: strideStep).map { borderPts[$0] }

            // Coarse 8x8 IDW field for instant long-range harmonic interior initialization
            let cStep = 8
            let gw = max(2, (sw + cStep - 1) / cStep + 1)
            let gh = max(2, (sh + cStep - 1) / cStep + 1)
            var gR = [Float](repeating: 0, count: gw * gh)
            var gG = [Float](repeating: 0, count: gw * gh)
            var gB = [Float](repeating: 0, count: gw * gh)
            for gy in 0..<gh {
                let py = Float(gy * cStep)
                for gx in 0..<gw {
                    let px = Float(gx * cStep)
                    var wr: Float = 0, wg: Float = 0, wb: Float = 0, wsum: Float = 0
                    for s in samples {
                        let ddx = px - Float(s.rx), ddy = py - Float(s.ry)
                        let w = 1.0 / (ddx * ddx + ddy * ddy + 6.0)
                        wr += w * s.r; wg += w * s.g; wb += w * s.b; wsum += w
                    }
                    let inv = wsum > 0 ? 1.0 / wsum : 0
                    let gi = gy * gw + gx
                    gR[gi] = wr * inv; gG[gi] = wg * inv; gB[gi] = wb * inv
                }
            }

            let invStep = 1.0 / Float(cStep)
            for ry in 0..<sh {
                let fgy = Float(ry) * invStep
                let gy0 = min(gh - 2, max(0, Int(fgy)))
                let fy = fgy - Float(gy0), iy = 1.0 - fy
                let row = ry * sw
                for rx in 0..<sw where isHole[row + rx] {
                    let fgx = Float(rx) * invStep
                    let gx0 = min(gw - 2, max(0, Int(fgx)))
                    let fx = fgx - Float(gx0), ix = 1.0 - fx
                    let w00 = ix * iy, w10 = fx * iy, w01 = ix * fy, w11 = fx * fy
                    let i00 = gy0 * gw + gx0, i10 = i00 + 1, i01 = i00 + gw, i11 = i01 + 1
                    let slp = row + rx
                    errR[slp] = w00 * gR[i00] + w10 * gR[i10] + w01 * gR[i01] + w11 * gR[i11]
                    errG[slp] = w00 * gG[i00] + w10 * gG[i10] + w01 * gG[i01] + w11 * gG[i11]
                    errB[slp] = w00 * gB[i00] + w10 * gB[i10] + w01 * gB[i01] + w11 * gB[i11]
                }
            }

            // 20 Gauss-Seidel passes clamp interior pixels cleanly onto the observed Dirichlet collar
            for _ in 0..<20 {
                for ry in 0..<sh {
                    let row = ry * sw
                    for rx in 0..<sw {
                        let slp = row + rx
                        guard isHole[slp] else { continue }
                        var sr: Float = 0, sg: Float = 0, sb: Float = 0, cnt = 0
                        if rx > 0 { let np = slp - 1; if isHole[np] || rawAnchor[np] { sr += errR[np]; sg += errG[np]; sb += errB[np]; cnt += 1 } }
                        if rx + 1 < sw { let np = slp + 1; if isHole[np] || rawAnchor[np] { sr += errR[np]; sg += errG[np]; sb += errB[np]; cnt += 1 } }
                        if ry > 0 { let np = slp - sw; if isHole[np] || rawAnchor[np] { sr += errR[np]; sg += errG[np]; sb += errB[np]; cnt += 1 } }
                        if ry + 1 < sh { let np = slp + sw; if isHole[np] || rawAnchor[np] { sr += errR[np]; sg += errG[np]; sb += errB[np]; cnt += 1 } }
                        if cnt > 0 {
                            let inv = 1.0 / Float(cnt)
                            errR[slp] = sr * inv; errG[slp] = sg * inv; errB[slp] = sb * inv
                        }
                    }
                }
            }
        } else {
            for ry in 0..<sh {
                let y = sy0 + ry
                let row = ry * sw
                for rx in 0..<sw where isHole[row + rx] {
                    let (dR, dG, dB) = scrim.offsetAt(x: sx0 + rx, y: y)
                    let slp = row + rx
                    errR[slp] = Float(dR); errG[slp] = Float(dG); errB[slp] = Float(dB)
                }
            }
        }

        // Compute inward distance strictly from true exterior !origHoleMask pixels (never along Pass 0/1 split seams).
        var inDist = [Int](repeating: Int.max, count: bw * bh)
        var queue: [Int] = []
        queue.reserveCapacity(bw * bh / 4)
        for y in 0..<bh {
            let row = y * bw
            for x in 0..<bw {
                let p = row + x
                if !origHoleMask[p] {
                    inDist[p] = 0
                    queue.append(p)
                }
            }
        }
        var head = 0
        while head < queue.count {
            let p = queue[head]
            head += 1
            let d = inDist[p]
            if d > featherPx { continue }
            let y = p / bw, x = p - y * bw
            let nd = d + 1
            if x > 0 { let np = p - 1; if fillMask[np] && inDist[np] > nd { inDist[np] = nd; queue.append(np) } }
            if x + 1 < bw { let np = p + 1; if fillMask[np] && inDist[np] > nd { inDist[np] = nd; queue.append(np) } }
            if y > 0 { let np = p - bw; if fillMask[np] && inDist[np] > nd { inDist[np] = nd; queue.append(np) } }
            if y + 1 < bh { let np = p + bw; if fillMask[np] && inDist[np] > nd { inDist[np] = nd; queue.append(np) } }
        }

        let denom = Float(featherPx + 1)
        for ry in 0..<sh {
            let y = sy0 + ry
            let sy = y + dy
            guard sy >= 0 && sy < bh else { continue }
            let lRow = y * bw
            let slRow = ry * sw
            let sRow = sy * bw
            let gRow = (donor.roi.y0 + y) * imgW + donor.roi.x0
            for rx in 0..<sw {
                let x = sx0 + rx
                let lp = lRow + x
                guard fillMask[lp] else { continue }
                let sx = x + dx
                guard sx >= 0 && sx < bw else { continue }
                let sp = sRow + sx
                guard donor.safe[sp] else { continue }
                let slp = slRow + rx
                let so = sp * 3
                let go = (gRow + x) * 3
                let cr = Float(min(255, max(0, Int((Float(donor.rgb[so]) + errR[slp]).rounded()))))
                let cg = Float(min(255, max(0, Int((Float(donor.rgb[so + 1]) + errG[slp]).rounded()))))
                let cb = Float(min(255, max(0, Int((Float(donor.rgb[so + 2]) + errB[slp]).rounded()))))
                let d = inDist[lp]
                if d > featherPx {
                    resRGB[go] = UInt8(cr)
                    resRGB[go + 1] = UInt8(cg)
                    resRGB[go + 2] = UInt8(cb)
                } else {
                    let alpha = 0.5 * (1.0 - cos(Float.pi * Float(max(1, d)) / denom))
                    let inv = 1.0 - alpha
                    resRGB[go] = UInt8(min(255, max(0, Int((alpha * cr + inv * Float(origRGB[go])) + 0.5))))
                    resRGB[go + 1] = UInt8(min(255, max(0, Int((alpha * cg + inv * Float(origRGB[go + 1])) + 0.5))))
                    resRGB[go + 2] = UInt8(min(255, max(0, Int((alpha * cb + inv * Float(origRGB[go + 2])) + 0.5))))
                }
            }
        }
    }

    private struct MotionBorrowedFill: Sendable {
        let roi: ROI
        let fillMask: [Bool]
        let rgb: [UInt8]
    }

    private struct UnsafeConstU8PtrBox: @unchecked Sendable {
        let ptr: UnsafePointer<UInt8>
    }

    private struct UnsafeMutFillSliceBox: @unchecked Sendable {
        let ptr: UnsafeMutablePointer<[MotionBorrowedFill]>
    }

    /// Borrows real unmasked background pixels from same-shot donor frames via local
    /// translation matching on surrounding unmasked collar pixels before MI-GAN runs.
    private static func borrowMotionCompensatedThinStrokes(store: MappedFrameStore,
                                                             encodeRange: Range<Int>,
                                                             windowGlobalStart: Int,
                                                             shotIDs: [Int],
                                                             masks: WindowMasks,
                                                             thinStrokeMasks: WindowMasks,
                                                             remaining: WindowMasks,
                                                             searchRadius: Int = 6,
                                                             skipROIsPerFrame: [[ROI]] = []) throws -> [[MotionBorrowedFill]] {
        let N = store.frameCount
        let W = store.width, H = store.height
        var result = [[MotionBorrowedFill]](repeating: [], count: N)
        guard N >= 3, W >= 32, H >= 32 else { return result }

        let totalPx = W * H
        struct FramePlan {
            let frameIdx: Int
            let donorOrder: [Int]
        }

        var plans: [FramePlan] = []
        plans.reserveCapacity(encodeRange.count)
        var neededFrameSet = Set<Int>()

        for i in encodeRange {
            try Task.checkCancellation()
            let gf = windowGlobalStart + i
            guard gf >= 0 && gf < shotIDs.count else { continue }
            let curShotID = shotIDs[gf]

            let thinPtr = UnsafePointer(thinStrokeMasks.framePtr(i))
            let remPtr = UnsafePointer(remaining.framePtr(i))
            var anyThin = false
            for p in 0..<totalPx where thinPtr[p] != 0 && remPtr[p] != 0 {
                anyThin = true
                break
            }
            guard anyThin else { continue }

            var closeCands: [Int] = []
            for j in 0..<N where abs(j - i) >= 2 && abs(j - i) <= searchRadius {
                let cgf = windowGlobalStart + j
                guard cgf >= 0 && cgf < shotIDs.count, shotIDs[cgf] == curShotID else { continue }
                closeCands.append(j)
            }
            guard !closeCands.isEmpty else { continue }

            let donorOrder = closeCands.sorted(by: { abs($0 - i) < abs($1 - i) }).prefix(6).map { $0 }

            neededFrameSet.insert(i)
            for j in donorOrder { neededFrameSet.insert(j) }
            plans.append(FramePlan(frameIdx: i, donorOrder: donorOrder))
        }

        guard !plans.isEmpty else { return result }

        let neededFrames = neededFrameSet.sorted()
        var frameToSlot = [Int](repeating: -1, count: N)
        for (slot, f) in neededFrames.enumerated() {
            frameToSlot[f] = slot
        }

        let slotCount = neededFrames.count
        let unsafeMasks = try WindowMasks(count: slotCount, width: W, height: H)
        defer { unsafeMasks.release() }
        let grayFrames = try WindowMasks(count: slotCount, width: W, height: H)
        defer { grayFrames.release() }

        let outBuf = UnsafeMutablePointer<[MotionBorrowedFill]>.allocate(capacity: plans.count)
        outBuf.initialize(repeating: [], count: plans.count)
        defer {
            outBuf.deinitialize(count: plans.count)
            outBuf.deallocate()
        }
        let outBox = UnsafeMutFillSliceBox(ptr: outBuf)
        let frameToSlotSnapshot = frameToSlot

        try store.withAllFrameBytes { allRGBBase, frameStride in
            let allRGBBox = UnsafeConstU8PtrBox(ptr: allRGBBase)

            // Phase 1: Parallel precompute 1-byte luma & 5x5-dilated (radius 2) unsafe mask per needed frame.
            DispatchQueue.concurrentPerform(iterations: slotCount) { slot in
                if Task.isCancelled { return }
                let f = neededFrames[slot]
                let rgbPtr = allRGBBox.ptr.advanced(by: f * frameStride)
                let gDst = grayFrames.framePtr(slot)
                for p in 0..<totalPx {
                    let o = p * 3
                    gDst[p] = UInt8((Int(rgbPtr[o]) * 38 + Int(rgbPtr[o + 1]) * 75 + Int(rgbPtr[o + 2]) * 15) >> 7)
                }

                let mPtr = UnsafePointer(masks.framePtr(f))
                let uDst = unsafeMasks.framePtr(slot)
                var horizRing = [UInt8](repeating: 0, count: 5 * W)
                horizRing.withUnsafeMutableBufferPointer { hBuf in
                    guard let hBase = hBuf.baseAddress else { return }
                    @inline(__always)
                    func fillHorizRow(_ y: Int, slotRow: Int) {
                        let mRow = mPtr.advanced(by: y * W)
                        let hRow = hBase.advanced(by: slotRow * W)
                        for x in 0..<W {
                            let x0 = x >= 2 ? x - 2 : 0
                            let x1 = x + 2 < W ? x + 2 : W - 1
                            var any: UInt8 = 0
                            for xx in x0...x1 where mRow[xx] != 0 {
                                any = 1; break
                            }
                            hRow[x] = any
                        }
                    }

                    fillHorizRow(0, slotRow: 0)
                    if H > 1 { fillHorizRow(1, slotRow: 1) }
                    if H > 2 { fillHorizRow(min(2, H - 1), slotRow: 2) }
                    for y in 0..<H {
                        if y + 2 < H {
                            fillHorizRow(y + 2, slotRow: (y + 2) % 5)
                        }
                        let y0 = max(0, y - 2), y1 = min(H - 1, y + 2)
                        let outRow = uDst.advanced(by: y * W)
                        for x in 0..<W {
                            var any: UInt8 = 0
                            for yy in y0...y1 {
                                if hBase[(yy % 5) * W + x] != 0 { any = 1; break }
                            }
                            outRow[x] = any
                        }
                    }
                }
            }
            try Task.checkCancellation()

            // Precompute center 0-shift coarse search pattern once (+-4 step 2).
            var baseCenterShifts: [(Int, Int)] = []
            baseCenterShifts.reserveCapacity(25)
            for dy in stride(from: -4, through: 4, by: 2) {
                for dx in stride(from: -4, through: 4, by: 2) {
                    baseCenterShifts.append((dx, dy))
                }
            }
            let centerShifts = baseCenterShifts
            let maxShift = 20
            let ctxR = 12
            let blk = 20

            struct DonorPrep {
                let j: Int
                let rgbPtr: UnsafePointer<UInt8>
                let grayPtr: UnsafePointer<UInt8>
                let unsafePtr: UnsafePointer<UInt8>
                let gDx: Int
                let gDy: Int
            }

            let plansSnapshot = plans
            // Phase 2: Parallel motion-compensated thin-stroke borrowing per active frame.
            DispatchQueue.concurrentPerform(iterations: plansSnapshot.count) { planIdx in
                if Task.isCancelled { return }
                let plan = plansSnapshot[planIdx]
                let i = plan.frameIdx
                let curSlot = frameToSlotSnapshot[i]
                let curGrayPtr = UnsafePointer(grayFrames.framePtr(curSlot))
                let curUnsafePtr = UnsafePointer(unsafeMasks.framePtr(curSlot))
                let curRGBPtr = allRGBBox.ptr.advanced(by: i * frameStride)
                let thinPtr = UnsafePointer(thinStrokeMasks.framePtr(i))
                let remPtr = remaining.framePtr(i)

                var activeThin = [Bool](repeating: false, count: totalPx)
                for p in 0..<totalPx where thinPtr[p] != 0 && remPtr[p] != 0 {
                    activeThin[p] = true
                }
                if i < skipROIsPerFrame.count {
                    for sr in skipROIsPerFrame[i] where !sr.isEmpty {
                        let y0 = max(0, sr.y0 - 2), y1 = min(H, sr.y1 + 2)
                        let x0 = max(0, sr.x0 - 2), x1 = min(W, sr.x1 + 2)
                        for y in y0..<y1 {
                            let row = y * W
                            for x in x0..<x1 { activeThin[row + x] = false }
                        }
                    }
                }

                let grouped = dilateBox(activeThin, w: W, h: H, k: 33)
                let cc = connectedComponents(mask: grouped, w: W, h: H)
                var hist = [Int](repeating: 0, count: 256)
                var frameFills: [MotionBorrowedFill] = []

                for c in 1..<cc.count {
                    if Task.isCancelled { return }
                    let st = cc.stats[c]
                    let compROI = ROI.clamped(x0: st.x0 - 2, y0: st.y0 - 2,
                                              x1: st.x0 + st.w + 3, y1: st.y0 + st.h + 3,
                                              width: W, height: H)
                    let rw = compROI.w, rh = compROI.h
                    guard rw > 0 && rh > 0 else { continue }

                    var compMask = [Bool](repeating: false, count: rw * rh)
                    var compAny = false
                    let lb = Int32(c)
                    for ry in 0..<rh {
                        let gRow = (compROI.y0 + ry) * W + compROI.x0
                        let lRow = ry * rw
                        for rx in 0..<rw {
                            let gp = gRow + rx
                            if activeThin[gp] && cc.labels[gp] == lb {
                                compMask[lRow + rx] = true
                                compAny = true
                            }
                        }
                    }
                    guard compAny else { continue }

                    // Bounded global collar sampling (~<=140 pts) for per-donor translation hint.
                    let gStep = max(6, Int(sqrt(Double(rw * rh) / 140.0)))
                    var globalCollarPts: [(gx: Int, gy: Int, g: Int)] = []
                    globalCollarPts.reserveCapacity(160)
                    for gy in stride(from: compROI.y0, to: compROI.y1, by: gStep) {
                        let row = gy * W
                        for gx in stride(from: compROI.x0, to: compROI.x1, by: gStep) where curUnsafePtr[row + gx] == 0 {
                            globalCollarPts.append((gx, gy, Int(curGrayPtr[row + gx])))
                        }
                    }

                    var preps: [DonorPrep] = []
                    preps.reserveCapacity(plan.donorOrder.count)
                    for j in plan.donorOrder {
                        let dSlot = frameToSlotSnapshot[j]
                        let dGrayPtr = UnsafePointer(grayFrames.framePtr(dSlot))
                        let dUnsafePtr = UnsafePointer(unsafeMasks.framePtr(dSlot))
                        let dRGBPtr = allRGBBox.ptr.advanced(by: j * frameStride)
                        var gBestMAD = Int.max
                        var gDx = 0, gDy = 0
                        if globalCollarPts.count >= 16 {
                            for dy in stride(from: -maxShift, through: maxShift, by: 4) {
                                for dx in stride(from: -maxShift, through: maxShift, by: 4) {
                                    var sum = 0, cnt = 0
                                    for pt in globalCollarPts {
                                        let sx = pt.gx + dx, sy = pt.gy + dy
                                        guard sx >= 0 && sx < W && sy >= 0 && sy < H else { continue }
                                        let sp = sy * W + sx
                                        if dUnsafePtr[sp] == 0 {
                                            sum += abs(pt.g - Int(dGrayPtr[sp]))
                                            cnt += 1
                                        }
                                    }
                                    if cnt >= 16 {
                                        let scaled = (sum * 100) / cnt
                                        if scaled < gBestMAD { gBestMAD = scaled; gDx = dx; gDy = dy }
                                    }
                                }
                            }
                        }
                        preps.append(DonorPrep(j: j, rgbPtr: dRGBPtr, grayPtr: dGrayPtr,
                                               unsafePtr: dUnsafePtr, gDx: gDx, gDy: gDy))
                    }

                    var bestErr = [Float](repeating: Float.greatestFiniteMagnitude, count: rw * rh)
                    var bestRGB = [UInt8](repeating: 0, count: rw * rh * 3)
                    for ry in 0..<rh {
                        let srcOff = ((compROI.y0 + ry) * W + compROI.x0) * 3
                        let dstOff = ry * rw * 3
                        _ = memcpy(&bestRGB[dstOff], curRGBPtr + srcOff, rw * 3)
                    }
                    var filledAny = [Bool](repeating: false, count: rw * rh)

                    var by0 = 0
                    while by0 < rh {
                        let by1 = min(rh, by0 + blk)
                        var bx0 = 0
                        while bx0 < rw {
                            let bx1 = min(rw, bx0 + blk)
                            var blkMaskedCount = 0
                            for ly in by0..<by1 {
                                let row = ly * rw
                                for lx in bx0..<bx1 where compMask[row + lx] { blkMaskedCount += 1 }
                            }
                            if blkMaskedCount == 0 { bx0 = bx1; continue }

                            let gy0 = max(0, compROI.y0 + by0 - ctxR), gy1 = min(H, compROI.y0 + by1 + ctxR)
                            let gx0 = max(0, compROI.x0 + bx0 - ctxR), gx1 = min(W, compROI.x0 + bx1 + ctxR)

                            var coarsePts: [(gx: Int, gy: Int, g: Int)] = []
                            var finePts: [(gx: Int, gy: Int, r: Int, g: Int, b: Int)] = []
                            coarsePts.reserveCapacity(260)
                            finePts.reserveCapacity(480)
                            for gy in stride(from: gy0, to: gy1, by: 4) {
                                let row = gy * W
                                for gx in stride(from: gx0, to: gx1, by: 4) where curUnsafePtr[row + gx] == 0 {
                                    coarsePts.append((gx, gy, Int(curGrayPtr[row + gx])))
                                }
                            }
                            guard coarsePts.count >= 14 else { bx0 = bx1; continue }

                            for gy in stride(from: gy0, to: gy1, by: 3) {
                                let row = gy * W
                                for gx in stride(from: gx0, to: gx1, by: 3) where curUnsafePtr[row + gx] == 0 {
                                    let o = (row + gx) * 3
                                    finePts.append((gx, gy, Int(curRGBPtr[o]), Int(curRGBPtr[o + 1]), Int(curRGBPtr[o + 2])))
                                }
                            }
                            guard finePts.count >= 20 else { bx0 = bx1; continue }

                            var blkFilledCount = 0
                            var blkMaxErr: Float = 0

                            for prep in preps {
                                if blkFilledCount == blkMaskedCount && blkMaxErr < 2.6 { break }

                                let dGrayPtr = prep.grayPtr
                                let dUnsafePtr = prep.unsafePtr
                                let candRGBPtr = prep.rgbPtr

                                var candShifts = centerShifts
                                if prep.gDx != 0 || prep.gDy != 0 {
                                    candShifts.reserveCapacity(50)
                                    for dy in stride(from: prep.gDy - 4, through: prep.gDy + 4, by: 2) {
                                        guard dy >= -maxShift && dy <= maxShift else { continue }
                                        for dx in stride(from: prep.gDx - 4, through: prep.gDx + 4, by: 2) {
                                            guard dx >= -maxShift && dx <= maxShift else { continue }
                                            if abs(dx) <= 4 && abs(dy) <= 4 && (dx & 1) == 0 && (dy & 1) == 0 { continue }
                                            candShifts.append((dx, dy))
                                        }
                                    }
                                }

                                var bMADScaled = Int.max
                                var bDx = 0, bDy = 0
                                for (dx, dy) in candShifts {
                                    var sum = 0, cnt = 0
                                    for pt in coarsePts {
                                        let sx = pt.gx + dx, sy = pt.gy + dy
                                        guard sx >= 0 && sx < W && sy >= 0 && sy < H else { continue }
                                        let sp = sy * W + sx
                                        if dUnsafePtr[sp] == 0 {
                                            sum += abs(pt.g - Int(dGrayPtr[sp]))
                                            cnt += 1
                                        }
                                    }
                                    if cnt >= 14 && (cnt * 100) >= (coarsePts.count * 65) {
                                        let sc = (sum * 100) / cnt
                                        if sc < bMADScaled { bMADScaled = sc; bDx = dx; bDy = dy }
                                    }
                                }
                                guard bMADScaled < 900 else { continue }

                                var bsr = 0, bsg = 0, bsb = 0, bcnt = 0
                                for pt in finePts {
                                    let sx = pt.gx + bDx, sy = pt.gy + bDy
                                    guard sx >= 0 && sx < W && sy >= 0 && sy < H else { continue }
                                    let sp = sy * W + sx
                                    if dUnsafePtr[sp] == 0 {
                                        let so = sp * 3
                                        bsr += pt.r - Int(candRGBPtr[so])
                                        bsg += pt.g - Int(candRGBPtr[so + 1])
                                        bsb += pt.b - Int(candRGBPtr[so + 2])
                                        bcnt += 1
                                    }
                                }
                                let baseBr = bcnt > 0 ? max(-16, min(16, (bsr + bcnt / 2) / bcnt)) : 0
                                let baseBg = bcnt > 0 ? max(-16, min(16, (bsg + bcnt / 2) / bcnt)) : 0
                                let baseBb = bcnt > 0 ? max(-16, min(16, (bsb + bcnt / 2) / bcnt)) : 0

                                var fMAD = Float.greatestFiniteMagnitude
                                var fDx = bDx, fDy = bDy
                                for dy in (bDy - 1)...(bDy + 1) {
                                    for dx in (bDx - 1)...(bDx + 1) {
                                        var diffSum = 0, cnt = 0
                                        for pt in finePts {
                                            let sx = pt.gx + dx, sy = pt.gy + dy
                                            guard sx >= 0 && sx < W && sy >= 0 && sy < H else { continue }
                                            let sp = sy * W + sx
                                            if dUnsafePtr[sp] == 0 {
                                                let so = sp * 3
                                                let cr = min(255, max(0, Int(candRGBPtr[so]) + baseBr))
                                                let cg = min(255, max(0, Int(candRGBPtr[so + 1]) + baseBg))
                                                let cb = min(255, max(0, Int(candRGBPtr[so + 2]) + baseBb))
                                                diffSum += abs(pt.r - cr) + abs(pt.g - cg) + abs(pt.b - cb)
                                                cnt += 1
                                            }
                                        }
                                        guard cnt >= 20 && (cnt * 100) >= (finePts.count * 65) else { continue }
                                        let mad = Float(diffSum) / Float(cnt * 3)
                                        if mad < fMAD { fMAD = mad; fDx = dx; fDy = dy }
                                    }
                                }
                                guard fMAD < 4.2 else { continue }

                                for k in 0..<256 { hist[k] = 0 }
                                var totalVals = 0, safeFineCnt = 0
                                for pt in finePts {
                                    let sx = pt.gx + fDx, sy = pt.gy + fDy
                                    guard sx >= 0 && sx < W && sy >= 0 && sy < H else { continue }
                                    let sp = sy * W + sx
                                    if dUnsafePtr[sp] == 0 {
                                        let so = sp * 3
                                        let cr = min(255, max(0, Int(candRGBPtr[so]) + baseBr))
                                        let cg = min(255, max(0, Int(candRGBPtr[so + 1]) + baseBg))
                                        let cb = min(255, max(0, Int(candRGBPtr[so + 2]) + baseBb))
                                        hist[abs(pt.r - cr)] += 1
                                        hist[abs(pt.g - cg)] += 1
                                        hist[abs(pt.b - cb)] += 1
                                        totalVals += 3
                                        safeFineCnt += 1
                                    }
                                }
                                guard (safeFineCnt * 100) >= (finePts.count * 65) else { continue }
                                let targetIdx = (totalVals * 85) / 100
                                var acc = 0, p85Val = 255
                                for v in 0..<256 {
                                    acc += hist[v]
                                    if acc > targetIdx { p85Val = v; break }
                                }
                                guard p85Val < 9 else { continue }

                                blkFilledCount = 0
                                blkMaxErr = 0
                                for ly in by0..<by1 {
                                    let sy = compROI.y0 + ly + fDy
                                    guard sy >= 0 && sy < H else { continue }
                                    let lRow = ly * rw
                                    for lx in bx0..<bx1 {
                                        let lp = lRow + lx
                                        guard compMask[lp] else { continue }
                                        let sx = compROI.x0 + lx + fDx
                                        if sx >= 0 && sx < W {
                                            let sp = sy * W + sx
                                            if dUnsafePtr[sp] == 0 && fMAD < bestErr[lp] {
                                                bestErr[lp] = fMAD
                                                let so = sp * 3, lo = lp * 3
                                                bestRGB[lo] = UInt8(min(255, max(0, Int(candRGBPtr[so]) + baseBr)))
                                                bestRGB[lo + 1] = UInt8(min(255, max(0, Int(candRGBPtr[so + 1]) + baseBg)))
                                                bestRGB[lo + 2] = UInt8(min(255, max(0, Int(candRGBPtr[so + 2]) + baseBb)))
                                                filledAny[lp] = true
                                            }
                                        }
                                        if filledAny[lp] {
                                            blkFilledCount += 1
                                            if bestErr[lp] > blkMaxErr { blkMaxErr = bestErr[lp] }
                                        }
                                    }
                                }
                            }
                            bx0 = bx1
                        }
                        by0 = by1
                    }

                    if filledAny.contains(true) {
                        for ly in 0..<rh {
                            let gRow = (compROI.y0 + ly) * W + compROI.x0
                            let lRow = ly * rw
                            for lx in 0..<rw where filledAny[lRow + lx] {
                                remPtr[gRow + lx] = 0
                            }
                        }
                        frameFills.append(MotionBorrowedFill(roi: compROI, fillMask: filledAny, rgb: bestRGB))
                    }
                }
                outBox.ptr[planIdx] = frameFills
            }
            try Task.checkCancellation()
        }

        for (planIdx, plan) in plans.enumerated() {
            result[plan.frameIdx] = outBuf[planIdx]
        }
        return result
    }

    private static func restoreHybridAndEncode(store: MappedFrameStore,
                                               encodeRange: Range<Int>,
                                               windowGlobalStart: Int,
                                               globalPlan: GlobalSubtitlePlan,
                                               options: AutoOptions,
                                               temporalState: TemporalRestoreState,
                                               masks: WindowMasks,
                                               thinStrokeMasks: WindowMasks,
                                               backedBottomLinesPerLocalFrame: [[ROI]],
                                               migan: MiganCoreMLEngine,
                                               writer: AVAssetWriter,
                                               writerInput: AVAssetWriterInput,
                                               adaptor: AVAssetWriterInputPixelBufferAdaptor,
                                               baseProgress: Double, progressSpan: Double,
                                               reporter: MonotonicProgress) async throws {
        let N = store.frameCount
        let W = store.width, H = store.height

        let remaining = try WindowMasks(count: N, width: W, height: H)
        defer { remaining.release() }
        for i in 0..<N {
            memcpy(remaining.framePtr(i), masks.framePtr(i), W * H)
        }

        // Stage 0: Same-frame directional-slant ray reconstruction (0A) + cross-frame donor borrowing fallback (0B)
        struct AlignedDonorFill {
            let donor: TopBandDonorSnapshot
            let fillMask: [Bool]
            let origHoleMask: [Bool]
            let dx: Int
            let dy: Int
            let scrim: BilinearScrimModel
            let lowLumaCut: Float
            let highLumaCut: Float
            let maxAnchorY: Int
        }
        struct DeScrimmedPillAction {
            let pill: BottomYCbCrPill
            let strokeMaskInWorkROI: [Bool]
        }
        var deShadowsPerFrame = [[DeShadowModel]](repeating: [], count: N)
        var slantRayFillsPerFrame = [[SlantRayFill]](repeating: [], count: N)
        var alignedDonorFillsPerFrame = [[AlignedDonorFill]](repeating: [], count: N)
        var bottomPillDeScrimsPerFrame = [[DeScrimmedPillAction]](repeating: [], count: N)

        for i in encodeRange {
            try Task.checkCancellation()
            let gf = windowGlobalStart + i
            guard gf >= 0 && gf < globalPlan.totalFrames else { continue }
            let shotID = globalPlan.shotIDs[gf]
            let donors = globalPlan.topDonorsByShot[shotID] ?? []

            let topBoxes = globalPlan.topBoxesPerFrame[gf]
            guard !topBoxes.isEmpty || !donors.isEmpty else { continue }
            let bandH = donors.first?.roi.h ?? min(H, min(Int(Double(H) * 0.42), max((topBoxes.map(\.y1).max() ?? 0) + 220, Int(Double(H) * 0.36))))
            guard bandH >= 32 else { continue }
            let bandROI = ROI(x0: 0, y0: 0, x1: W, y1: bandH)
            let bw = bandROI.w, bh = bandROI.h
            var remBand = remaining.readROI(frame: i, roi: bandROI)
            guard remBand.contains(true) else { continue }
            let origHoleMask = remBand

            let bandPatchRGB = store.readRGBPatch(frame: i, roi: bandROI)
            guard bandPatchRGB.count == bw * bh * 3 else { continue }
            var workingBandRGB = bandPatchRGB

            @inline(__always)
            func rgbLuma(_ arr: [UInt8], _ o: Int) -> Float {
                0.299 * Float(arr[o]) + 0.587 * Float(arr[o + 1]) + 0.114 * Float(arr[o + 2])
            }

            let topLimitY = Int(Double(H) * 0.28)
            for passIdx in 0..<2 {
                if passIdx > 0 && (donors.isEmpty || !remBand.contains(true)) { break }
                let dilKernel = (passIdx == 0) ? 11 : 5
                let grouped = dilateBox(remBand, w: bw, h: bh, k: dilKernel)
                let cc = connectedComponents(mask: grouped, w: bw, h: bh)
                let minCompPts = (passIdx == 0) ? 16 : 4
                let minRingCount = (passIdx == 0) ? 30 : 14
                let minScrimCount = (passIdx == 0) ? 40 : 16
                let minValidPts = (passIdx == 0) ? 24 : 10

                for c in 1..<cc.count {
                    let lb = Int32(c)
                    var compMask = [Bool](repeating: false, count: bw * bh)
                    var compPts: [Int] = []
                    compPts.reserveCapacity(cc.stats[c].area)
                    var minX = bw, maxX = -1, minY = bh, maxY = -1
                    for y in cc.stats[c].y0..<(cc.stats[c].y0 + cc.stats[c].h) {
                        let row = y * bw
                        for x in cc.stats[c].x0..<(cc.stats[c].x0 + cc.stats[c].w) {
                            let p = row + x
                            if remBand[p] && cc.labels[p] == lb {
                                compMask[p] = true
                                compPts.append(p)
                                if x < minX { minX = x }; if x > maxX { maxX = x }
                                if y < minY { minY = y }; if y > maxY { maxY = y }
                            }
                        }
                    }
                    guard compPts.count >= minCompPts, minY <= topLimitY, maxY < bh else { continue }

                    // Detect flat UI window headers below compMask so bright UI chrome never enters ringAnchors or Dirichlet collar
                    var maxAnchorY = bh
                    if let ui = globalPlan.protectedUIRects[gf], !ui.isEmpty {
                        let refY0 = max(2, minY - 14), refY1 = max(refY0 + 1, min(bh, minY))
                        var refSum: Double = 0
                        var refCnt = 0
                        for ry in refY0..<refY1 {
                            let row = ry * bw
                            for rx in minX...maxX where !remBand[row + rx] {
                                refSum += Double(rgbLuma(workingBandRGB, (row + rx) * 3))
                                refCnt += 1
                            }
                        }
                        let scanEnd = min(bh - 1, maxY + 32)
                        if maxY + 1 <= scanEnd {
                            func cleanRowLuma(_ ry: Int) -> (mean: Double, mad: Double, count: Int) {
                                let row = ry * bw
                                var vals: [Double] = []
                                vals.reserveCapacity(maxX - minX + 1)
                                var sum = 0.0
                                for rx in minX...maxX where !remBand[row + rx] {
                                    let l = Double(rgbLuma(workingBandRGB, (row + rx) * 3))
                                    vals.append(l); sum += l
                                }
                                guard !vals.isEmpty else { return (0, 0, 0) }
                                let mean = sum / Double(vals.count)
                                var madSum = 0.0
                                for v in vals { madSum += abs(v - mean) }
                                return (mean, madSum / Double(vals.count), vals.count)
                            }
                            let fallbackRef = cleanRowLuma(max(0, minY)).mean
                            let topRefLuma = refCnt > 0 ? (refSum / Double(refCnt)) : fallbackRef
                            let uiOverlapsX = (ui.x1 > minX - 16 && ui.x0 < maxX + 16)
                            for y in (maxY + 1)...scanEnd {
                                if uiOverlapsX && y >= ui.y0 - 4 {
                                    maxAnchorY = max(maxY + 1, y - 3)
                                    break
                                }
                                let curRow = cleanRowLuma(y)
                                guard curRow.count >= 8 else { continue }
                                if abs(curRow.mean - topRefLuma) > 38.0 && curRow.mad < 18.0 {
                                    maxAnchorY = max(maxY + 1, y - 3)
                                    break
                                }
                                if y - 4 > maxY {
                                    let prevRow = cleanRowLuma(y - 4)
                                    if prevRow.count >= 8 && abs(curRow.mean - prevRow.mean) > 20.0 {
                                        maxAnchorY = max(maxY + 1, y - 3)
                                        break
                                    }
                                }
                            }
                        }
                    }

                    // Stage 0-Pre + 0A: Multiplicative de-shadow before tight local-ray slant fill
                    if passIdx == 0 {
                        var activeGrain: (donor: TopBandDonorSnapshot, dx: Int, dy: Int, scale: Float)? = nil
                        if !donors.isEmpty {
                            let isLeftSide = ((minX + maxX) / 2) < bw / 2
                            let xSideMin = isLeftSide ? 0 : (bw * 2) / 5
                            let xSideMax = isLeftSide ? (bw * 3) / 5 : bw
                            var dsMinX = minX, dsMaxX = maxX, dsMinY = minY, dsMaxY = maxY
                            for y in 0..<bh {
                                let row = y * bw
                                for x in xSideMin..<xSideMax where origHoleMask[row + x] {
                                    if x < dsMinX { dsMinX = x }
                                    if x > dsMaxX { dsMaxX = x }
                                    if y < dsMinY { dsMinY = y }
                                    if y > dsMaxY { dsMaxY = y }
                                }
                            }
                            let scrimSlotKey = shotID * 2 + (isLeftSide ? 0 : 1)
                            let alreadyDeShadowed = deShadowsPerFrame[i].contains { existing in
                                let ovW = min(existing.sx1, dsMaxX + 240) - max(existing.sx0, dsMinX - 240)
                                let ovH = min(existing.sy1, dsMaxY + 160) - max(existing.sy0, dsMinY - 160)
                                return ovW > max(40, (dsMaxX - dsMinX) / 2) && ovH > 0
                            }
                            if !alreadyDeShadowed,
                               let deShadowOut = fitMultiplicativeDeShadow(
                                   bandROI: bandROI,
                                   origHoleMask: origHoleMask,
                                   bandRGB: workingBandRGB,
                                   donors: donors,
                                   protectedUI: globalPlan.protectedUIRects[gf],
                                   minX: dsMinX, maxX: dsMaxX, minY: dsMinY, maxY: dsMaxY,
                                   hint: temporalState.scrimAlignHints[scrimSlotKey]
                               ) {
                                temporalState.scrimAlignHints[scrimSlotKey] = deShadowOut.hintOut
                                deShadowsPerFrame[i].append(deShadowOut.model)
                                applyMultiplicativeDeShadow(resRGB: &workingBandRGB, imgW: bw,
                                                            model: deShadowOut.model,
                                                            protectedUI: globalPlan.protectedUIRects[gf])
                                let m = deShadowOut.model
                                activeGrain = (m.donor, m.dx, m.dy, (m.gR + m.gG + m.gB) / 3.0)
                            }
                        }

                        if let slantFill = fitDirectionalSlantModel(
                            bandROI: bandROI, compMask: compMask, origHoleMask: origHoleMask,
                            bandPatchRGB: workingBandRGB, bw: bw, bh: bh,
                            minX: minX, maxX: maxX, minY: minY, maxY: maxY, maxAnchorY: maxAnchorY,
                            grainDonor: activeGrain?.donor,
                            grainDx: activeGrain?.dx ?? 0,
                            grainDy: activeGrain?.dy ?? 0,
                            grainScale: activeGrain?.scale ?? 1.0
                        ) {
                            let remPtr = remaining.framePtr(i)
                            for p in compPts {
                                let y = p / bw, x = p - y * bw
                                remBand[p] = false
                                remPtr[(bandROI.y0 + y) * W + (bandROI.x0 + x)] = 0
                            }
                            slantRayFillsPerFrame[i].append(slantFill)
                            let baseBand = workingBandRGB
                            applySlantRayFill(resRGB: &workingBandRGB, origRGB: baseBand, imgW: bw, fill: slantFill)
                            continue
                        }
                    }

                    guard !donors.isEmpty else { continue }

                    // Build clean curtain anchor ring (excluding near-black hair & flat UI headers; never clipping bright highlights)
                    let dil = dilateBox(compMask, w: bw, h: bh, k: 45)
                    var brightAnchors: [(x: Int, y: Int, p: Int, luma: Float)] = []
                    var allAnchors: [(x: Int, y: Int, p: Int, luma: Float)] = []
                    brightAnchors.reserveCapacity(bw * 4)
                    allAnchors.reserveCapacity(bw * 4)
                    let yLo = max(4, minY - 24), yHi = min(bh - 2, min(maxY + 24, maxAnchorY))
                    let xLo = max(2, minX - 24), xHi = min(bw - 2, maxX + 24)
                    guard yHi > yLo && xHi > xLo else { continue }
                    for y in yLo..<yHi {
                        let row = y * bw
                        for x in xLo..<xHi {
                            let p = row + x
                            guard dil[p] && !remBand[p] else { continue }
                            let luma = rgbLuma(workingBandRGB, p * 3)
                            allAnchors.append((x, y, p, luma))
                            if luma >= 40.0 { brightAnchors.append((x, y, p, luma)) }
                        }
                    }
                    let ringAnchors = brightAnchors.count >= minRingCount ? brightAnchors : allAnchors
                    guard ringAnchors.count >= minRingCount else { continue }

                    var sortedLumas = ringAnchors.map(\.luma)
                    sortedLumas.sort()
                    let anchorP05 = sortedLumas[(sortedLumas.count * 5) / 100]
                    let lowLumaCut = Float(max(0.0, min(24.0, Double(anchorP05) - 55.0)))
                    let highLumaCut: Float = 256.0

                    let evalStride = max(1, ringAnchors.count / 260)
                    let evalAnchors = stride(from: 0, to: ringAnchors.count, by: evalStride).map { ringAnchors[$0] }
                    let compStride = max(1, compPts.count / 600)
                    let evalCompPts = stride(from: 0, to: compPts.count, by: compStride).map { compPts[$0] }
                    let midYAnchor = (minY + maxY) / 2

                    func scoreShift(donorIdx: Int, dx: Int, dy: Int) -> Double? {
                        let donor = donors[donorIdx]
                        var safeComp = 0
                        var outlierCnt = 0
                        for p in evalCompPts {
                            let y = p / bw, x = p - y * bw
                            let nx = x + dx, ny = y + dy
                            if nx >= 0 && nx < bw && ny >= 0 && ny < bh {
                                let sp = ny * bw + nx
                                if donor.safe[sp] {
                                    let dLuma = rgbLuma(donor.rgb, sp * 3)
                                    if dLuma >= lowLumaCut && dLuma <= highLumaCut {
                                        safeComp += 1
                                    } else {
                                        outlierCnt += 1
                                    }
                                }
                            }
                        }
                        guard Double(safeComp) >= Double(evalCompPts.count) * 0.90,
                              outlierCnt <= max(2, evalCompPts.count / 80) else { return nil }

                        var validPts: [(x: Int, y: Int, o: Int, so: Int, nx: Int, ny: Int)] = []
                        validPts.reserveCapacity(evalAnchors.count)
                        var sumTopR = 0, sumTopG = 0, sumTopB = 0, topCnt = 0
                        var sumBotR = 0, sumBotG = 0, sumBotB = 0, botCnt = 0
                        for a in evalAnchors {
                            let nx = a.x + dx, ny = a.y + dy
                            guard nx >= 0 && nx < bw && ny >= 0 && ny < bh else { continue }
                            let sp = ny * bw + nx
                            guard donor.safe[sp] else { continue }
                            let so = sp * 3
                            let dLuma = rgbLuma(donor.rgb, so)
                            guard dLuma >= lowLumaCut && dLuma <= highLumaCut else { continue }
                            let o = a.p * 3
                            validPts.append((a.x, a.y, o, so, nx, ny))
                            let dr = Int(workingBandRGB[o]) - Int(donor.rgb[so])
                            let dg = Int(workingBandRGB[o + 1]) - Int(donor.rgb[so + 1])
                            let db = Int(workingBandRGB[o + 2]) - Int(donor.rgb[so + 2])
                            if a.y < midYAnchor {
                                sumTopR += dr; sumTopG += dg; sumTopB += db; topCnt += 1
                            } else {
                                sumBotR += dr; sumBotG += dg; sumBotB += db; botCnt += 1
                            }
                        }
                        guard validPts.count >= max(minValidPts, evalAnchors.count * 2 / 5) else { return nil }
                        let topBias: (Int, Int, Int) = topCnt > 0
                            ? (min(55, max(-55, sumTopR / topCnt)), min(55, max(-55, sumTopG / topCnt)), min(55, max(-55, sumTopB / topCnt)))
                            : (0, 0, 0)
                        let botBias: (Int, Int, Int) = botCnt > 0
                            ? (min(55, max(-55, sumBotR / botCnt)), min(55, max(-55, sumBotG / botCnt)), min(55, max(-55, sumBotB / botCnt)))
                            : topBias
                        let useTop = topCnt > 0 ? topBias : botBias

                        var errs: [Double] = []
                        errs.reserveCapacity(validPts.count)
                        for vp in validPts {
                            let bias = vp.y < midYAnchor ? useTop : botBias
                            let er = abs(Int(workingBandRGB[vp.o]) - min(255, max(0, Int(donor.rgb[vp.so]) + bias.0)))
                            let eg = abs(Int(workingBandRGB[vp.o + 1]) - min(255, max(0, Int(donor.rgb[vp.so + 1]) + bias.1)))
                            let eb = abs(Int(workingBandRGB[vp.o + 2]) - min(255, max(0, Int(donor.rgb[vp.so + 2]) + bias.2)))
                            var err = Double(er + eg + eb) / 3.0
                            if vp.x >= 4 && vp.x + 4 < bw && vp.nx >= 4 && vp.nx + 4 < bw {
                                let tGrad = rgbLuma(workingBandRGB, (vp.y * bw + vp.x + 4) * 3) - rgbLuma(workingBandRGB, (vp.y * bw + vp.x - 4) * 3)
                                let dGrad = rgbLuma(donor.rgb, (vp.ny * bw + vp.nx + 4) * 3) - rgbLuma(donor.rgb, (vp.ny * bw + vp.nx - 4) * 3)
                                err += Double(abs(tGrad - dGrad)) * 0.40
                            }
                            errs.append(err)
                        }
                        errs.sort()
                        let trimCount = max(1, (errs.count * 80) / 100)
                        var sum = 0.0
                        for idx in 0..<trimCount { sum += errs[idx] }
                        return sum / Double(trimCount)
                    }

                    let compMidX = (minX + maxX) / 2
                    let slotKey = shotID * 4 + (passIdx == 0 ? 0 : 2) + (compMidX < bw / 2 ? 0 : 1)
                    var bestDonorIdx = -1, bestDx = 0, bestDy = 0, bestScore = 1e9

                    if let hint = temporalState.topAlignHints[slotKey], hint.donorIdx < donors.count {
                        for dy in (hint.dy - 3)...(hint.dy + 3) {
                            for dx in (hint.dx - 6)...(hint.dx + 6) {
                                if let sc = scoreShift(donorIdx: hint.donorIdx, dx: dx, dy: dy), sc < bestScore {
                                    bestScore = sc; bestDonorIdx = hint.donorIdx; bestDx = dx; bestDy = dy
                                }
                            }
                        }
                    }

                    if bestDonorIdx < 0 || bestScore > 6.8 {
                        bestScore = 1e9; bestDonorIdx = -1
                        for dIdx in 0..<donors.count {
                            var cBestScore = 1e9, cBestDx = 0, cBestDy = 0
                            for dy in stride(from: -20, through: 20, by: 4) {
                                for dx in stride(from: -152, through: 152, by: 8) {
                                    if let sc = scoreShift(donorIdx: dIdx, dx: dx, dy: dy), sc < cBestScore {
                                        cBestScore = sc; cBestDx = dx; cBestDy = dy
                                    }
                                }
                            }
                            if cBestScore < 1e8 {
                                for dy in (cBestDy - 4)...(cBestDy + 4) where abs(dy) <= 24 {
                                    for dx in (cBestDx - 8)...(cBestDx + 8) {
                                        if let sc = scoreShift(donorIdx: dIdx, dx: dx, dy: dy), sc < bestScore {
                                            bestScore = sc; bestDonorIdx = dIdx; bestDx = dx; bestDy = dy
                                        }
                                    }
                                }
                            }
                        }
                    }

                    guard bestDonorIdx >= 0 else { continue }
                    let donor = donors[bestDonorIdx]

                    // Full component safe & outlier check
                    var fullSafe = 0
                    var fullOutlier = 0
                    for p in compPts {
                        let y = p / bw, x = p - y * bw
                        let nx = x + bestDx, ny = y + bestDy
                        if nx >= 0 && nx < bw && ny >= 0 && ny < bh {
                            let sp = ny * bw + nx
                            if donor.safe[sp] {
                                let dLuma = rgbLuma(donor.rgb, sp * 3)
                                if dLuma >= lowLumaCut && dLuma <= highLumaCut {
                                    fullSafe += 1
                                } else {
                                    fullOutlier += 1
                                }
                            }
                        }
                    }
                    guard Double(fullSafe) >= Double(compPts.count) * 0.90,
                          fullOutlier <= max(5, compPts.count / 100) else { continue }

                    // Fit exact 2D bilinear scrim model across clean non-outlier anchors to verify donor quality
                    var scrimSamples: [(x: Int, y: Int, dr: Double, dg: Double, db: Double)] = []
                    var sampleRaw: [(x: Int, y: Int, o: Int, so: Int)] = []
                    scrimSamples.reserveCapacity(ringAnchors.count)
                    sampleRaw.reserveCapacity(ringAnchors.count)
                    for a in ringAnchors {
                        let nx = a.x + bestDx, ny = a.y + bestDy
                        guard nx >= 0 && nx < bw && ny >= 0 && ny < bh else { continue }
                        let sp = ny * bw + nx
                        guard donor.safe[sp] else { continue }
                        let so = sp * 3
                        let dLuma = rgbLuma(donor.rgb, so)
                        guard dLuma >= lowLumaCut && dLuma <= highLumaCut else { continue }
                        let o = a.p * 3
                        scrimSamples.append((
                            a.x, a.y,
                            Double(Int(workingBandRGB[o]) - Int(donor.rgb[so])),
                            Double(Int(workingBandRGB[o + 1]) - Int(donor.rgb[so + 1])),
                            Double(Int(workingBandRGB[o + 2]) - Int(donor.rgb[so + 2]))
                        ))
                        sampleRaw.append((a.x, a.y, o, so))
                    }
                    guard scrimSamples.count >= minScrimCount else { continue }
                    let scrim = fitBilinearScrimModel(samples: scrimSamples, minX: minX, maxX: maxX, minY: minY, maxY: maxY)

                    var allErrs: [Double] = [], leftErrs: [Double] = [], rightErrs: [Double] = []
                    allErrs.reserveCapacity(sampleRaw.count)
                    for sr in sampleRaw {
                        let (offR, offG, offB) = scrim.offsetAt(x: sr.x, y: sr.y)
                        let er = abs(Double(Int(workingBandRGB[sr.o]) - min(255, max(0, Int(donor.rgb[sr.so]) + offR))))
                        let eg = abs(Double(Int(workingBandRGB[sr.o + 1]) - min(255, max(0, Int(donor.rgb[sr.so + 1]) + offG))))
                        let eb = abs(Double(Int(workingBandRGB[sr.o + 2]) - min(255, max(0, Int(donor.rgb[sr.so + 2]) + offB))))
                        let chAvg = (er + eg + eb) / 3.0
                        allErrs.append(chAvg)
                        if sr.x < compMidX { leftErrs.append(chAvg) } else { rightErrs.append(chAvg) }
                    }
                    allErrs.sort(); leftErrs.sort(); rightErrs.sort()
                    let trimN = max(1, (allErrs.count * 82) / 100)
                    let trimMAD = allErrs.prefix(trimN).reduce(0, +) / Double(trimN)
                    let p85 = allErrs[min(allErrs.count - 1, (allErrs.count * 85) / 100)]
                    let leftTrimN = max(1, (leftErrs.count * 82) / 100)
                    let rightTrimN = max(1, (rightErrs.count * 82) / 100)
                    let leftMAD = leftErrs.isEmpty ? trimMAD : (leftErrs.prefix(leftTrimN).reduce(0, +) / Double(leftTrimN))
                    let rightMAD = rightErrs.isEmpty ? trimMAD : (rightErrs.prefix(rightTrimN).reduce(0, +) / Double(rightTrimN))
                    guard trimMAD < 12.5 && p85 < 26.0 && leftMAD < 14.5 && rightMAD < 14.5 else { continue }

                    temporalState.topAlignHints[slotKey] = (bestDonorIdx, bestDx, bestDy)

                    var fillMask = [Bool](repeating: false, count: bw * bh)
                    let remPtr = remaining.framePtr(i)
                    for p in compPts {
                        let y = p / bw, x = p - y * bw
                        let nx = x + bestDx, ny = y + bestDy
                        if nx >= 0 && nx < bw && ny >= 0 && ny < bh {
                            let sp = ny * bw + nx
                            if donor.safe[sp] {
                                let dLuma = rgbLuma(donor.rgb, sp * 3)
                                if dLuma >= lowLumaCut && dLuma <= highLumaCut {
                                    fillMask[p] = true
                                    remBand[p] = false
                                    remPtr[(bandROI.y0 + y) * W + (bandROI.x0 + x)] = 0
                                }
                            }
                        }
                    }
                    let fillEntry = AlignedDonorFill(
                        donor: donor, fillMask: fillMask, origHoleMask: origHoleMask, dx: bestDx, dy: bestDy,
                        scrim: scrim, lowLumaCut: lowLumaCut, highLumaCut: highLumaCut, maxAnchorY: maxAnchorY
                    )
                    alignedDonorFillsPerFrame[i].append(fillEntry)
                    if passIdx == 0 && remBand.contains(true) {
                        let bandBefore = workingBandRGB
                        applyAlignedDonorFill(
                            resRGB: &workingBandRGB, origRGB: bandBefore, imgW: bw,
                            donor: donor, fillMask: fillMask, origHoleMask: origHoleMask,
                            dx: bestDx, dy: bestDy, scrim: scrim,
                            lowLumaCut: lowLumaCut, highLumaCut: highLumaCut, maxAnchorY: maxAnchorY,
                            featherPx: 10
                        )
                    }
                }
            }
        }

        // Stage 0C: Fit exact rounded pills via BT.709 YCbCr bounds, smooth transmission per shot,
        //           apply full-pill de-scrim, and compact masks to glyph strokes only.
        for i in encodeRange {
            try Task.checkCancellation()
            let gf = windowGlobalStart + i
            guard gf >= 0 && gf < globalPlan.totalFrames else { continue }
            let shotID = globalPlan.shotIDs[gf]
            let sortedRaws = backedBottomLinesPerLocalFrame[i].sorted { $0.y0 < $1.y0 }
            guard !sortedRaws.isEmpty else { continue }
            let uiROI = (gf >= 0 && gf < globalPlan.protectedUIRects.count) ? globalPlan.protectedUIRects[gf] : nil

            var succeededPairs: [(raw: ROI, pill: BottomYCbCrPill)] = []
            var failedRaws: [ROI] = []
            for (idx, raw) in sortedRaws.enumerated() {
                if let pill = fitBottomYCbCrPill(store: store, localFrame: i, raw: raw, sortedRaws: sortedRaws, idx: idx, uiROI: uiROI) {
                    succeededPairs.append((raw, pill))
                } else {
                    failedRaws.append(raw)
                }
            }
            guard !succeededPairs.isEmpty else { continue }

            let remPtr = remaining.framePtr(i)
            let thinPtr = thinStrokeMasks.framePtr(i)
            for (raw, pill) in succeededPairs {
                let pBox = paddedBottomRect(x0: Double(raw.x0), y0: Double(raw.y0), x1: Double(raw.x1), y1: Double(raw.y1), W: W, H: H, uiROI: uiROI)
                let wr = pill.workROI
                let cx0 = max(0, min(pBox.x0, wr.x0) - 24)
                let cx1 = min(W, max(pBox.x1, wr.x1) + 24)
                var cy0 = max(0, min(pBox.y0, wr.y0) - 4)
                let cy1 = min(H, max(pBox.y1, wr.y1) + 4)
                if let ui = uiROI, !ui.isEmpty && cx1 > ui.x0 && cx0 < ui.x1 && cy0 < ui.y1 + 4 && cy1 > ui.y1 {
                    cy0 = max(cy0, ui.y1 + 4)
                }
                if cx1 > cx0 && cy1 > cy0 {
                    for y in cy0..<cy1 {
                        let row = y * W
                        for x in cx0..<cx1 {
                            remPtr[row + x] = 0
                            thinPtr[row + x] = 0
                        }
                    }
                }
            }
            for fRaw in failedRaws {
                let pBox = paddedBottomRect(x0: Double(fRaw.x0), y0: Double(fRaw.y0), x1: Double(fRaw.x1), y1: Double(fRaw.y1), W: W, H: H, uiROI: uiROI)
                rasterizeRoundedRectMask(roi: pBox, W: W, H: H, radius: min(6, pBox.h / 5), into: remPtr)
            }

            _ = thinPtr
            succeededPairs.sort { $0.pill.pillROI.y0 < $1.pill.pillROI.y0 }
            for (pIdx, pair) in succeededPairs.enumerated() {
                let raw = pair.raw
                let smoothedPill = pair.pill

                let pROI = smoothedPill.pillROI
                var my0 = pROI.y0 - 2
                var my1 = pROI.y1 + 2
                if pIdx > 0 {
                    let prevBot = succeededPairs[pIdx - 1].pill.pillROI.y1
                    if pROI.y0 - prevBot >= 6 { my0 = max(prevBot + 2, my0) }
                }
                if pIdx + 1 < succeededPairs.count {
                    let nextTop = succeededPairs[pIdx + 1].pill.pillROI.y0
                    if nextTop - pROI.y1 >= 6 { my1 = min(nextTop - 2, my1) }
                }
                if let ui = uiROI, !ui.isEmpty && pROI.x1 > ui.x0 && pROI.x0 < ui.x1 && my0 < ui.y1 + 4 && my1 > ui.y1 {
                    my0 = max(my0, ui.y1 + 4)
                }
                let mx0 = max(0, min(pROI.x0 - 2, raw.x0 - 6))
                let mx1 = min(W, max(pROI.x1 + 2, raw.x1 + 6))
                let tightBox = ROI.clamped(x0: mx0, y0: my0, x1: mx1, y1: my1, width: W, height: H)
                guard !tightBox.isEmpty else { continue }

                let rad = min(max(4, smoothedPill.cornerRadius), max(2, tightBox.h / 4))
                rasterizeRoundedRectMask(roi: tightBox, W: W, H: H, radius: rad, into: remPtr)

                let wROI = smoothedPill.workROI
                let ww = wROI.w
                let hasTop = (pROI.h > 58 && smoothedPill.topMarginEndY > pROI.y0 + 3 && smoothedPill.topRevealCols.count == ww && smoothedPill.topRevealCols.contains(true))
                let hasBot = (pROI.h > 58 && smoothedPill.botMarginStartY < pROI.y1 - 3 && smoothedPill.botRevealCols.count == ww && smoothedPill.botRevealCols.contains(true))
                if hasTop || hasBot {
                    bottomPillDeScrimsPerFrame[i].append(
                        DeScrimmedPillAction(pill: smoothedPill, strokeMaskInWorkROI: [])
                    )
                    func edgeDist(_ cols: [Bool]) -> [Int] {
                        let n = cols.count
                        var dist = [Int](repeating: 0, count: n)
                        var d = 0
                        for x in 0..<n {
                            d = cols[x] ? (d + 1) : 0
                            dist[x] = d > 0 ? (d - 1) : 0
                        }
                        d = 0
                        for x in stride(from: n - 1, through: 0, by: -1) {
                            d = cols[x] ? (d + 1) : 0
                            if cols[x] { dist[x] = min(dist[x], d - 1) }
                        }
                        return dist
                    }
                    if hasTop {
                        let distT = edgeDist(smoothedPill.topRevealCols)
                        let clearY0 = max(tightBox.y0, pROI.y0 - 2)
                        for wx in 0..<ww where smoothedPill.topRevealCols[wx] {
                            let gx = wROI.x0 + wx
                            guard gx >= tightBox.x0 && gx < tightBox.x1 else { continue }
                            let colTargetY = (smoothedPill.topColEndY.count == ww && smoothedPill.topColEndY[wx] > smoothedPill.topMarginEndY)
                                ? smoothedPill.topColEndY[wx] : smoothedPill.topMarginEndY
                            let depth = colTargetY - pROI.y0
                            let colEndY = min(tightBox.y1, pROI.y0 + (depth * min(8, distT[wx] + 1)) / 8)
                            if colEndY > clearY0 {
                                for gy in clearY0..<colEndY {
                                    remPtr[gy * W + gx] = 0
                                }
                            }
                        }
                    }
                    if hasBot {
                        let distB = edgeDist(smoothedPill.botRevealCols)
                        let depth = pROI.y1 - smoothedPill.botMarginStartY
                        let clearY1 = min(tightBox.y1, pROI.y1 + 2)
                        for wx in 0..<ww where smoothedPill.botRevealCols[wx] {
                            let gx = wROI.x0 + wx
                            guard gx >= tightBox.x0 && gx < tightBox.x1 else { continue }
                            let colStartY = max(tightBox.y0, pROI.y1 - (depth * min(8, distB[wx] + 1)) / 8)
                            if clearY1 > colStartY {
                                for gy in colStartY..<clearY1 {
                                    remPtr[gy * W + gx] = 0
                                }
                            }
                        }
                    }
                }
            }
        }

        // Stage 1: Check sometimes-clean pixels across the entire window (including Halo frames)
        let totalPx = W * H
        let wordCount = (totalPx + 7) / 8
        let fullWords = totalPx / 8
        let wordByteLimit = fullWords * 8
        var everWords = [UInt64](repeating: 0, count: wordCount)
        var allWords = [UInt64](repeating: 0x0101_0101_0101_0101, count: wordCount)
        everWords.withUnsafeMutableBufferPointer { everBuf in
            allWords.withUnsafeMutableBufferPointer { allBuf in
                for i in 0..<N {
                    let srcRaw = UnsafeRawPointer(masks.framePtr(i))
                    for wIdx in 0..<fullWords {
                        let m = srcRaw.loadUnaligned(fromByteOffset: wIdx * 8, as: UInt64.self)
                        everBuf[wIdx] |= m
                        allBuf[wIdx] &= m
                    }
                }
            }
        }
        if wordByteLimit < totalPx {
            everWords.withUnsafeMutableBytes { evRaw in
                allWords.withUnsafeMutableBytes { alRaw in
                    let evPtr = evRaw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                    let alPtr = alRaw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                    for i in 0..<N {
                        let srcBytes = masks.framePtr(i)
                        for p in wordByteLimit..<totalPx {
                            let m = srcBytes[p]
                            evPtr[p] |= m
                            alPtr[p] &= m
                        }
                    }
                }
            }
        }

        var scX0 = W, scY0 = H, scX1 = -1, scY1 = -1
        everWords.withUnsafeBytes { evRaw in
            allWords.withUnsafeBytes { alRaw in
                let evBytes = evRaw.bindMemory(to: UInt8.self)
                let alBytes = alRaw.bindMemory(to: UInt8.self)
                for y in 0..<H {
                    let row = y * W
                    for x in 0..<W {
                        let p = row + x
                        if evBytes[p] != 0 && alBytes[p] == 0 {
                            if x < scX0 { scX0 = x }
                            if x > scX1 { scX1 = x }
                            if y < scY0 { scY0 = y }
                            if y > scY1 { scY1 = y }
                        }
                    }
                }
            }
        }

        struct TemporalFill: Sendable { let roi: ROI; let fillMask: [Bool]; let srcFrame: Int }
        var temporalFillsPerFrame = [[TemporalFill]](repeating: [], count: N)

        if scX1 >= scX0 && scY1 >= scY0 {
            let scROI = ROI.clamped(x0: scX0 - 12, y0: scY0 - 12,
                                    x1: scX1 + 13, y1: scY1 + 13, width: W, height: H)
            let sw = scROI.w, sh = scROI.h
            if sw > 0 && sh > 0 {
                var sometimesCleanROI = [Bool](repeating: false, count: sw * sh)
                everWords.withUnsafeBytes { evRaw in
                    allWords.withUnsafeBytes { alRaw in
                        let evBytes = evRaw.bindMemory(to: UInt8.self)
                        let alBytes = alRaw.bindMemory(to: UInt8.self)
                        for y in 0..<sh {
                            let gRow = (scROI.y0 + y) * W + scROI.x0
                            let lRow = y * sw
                            for x in 0..<sw {
                                let gp = gRow + x
                                sometimesCleanROI[lRow + x] = (evBytes[gp] != 0) && (alBytes[gp] == 0)
                            }
                        }
                    }
                }
                let dilClean = dilateBox(sometimesCleanROI, w: sw, h: sh, k: 11)
                let cc = connectedComponents(mask: dilClean, w: sw, h: sh)
                for c in 1..<cc.count {
                    let st = cc.stats[c]
                    if st.area < 20 { continue }
                    let roi = ROI.clamped(x0: scROI.x0 + st.x0 - 14, y0: scROI.y0 + st.y0 - 14,
                                          x1: scROI.x0 + st.x0 + st.w + 14, y1: scROI.y0 + st.y0 + st.h + 14,
                                          width: W, height: H)
                    let rw = roi.w, rh = roi.h
                    guard rw > 0 && rh > 0 else { continue }
                    let roiMask = (0..<N).map { masks.readROI(frame: $0, roi: roi) }

                    for i in encodeRange {
                        try Task.checkCancellation()
                        let remNow = remaining.readROI(frame: i, roi: roi)
                        if !remNow.contains(true) { continue }
                        let mi = roiMask[i]
                        if !mi.contains(true) { continue }
                        // Require >= 98% clean inside safety-expanded mask on donor frame
                        let miSafe = dilateBox(mi, w: rw, h: rh, k: 7)
                        let safeIdx = (0..<(rw * rh)).filter { miSafe[$0] }
                        guard !safeIdx.isEmpty else { continue }
                        let maxAllowedOverlap = max(0, safeIdx.count / 50) // <= 2% overlap

                        var cands: [Int] = []
                        for f in 0..<N where f != i {
                            var maskedCnt = 0
                            let mf = roiMask[f]
                            for p in safeIdx where mf[p] {
                                maskedCnt += 1
                                if maskedCnt > maxAllowedOverlap { break }
                            }
                            if maskedCnt <= maxAllowedOverlap { cands.append(f) }
                        }
                        if cands.isEmpty || (Double(st.w) > 0.5 * Double(W) && cands.count < 8) { continue }

                        let dilMi = dilateBox(mi, w: rw, h: rh, k: 11)
                        let ringIdx = (0..<(rw * rh)).filter { dilMi[$0] && !mi[$0] }
                        if ringIdx.isEmpty { continue }

                        var ringFrameOffsets = [Int](repeating: 0, count: ringIdx.count)
                        for idx in 0..<ringIdx.count {
                            let p = ringIdx[idx]
                            let r = p / rw
                            let col = p - r * rw
                            ringFrameOffsets[idx] = ((roi.y0 + r) * W + (roi.x0 + col)) * 3
                        }
                        var curRingRGB = [UInt8](repeating: 0, count: ringIdx.count * 3)
                        store.withFrameBytes(i) { curPtr in
                            for idx in 0..<ringFrameOffsets.count {
                                let off = ringFrameOffsets[idx]
                                let d = idx * 3
                                curRingRGB[d] = curPtr[off]
                                curRingRGB[d + 1] = curPtr[off + 1]
                                curRingRGB[d + 2] = curPtr[off + 2]
                            }
                        }

                        // Partition ring into left/right halves to reject partial-body motion ghosts
                        let midX = rw / 2
                        let ringIsLeft = ringIdx.map { ($0 % rw) < midX }

                        let order = cands.sorted { abs($0 - i) < abs($1 - i) }.prefix(24)
                        var bestJ = -1
                        var bestRD = 1e9
                        var hist = [Int](repeating: 0, count: 256)
                        let diffCount = ringIdx.count * 3

                        for j in order {
                            for idx in 0..<256 { hist[idx] = 0 }
                            var sum = 0
                            var leftSum = 0, leftCnt = 0
                            var rightSum = 0, rightCnt = 0
                            store.withFrameBytes(j) { candPtr in
                                for idx in 0..<ringFrameOffsets.count {
                                    let off = ringFrameOffsets[idx]
                                    let d = idx * 3
                                    let dr = abs(Int(curRingRGB[d]) - Int(candPtr[off]))
                                    let dg = abs(Int(curRingRGB[d + 1]) - Int(candPtr[off + 1]))
                                    let db = abs(Int(curRingRGB[d + 2]) - Int(candPtr[off + 2]))
                                    hist[dr] += 1; hist[dg] += 1; hist[db] += 1
                                    let rowSum = dr + dg + db
                                    sum += rowSum
                                    if ringIsLeft[idx] { leftSum += rowSum; leftCnt += 3 }
                                    else { rightSum += rowSum; rightCnt += 3 }
                                }
                            }
                            let (rd, p90) = histogramMeanAndP90(hist: hist, sum: sum, total: diffCount)
                            let leftRD = leftCnt > 0 ? Double(leftSum) / Double(leftCnt) : rd
                            let rightRD = rightCnt > 0 ? Double(rightSum) / Double(rightCnt) : rd
                            if p90 < 8.0 && rd < 3.4 && leftRD < 4.2 && rightRD < 4.2 && rd < bestRD {
                                bestRD = rd
                                bestJ = j
                            }
                        }
                        if bestJ >= 0 {
                            var fill = [Bool](repeating: false, count: rw * rh)
                            let mBest = roiMask[bestJ]
                            var anyFill = false
                            let remPtr = remaining.framePtr(i)
                            for r in 0..<rh {
                                for col in 0..<rw {
                                    let p = r * rw + col
                                    if remNow[p] && mi[p] && !mBest[p] {
                                        fill[p] = true
                                        anyFill = true
                                        remPtr[(roi.y0 + r) * W + (roi.x0 + col)] = 0
                                    }
                                }
                            }
                            if anyFill {
                                temporalFillsPerFrame[i].append(TemporalFill(roi: roi, fillMask: fill, srcFrame: bestJ))
                            }
                        }
                    }
                }
            }
        }

        // Stage 1B: Disabled misaligned frame-to-frame thin-stroke borrowing to prevent pan smear artifacts
        var motionBorrowedFillsPerFrame = [[MotionBorrowedFill]](repeating: [], count: N)

        // Stage 1 output masks are no longer needed once copied into `remaining` and donor fills are built.
        masks.release()

        // Stage 2: Multi-tile 512x512 CoreML MI-GAN + exact TileCache + feathered blending + temporal smoothing
        var fillsPerFrame = temporalFillsPerFrame
        let staticCache = TileCache()
        var preWeights: [Int: [Float]] = [:]
        for ts in [256, 320, 352, 384, 416, 448, 480, 512] {
            preWeights[ts] = makeTileWeight(ts)
        }
        let weightCache = preWeights

        guard let pool = adaptor.pixelBufferPool else {
            throw Error("系统未提供视频像素缓冲池。")
        }

        func restoreSingleFrame(_ i: Int) throws -> [UInt8] {
            let origFrameRGB = try store.readFullFrameRGBThrows(i)
            var frameRGB = origFrameRGB
            guard W >= 32 && H >= 32 else { return frameRGB }

            let gf = windowGlobalStart + i
            let curShotID = (gf >= 0 && gf < globalPlan.shotIDs.count) ? globalPlan.shotIDs[gf] : 0

            let gfProtectedUI = (gf >= 0 && gf < globalPlan.protectedUIRects.count) ? globalPlan.protectedUIRects[gf] : nil
            for ds in deShadowsPerFrame[i] {
                applyMultiplicativeDeShadow(resRGB: &frameRGB, imgW: W, model: ds, protectedUI: gfProtectedUI)
            }
            let preSlantRGB = deShadowsPerFrame[i].isEmpty ? origFrameRGB : frameRGB
            for sFill in slantRayFillsPerFrame[i] {
                applySlantRayFill(resRGB: &frameRGB, origRGB: preSlantRGB, imgW: W, fill: sFill)
            }

            let frameFills = alignedDonorFillsPerFrame[i]
            let hasMultiFill = frameFills.count > 1
            for (fillIdx, aFill) in frameFills.enumerated() {
                let baseRGB = ((fillIdx > 0 && hasMultiFill) || !deShadowsPerFrame[i].isEmpty) ? frameRGB : origFrameRGB
                applyAlignedDonorFill(
                    resRGB: &frameRGB, origRGB: baseRGB, imgW: W,
                    donor: aFill.donor, fillMask: aFill.fillMask, origHoleMask: aFill.origHoleMask,
                    dx: aFill.dx, dy: aFill.dy, scrim: aFill.scrim,
                    lowLumaCut: aFill.lowLumaCut, highLumaCut: aFill.highLumaCut,
                    maxAnchorY: aFill.maxAnchorY,
                    featherPx: 10
                )
            }

            for action in bottomPillDeScrimsPerFrame[i] {
                applyBottomYCbCrPillDeScrim(
                    resRGB: &frameRGB, imgW: W, imgH: H,
                    pill: action.pill
                )
            }

            for fill in fillsPerFrame[i] {
                let srcPatch = store.readRGBPatch(frame: fill.srcFrame, roi: fill.roi)
                let rw = fill.roi.w, rh = fill.roi.h
                guard srcPatch.count == rw * rh * 3 else { continue }
                let coreFill = erodeBox(fill.fillMask, w: rw, h: rh, k: 3)
                for r in 0..<rh {
                    for c in 0..<rw {
                        let p = r * rw + c
                        if fill.fillMask[p] {
                            let d = ((fill.roi.y0 + r) * W + (fill.roi.x0 + c)) * 3
                            let s = p * 3
                            if coreFill[p] {
                                frameRGB[d] = srcPatch[s]
                                frameRGB[d + 1] = srcPatch[s + 1]
                                frameRGB[d + 2] = srcPatch[s + 2]
                            } else {
                                frameRGB[d] = UInt8((Int(frameRGB[d]) + Int(srcPatch[s]) * 2) / 3)
                                frameRGB[d + 1] = UInt8((Int(frameRGB[d + 1]) + Int(srcPatch[s + 1]) * 2) / 3)
                                frameRGB[d + 2] = UInt8((Int(frameRGB[d + 2]) + Int(srcPatch[s + 2]) * 2) / 3)
                            }
                        }
                    }
                }
            }

            let remPtr = UnsafePointer(remaining.framePtr(i))
            for mFill in motionBorrowedFillsPerFrame[i] {
                let rw = mFill.roi.w, rh = mFill.roi.h
                guard mFill.rgb.count == rw * rh * 3 else { continue }
                let coreFill = erodeBox(mFill.fillMask, w: rw, h: rh, k: 3)
                for r in 0..<rh {
                    let gy = mFill.roi.y0 + r
                    for c in 0..<rw {
                        let p = r * rw + c
                        if mFill.fillMask[p] {
                            let gx = mFill.roi.x0 + c
                            let d = (gy * W + gx) * 3
                            let s = p * 3
                            var bordersUnborrowedHole = false
                            if !coreFill[p] {
                                if (gx > 0 && remPtr[gy * W + gx - 1] != 0) ||
                                   (gx + 1 < W && remPtr[gy * W + gx + 1] != 0) ||
                                   (gy > 0 && remPtr[(gy - 1) * W + gx] != 0) ||
                                   (gy + 1 < H && remPtr[(gy + 1) * W + gx] != 0) {
                                    bordersUnborrowedHole = true
                                }
                            }
                            if coreFill[p] || bordersUnborrowedHole {
                                frameRGB[d] = mFill.rgb[s]
                                frameRGB[d + 1] = mFill.rgb[s + 1]
                                frameRGB[d + 2] = mFill.rgb[s + 2]
                            } else {
                                frameRGB[d] = UInt8((Int(frameRGB[d]) + Int(mFill.rgb[s]) * 2) / 3)
                                frameRGB[d + 1] = UInt8((Int(frameRGB[d + 1]) + Int(mFill.rgb[s + 1]) * 2) / 3)
                                frameRGB[d + 2] = UInt8((Int(frameRGB[d + 2]) + Int(mFill.rgb[s + 2]) * 2) / 3)
                            }
                        }
                    }
                }
            }
            var rx0 = W, ry0 = H, rx1 = -1, ry1 = -1
            for y in 0..<H {
                let rowOff = y * W
                for x in 0..<W where remPtr[rowOff + x] != 0 {
                    if x < rx0 { rx0 = x }
                    if x > rx1 { rx1 = x }
                    if y < ry0 { ry0 = y }
                    if y > ry1 { ry1 = y }
                }
            }
            guard rx1 >= rx0 && ry1 >= ry0 else {
                temporalState.prevShotID = curShotID
                temporalState.prevOrigRGB = origFrameRGB
                temporalState.prevRestoredRGB = frameRGB
                return frameRGB
            }

            let roi = ROI.clamped(x0: rx0 - 24, y0: ry0 - 24, x1: rx1 + 25, y1: ry1 + 25, width: W, height: H)
            let rw = roi.w, rhRoi = roi.h
            guard rw > 0 && rhRoi > 0 else {
                temporalState.prevShotID = curShotID
                temporalState.prevOrigRGB = origFrameRGB
                temporalState.prevRestoredRGB = frameRGB
                return frameRGB
            }

            var remROI = [Bool](repeating: false, count: rw * rhRoi)
            let botSplitY = Int(Double(H) * 0.66)
            var remTopROI = [Bool](repeating: false, count: rw * rhRoi)
            var remBotROI = [Bool](repeating: false, count: rw * rhRoi)
            var hasTopROI = false
            var hasBotROI = false
            let thinPtr = UnsafePointer(thinStrokeMasks.framePtr(i))
            var thinROI = [Bool](repeating: false, count: rw * rhRoi)
            for y in roi.y0..<roi.y1 {
                let srcRow = y * W + roi.x0
                let dstRow = (y - roi.y0) * rw
                let isBot = (y >= botSplitY)
                for x in 0..<rw {
                    if thinPtr[srcRow + x] != 0 {
                        thinROI[dstRow + x] = true
                    }
                    if remPtr[srcRow + x] != 0 {
                        remROI[dstRow + x] = true
                        if isBot {
                            remBotROI[dstRow + x] = true
                            hasBotROI = true
                        } else {
                            remTopROI[dstRow + x] = true
                            hasTopROI = true
                        }
                    }
                }
            }

            let grpTop: [Bool]? = hasTopROI ? dilateRect(remTopROI, w: rw, h: rhRoi, kx: 45, ky: 21) : nil
            let grpBot: [Bool]? = hasBotROI ? dilateRect(remBotROI, w: rw, h: rhRoi, kx: 45, ky: 3) : nil
            var grouping = [Bool](repeating: false, count: rw * rhRoi)
            for y in 0..<rhRoi {
                let gy = roi.y0 + y
                let rowOff = y * rw
                if gy < botSplitY {
                    if let gt = grpTop {
                        for x in 0..<rw { grouping[rowOff + x] = gt[rowOff + x] }
                    }
                } else {
                    if let gb = grpBot {
                        for x in 0..<rw { grouping[rowOff + x] = gb[rowOff + x] }
                    }
                }
            }
            let cc = connectedComponents(mask: grouping, w: rw, h: rhRoi)
            var resRGB = frameRGB
            var liveRemROI = remROI

            let cornerSplitY = Int(Double(H) * 0.86)
            func bandPriority(_ c: Int) -> Int {
                let gy0 = roi.y0 + cc.stats[c].y0
                if gy0 < botSplitY { return 0 }
                if gy0 >= cornerSplitY { return 1 }
                return 2
            }
            let compOrder = (1..<cc.count).sorted { a, b in
                let pa = bandPriority(a), pb = bandPriority(b)
                if pa != pb { return pa < pb }
                return cc.stats[a].y0 < cc.stats[b].y0
            }
            for c in compOrder {
                try Task.checkCancellation()
                let st = cc.stats[c]
                var ysMin = rhRoi, ysMax = -1, xsMin = rw, xsMax = -1
                let lb = Int32(c)
                var compMaskROI = [Bool](repeating: false, count: rw * rhRoi)
                for y in st.y0..<(st.y0 + st.h) {
                    let rowOff = y * rw
                    for x in st.x0..<(st.x0 + st.w) {
                        let p = rowOff + x
                        if remROI[p] && cc.labels[p] == lb {
                            compMaskROI[p] = true
                            if y < ysMin { ysMin = y }
                            if y > ysMax { ysMax = y }
                            if x < xsMin { xsMin = x }
                            if x > xsMax { xsMax = x }
                        }
                    }
                }
                guard ysMax >= ysMin && xsMax >= xsMin else { continue }
                let hy0 = roi.y0 + ysMin, hy1 = roi.y0 + ysMax + 1
                let hx0 = roi.x0 + xsMin, hx1 = roi.x0 + xsMax + 1
                let rwComp = hx1 - hx0
                let rh = hy1 - hy0
                let isBottomBand = (hy0 >= Int(Double(H) * 0.66))
                var isThinStrokeComp = false
                for y in ysMin...ysMax where !isThinStrokeComp {
                    let rowOff = y * rw
                    for x in xsMin...xsMax where compMaskROI[rowOff + x] && thinROI[rowOff + x] {
                        isThinStrokeComp = true
                        break
                    }
                }
                let isDeScrimmedL1 = bottomPillDeScrimsPerFrame[i].contains { act in
                    let p = act.pill.pillROI
                    return hx1 > p.x0 && hx0 < p.x1 && hy1 > p.y0 && hy0 < p.y1
                }
                let T: Int
                if isThinStrokeComp {
                    T = min(min(W, H), 512)
                } else if isBottomBand && rh <= 88 {
                    T = min(min(W, H), (!isDeScrimmedL1 && rh <= 58) ? 256 : 512)
                } else {
                    T = adaptiveTileSize(holeW: rwComp, holeH: rh, imgW: W, imgH: H)
                }
                let defaultMargin = max(32, min(T / 4, rh / 2 + 24))
                let ctxMarginX = (rwComp + 64 <= T && rwComp + 2 * defaultMargin > T)
                    ? max(32, (T - rwComp) / 2)
                    : max(defaultMargin, min(96, T / 5))
                let ctxMarginY = (rh + 64 <= T && rh + 2 * defaultMargin > T)
                    ? max(32, (T - rh) / 2)
                    : defaultMargin

                let tileHx0 = isBottomBand ? (hx0 / 16) * 16 : hx0
                let tileHx1 = isBottomBand ? min(W, ((hx1 + 15) / 16) * 16) : hx1
                let xsList: [Int]
                if isBottomBand && T == 512 && W <= 1120 {
                    let midX = (tileHx0 + tileHx1) / 2
                    if hx1 - hx0 <= T - 20 {
                        let txC = max(0, min(W - T, midX - T / 2))
                        xsList = [txC]
                    } else {
                        let txC: Int
                        if hx0 < W / 2 && hx1 > W / 2 {
                            txC = max(0, min(W - T, (((W - T) / 2) / 16) * 16))
                        } else {
                            txC = max(0, min(W - T, midX - T / 2))
                        }
                        let stepX = (T * 5) / 9
                        let txL = max(0, txC - stepX)
                        let txR = min(W - T, txC + stepX)
                        var uniq: [Int] = []
                        for tx in [txL, txC, txR] {
                            if !uniq.contains(tx) { uniq.append(tx) }
                        }
                        xsList = uniq.sorted()
                    }
                } else {
                    xsList = makeEvenStarts(tileHx0, tileHx1, limit: W, tsz: T, margin: ctxMarginX)
                }
                let ysList = makeEvenStarts(hy0, hy1, limit: H, tsz: T, margin: ctxMarginY)
                let ux0 = xsList.first!, ux1 = xsList.last! + T
                let uy0 = ysList.first!, uy1 = ysList.last! + T
                let uw = ux1 - ux0, uh = uy1 - uy0
                let w2d = weightCache[T] ?? makeTileWeight(T)
                let useVoronoi = isBottomBand && T == 512 && xsList.count > 1

                var acc = [Float](repeating: 0, count: uw * uh * 3)
                var wacc = [Float](repeating: 0, count: uw * uh)

                for ty0 in ysList {
                    for (tileIdx, tx0) in xsList.enumerated() {
                        try Task.checkCancellation()
                        var hasHole = false
                        var holeSum = 0
                        var thole = [Bool](repeating: false, count: T * T)
                        var otherHole = [Bool](repeating: false, count: T * T)
                        var anyOtherHole = false
                        for y in 0..<T {
                            let gy = ty0 + y
                            let inRoiY = (gy >= roi.y0 && gy < roi.y1)
                            let rowSrc = gy * W + tx0
                            let roiRow = inRoiY ? ((gy - roi.y0) * rw - roi.x0) : 0
                            let rowDst = y * T
                            for x in 0..<T {
                                let gx = tx0 + x
                                let inRoi = inRoiY && gx >= roi.x0 && gx < roi.x1
                                if isBottomBand {
                                    if inRoi {
                                        let roiIdx = roiRow + gx
                                        if compMaskROI[roiIdx] {
                                            thole[rowDst + x] = true
                                            holeSum += 1
                                            hasHole = true
                                        } else if liveRemROI[roiIdx] {
                                            otherHole[rowDst + x] = true
                                            anyOtherHole = true
                                        }
                                    }
                                } else {
                                    let p = rowSrc + x
                                    let stillRem = inRoi ? liveRemROI[roiRow + gx] : (remPtr[p] != 0)
                                    if stillRem {
                                        thole[rowDst + x] = true
                                        holeSum += 1
                                        if inRoi && cc.labels[roiRow + gx] == lb {
                                            hasHole = true
                                        }
                                    }
                                }
                            }
                        }
                        if !hasHole { continue }

                        var patchRGB = [UInt8](repeating: 0, count: T * T * 3)
                        resRGB.withUnsafeBufferPointer { srcBuf in
                            patchRGB.withUnsafeMutableBufferPointer { dstBuf in
                                guard let srcBase = srcBuf.baseAddress, let dstBase = dstBuf.baseAddress else { return }
                                for y in 0..<T {
                                    let sOff = ((ty0 + y) * W + tx0) * 3
                                    _ = memcpy(dstBase + y * T * 3, srcBase + sOff, T * 3)
                                }
                            }
                        }

                        if isBottomBand && anyOtherHole {
                            for x in 0..<T {
                                var y = 0
                                while y < T {
                                    if !otherHole[y * T + x] {
                                        y += 1
                                        continue
                                    }
                                    let yStart = y
                                    while y < T && otherHole[y * T + x] { y += 1 }
                                    let yEnd = y - 1

                                    var topCnt = 0
                                    var topR: Float = 0, topG: Float = 0, topB: Float = 0
                                    for dy in 1...2 {
                                        let sy = yStart - dy
                                        if sy >= 0 {
                                            let sp = sy * T + x
                                            if !otherHole[sp] && !thole[sp] {
                                                let o = sp * 3
                                                topR += Float(patchRGB[o])
                                                topG += Float(patchRGB[o + 1])
                                                topB += Float(patchRGB[o + 2])
                                                topCnt += 1
                                            }
                                        }
                                    }
                                    var botCnt = 0
                                    var botR: Float = 0, botG: Float = 0, botB: Float = 0
                                    for dy in 1...2 {
                                        let sy = yEnd + dy
                                        if sy < T {
                                            let sp = sy * T + x
                                            if !otherHole[sp] && !thole[sp] {
                                                let o = sp * 3
                                                botR += Float(patchRGB[o])
                                                botG += Float(patchRGB[o + 1])
                                                botB += Float(patchRGB[o + 2])
                                                botCnt += 1
                                            }
                                        }
                                    }
                                    if topCnt > 0 || botCnt > 0 {
                                        let tr = topCnt > 0 ? topR / Float(topCnt) : botR / Float(botCnt)
                                        let tg = topCnt > 0 ? topG / Float(topCnt) : botG / Float(botCnt)
                                        let tb = topCnt > 0 ? topB / Float(topCnt) : botB / Float(botCnt)
                                        let br = botCnt > 0 ? botR / Float(botCnt) : tr
                                        let bg = botCnt > 0 ? botG / Float(botCnt) : tg
                                        let bb = botCnt > 0 ? botB / Float(botCnt) : tb
                                        let span = Float(max(1, (yEnd - yStart) + 2))
                                        for fyIdx in yStart...yEnd {
                                            let t = Float(fyIdx - yStart + 1) / span
                                            let omt = 1.0 - t
                                            let o = (fyIdx * T + x) * 3
                                            patchRGB[o] = UInt8(min(255, max(0, Int(omt * tr + t * br + 0.5))))
                                            patchRGB[o + 1] = UInt8(min(255, max(0, Int(omt * tg + t * bg + 0.5))))
                                            patchRGB[o + 2] = UInt8(min(255, max(0, Int(omt * tb + t * bb + 0.5))))
                                        }
                                    }
                                }
                            }
                        }

                        var vx = [Float](repeating: 1.0, count: T)
                        if useVoronoi {
                            let mL: Float = tileIdx > 0 ? Float(xsList[tileIdx - 1] + tx0 + T) * 0.5 : -1e6
                            let mR: Float = tileIdx + 1 < xsList.count ? Float(tx0 + xsList[tileIdx + 1] + T) * 0.5 : 1e6
                            let halfRamp: Float = 20.0
                            for x in 0..<T {
                                let gx = Float(tx0 + x)
                                let tL = min(Float(1.0), max(Float(0.0), (gx - (mL - halfRamp)) / (2.0 * halfRamp)))
                                let wL = (tileIdx == 0) ? Float(1.0) : (0.5 * (1.0 - cos(Float.pi * tL)))
                                let tR = min(Float(1.0), max(Float(0.0), ((mR + halfRamp) - gx) / (2.0 * halfRamp)))
                                let wR = (tileIdx + 1 == xsList.count) ? Float(1.0) : (0.5 * (1.0 - cos(Float.pi * tR)))
                                vx[x] = max(Float(1e-4), wL * wR)
                            }
                        }

                        let key = TileCache.makeKey(tx0: tx0, ty0: ty0, T: T, holeSum: holeSum, thole: thole)
                        @inline(__always)
                        func accumulateTile<TVal>(_ buf: [TVal], _ toFloat: (TVal) -> Float) {
                            let ax0 = tx0 - ux0, ay0 = ty0 - uy0
                            for y in 0..<T {
                                let dstRow = (ay0 + y) * uw + ax0
                                let srcRow = y * T
                                let vyVal = w2d[srcRow + T / 2]
                                for x in 0..<T {
                                    let wVal = useVoronoi ? (vyVal * vx[x]) : w2d[srcRow + x]
                                    wacc[dstRow + x] += wVal
                                    let ds = (dstRow + x) * 3
                                    let ss = (srcRow + x) * 3
                                    acc[ds] += toFloat(buf[ss]) * wVal
                                    acc[ds + 1] += toFloat(buf[ss + 1]) * wVal
                                    acc[ds + 2] += toFloat(buf[ss + 2]) * wVal
                                }
                            }
                        }

                        if !isThinStrokeComp, let cachedU8 = staticCache.lookup(key, patchRGB: patchRGB, thole: thole) {
                            accumulateTile(cachedU8) { Float($0) }
                        } else {
                            let ranNorm = try migan.runTile(rgbPatch: patchRGB, hole: thole, tileSize: T)
                            var ran: [Float]
                            let shouldRot180 = (options.qualityTier == .seamless)
                                ? ((isThinStrokeComp || !isBottomBand) && T >= 384 && holeSum >= 1200)
                                : (isThinStrokeComp && T == 512 && holeSum >= 4000)
                            if shouldRot180 {
                                let ranRot = try migan.runTile(rgbPatch: patchRGB, hole: thole, tileSize: T, rot180: true)
                                ran = smoothRot180ColorGate(normal: ranNorm, rot180: ranRot, patchRGB: patchRGB, thole: thole, T: T)
                            } else {
                                ran = ranNorm
                            }

                            // Surgical T=512 dark-hair red-dot fallback for T<512 bottom pill tiles:
                            // Keeps T=256 razor-sharp on bright collar/zipper while replacing MI-GAN-256 crimson blobs in dark hair.
                            if isBottomBand && !isThinStrokeComp && T < 512 && W >= 512 && H >= 512 {
                                var rawRedCount = 0
                                for p in 0..<(T * T) where thole[p] {
                                    let o = p * 3
                                    let pr = ran[o], pg = ran[o + 1], pb = ran[o + 2]
                                    if pr >= 20.0 && (pg + pb) <= 44.0 && (pr - 0.5 * (pg + pb)) >= 14.0 {
                                        rawRedCount += 1
                                        if rawRedCount >= 3 { break }
                                    }
                                }
                                if rawRedCount >= 3 {
                                    let strideI = T + 1
                                    var sr = [Float](repeating: 0, count: strideI * strideI)
                                    var sg = [Float](repeating: 0, count: strideI * strideI)
                                    var sb = [Float](repeating: 0, count: strideI * strideI)
                                    var sc = [Float](repeating: 0, count: strideI * strideI)
                                    for y in 0..<T {
                                        let yOff = y * T
                                        let iiRow = (y + 1) * strideI
                                        let prevRow = y * strideI
                                        for x in 0..<T {
                                            let p = yOff + x
                                            let k: Float = thole[p] ? 0 : 1
                                            let ii = iiRow + (x + 1)
                                            let o = p * 3
                                            sr[ii] = k * Float(patchRGB[o]) + sr[ii - 1] + sr[prevRow + x + 1] - sr[prevRow + x]
                                            sg[ii] = k * Float(patchRGB[o + 1]) + sg[ii - 1] + sg[prevRow + x + 1] - sg[prevRow + x]
                                            sb[ii] = k * Float(patchRGB[o + 2]) + sb[ii - 1] + sb[prevRow + x + 1] - sb[prevRow + x]
                                            sc[ii] = k + sc[ii - 1] + sc[prevRow + x + 1] - sc[prevRow + x]
                                        }
                                    }
                                    var bgLumaArr = [Float](repeating: 255.0, count: T * T)
                                    var wRaw = [Float](repeating: 0, count: T * T)
                                    var confirmedRed = 0
                                    let rad = 28
                                    for y in 0..<T {
                                        let y0 = max(0, y - rad), y1 = min(T, y + rad + 1)
                                        let r0 = y0 * strideI, r1 = y1 * strideI
                                        for x in 0..<T {
                                            let p = y * T + x
                                            guard thole[p] else { continue }
                                            let x0 = max(0, x - rad), x1 = min(T, x + rad + 1)
                                            let cnt = sc[r1 + x1] - sc[r0 + x1] - sc[r1 + x0] + sc[r0 + x0]
                                            guard cnt >= 16 else { continue }
                                            let mr = (sr[r1 + x1] - sr[r0 + x1] - sr[r1 + x0] + sr[r0 + x0]) / cnt
                                            let mg = (sg[r1 + x1] - sg[r0 + x1] - sg[r1 + x0] + sg[r0 + x0]) / cnt
                                            let mb = (sb[r1 + x1] - sb[r0 + x1] - sb[r1 + x0] + sb[r0 + x0]) / cnt
                                            let bgLuma = 0.299 * mr + 0.587 * mg + 0.114 * mb
                                            bgLumaArr[p] = bgLuma
                                            guard bgLuma < 48.0 else { continue }
                                            let bgRex = mr - 0.5 * (mg + mb)
                                            let o = p * 3
                                            let pr = ran[o], pg = ran[o + 1], pb = ran[o + 2]
                                            let normRex = pr - 0.5 * (pg + pb)
                                            if bgLuma < 45.0 && pr >= 20.0 && normRex >= 14.0 && normRex > bgRex + 7.0 {
                                                confirmedRed += 1
                                            }
                                            let exc = normRex - max(bgRex + 4.0, 11.0)
                                            if exc > 0 {
                                                wRaw[p] = min(Float(1.0), exc / Float(6.0))
                                            }
                                        }
                                    }
                                    if confirmedRed >= 3 {
                                        let T512 = 512
                                        let tx512 = max(0, min(W - T512, tx0 + T / 2 - T512 / 2))
                                        let ty512 = max(0, min(H - T512, ty0 + T / 2 - T512 / 2))
                                        var thole512 = [Bool](repeating: false, count: T512 * T512)
                                        var other512 = [Bool](repeating: false, count: T512 * T512)
                                        var anyOther512 = false
                                        for y in 0..<T512 {
                                            let gy = ty512 + y
                                            let inRoiY = (gy >= roi.y0 && gy < roi.y1)
                                            let roiRow = inRoiY ? ((gy - roi.y0) * rw - roi.x0) : 0
                                            let rowDst = y * T512
                                            for x in 0..<T512 {
                                                let gx = tx512 + x
                                                if inRoiY && gx >= roi.x0 && gx < roi.x1 {
                                                    let roiIdx = roiRow + gx
                                                    if compMaskROI[roiIdx] {
                                                        thole512[rowDst + x] = true
                                                    } else if liveRemROI[roiIdx] {
                                                        other512[rowDst + x] = true
                                                        anyOther512 = true
                                                    }
                                                }
                                            }
                                        }
                                        var patch512 = [UInt8](repeating: 0, count: T512 * T512 * 3)
                                        resRGB.withUnsafeBufferPointer { srcBuf in
                                            patch512.withUnsafeMutableBufferPointer { dstBuf in
                                                guard let srcBase = srcBuf.baseAddress, let dstBase = dstBuf.baseAddress else { return }
                                                for y in 0..<T512 {
                                                    let sOff = ((ty512 + y) * W + tx512) * 3
                                                    _ = memcpy(dstBase + y * T512 * 3, srcBase + sOff, T512 * 3)
                                                }
                                            }
                                        }
                                        if anyOther512 {
                                            for x in 0..<T512 {
                                                var y = 0
                                                while y < T512 {
                                                    if !other512[y * T512 + x] { y += 1; continue }
                                                    let yStart = y
                                                    while y < T512 && other512[y * T512 + x] { y += 1 }
                                                    let yEnd = y - 1
                                                    var topCnt = 0, topR: Float = 0, topG: Float = 0, topB: Float = 0
                                                    for dy in 1...2 {
                                                        let sy = yStart - dy
                                                        if sy >= 0 && !other512[sy * T512 + x] && !thole512[sy * T512 + x] {
                                                            let o = (sy * T512 + x) * 3
                                                            topR += Float(patch512[o]); topG += Float(patch512[o + 1]); topB += Float(patch512[o + 2]); topCnt += 1
                                                        }
                                                    }
                                                    var botCnt = 0, botR: Float = 0, botG: Float = 0, botB: Float = 0
                                                    for dy in 1...2 {
                                                        let sy = yEnd + dy
                                                        if sy < T512 && !other512[sy * T512 + x] && !thole512[sy * T512 + x] {
                                                            let o = (sy * T512 + x) * 3
                                                            botR += Float(patch512[o]); botG += Float(patch512[o + 1]); botB += Float(patch512[o + 2]); botCnt += 1
                                                        }
                                                    }
                                                    if topCnt > 0 || botCnt > 0 {
                                                        let tr = topCnt > 0 ? topR / Float(topCnt) : botR / Float(botCnt)
                                                        let tg = topCnt > 0 ? topG / Float(topCnt) : botG / Float(botCnt)
                                                        let tb = topCnt > 0 ? topB / Float(topCnt) : botB / Float(botCnt)
                                                        let br = botCnt > 0 ? botR / Float(botCnt) : tr
                                                        let bg = botCnt > 0 ? botG / Float(botCnt) : tg
                                                        let bb = botCnt > 0 ? botB / Float(botCnt) : tb
                                                        let span = Float(max(1, (yEnd - yStart) + 2))
                                                        for fyIdx in yStart...yEnd {
                                                            let t = Float(fyIdx - yStart + 1) / span
                                                            let omt = 1.0 - t
                                                            let o = (fyIdx * T512 + x) * 3
                                                            patch512[o] = UInt8(min(255, max(0, Int(omt * tr + t * br + 0.5))))
                                                            patch512[o + 1] = UInt8(min(255, max(0, Int(omt * tg + t * bg + 0.5))))
                                                            patch512[o + 2] = UInt8(min(255, max(0, Int(omt * tb + t * bb + 0.5))))
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                        let ran512 = try migan.runTile(rgbPatch: patch512, hole: thole512, tileSize: T512)
                                        var redMask = [Bool](repeating: false, count: T * T)
                                        for p in 0..<(T * T) where wRaw[p] > 0.15 { redMask[p] = true }
                                        let dilRed = dilateBox(redMask, w: T, h: T, k: 13)
                                        var dilF = [Float](repeating: 0, count: T * T)
                                        for p in 0..<(T * T) where dilRed[p] { dilF[p] = 1.0 }
                                        let wSm = boxBlurFloat(dilF, w: T, h: T, r: 4)
                                        for y in 0..<T {
                                            let sy512 = (ty0 + y) - ty512
                                            guard sy512 >= 0 && sy512 < T512 else { continue }
                                            for x in 0..<T {
                                                let p = y * T + x
                                                guard thole[p] && bgLumaArr[p] < 52.0 else { continue }
                                                let w = min(Float(1.0), max(wRaw[p], wSm[p]))
                                                guard w > 0.01 else { continue }
                                                let sx512 = (tx0 + x) - tx512
                                                guard sx512 >= 0 && sx512 < T512 else { continue }
                                                let inv = Float(1.0) - w
                                                let o = p * 3
                                                let o5 = (sy512 * T512 + sx512) * 3
                                                ran[o] = inv * ran[o] + w * ran512[o5]
                                                ran[o + 1] = inv * ran[o + 1] + w * ran512[o5 + 1]
                                                ran[o + 2] = inv * ran[o + 2] + w * ran512[o5 + 2]
                                            }
                                        }
                                    }
                                }
                            }
                            let dilHole = dilateBox(thole, w: T, h: T, k: 13)
                            var ringIdx: [Int] = []
                            ringIdx.reserveCapacity(T * 12)
                            for p in 0..<(T * T) where dilHole[p] && !thole[p] { ringIdx.append(p) }
                            if !isThinStrokeComp && !ringIdx.isEmpty {
                                var curRingBytes: [UInt8] = []
                                curRingBytes.reserveCapacity(ringIdx.count * 3)
                                for p in ringIdx {
                                    let o = p * 3
                                    curRingBytes.append(patchRGB[o])
                                    curRingBytes.append(patchRGB[o + 1])
                                    curRingBytes.append(patchRGB[o + 2])
                                }
                                let u8Tile = ran.map { UInt8(min(255, max(0, Int($0 + 0.5)))) }
                                staticCache.store(key, thole: thole, ringIdx: ringIdx, ringVals: curRingBytes, restored: u8Tile)
                            }
                            accumulateTile(ran) { $0 }
                        }
                    }
                }

                let compFeatherPx = isThinStrokeComp ? 3 : (isDeScrimmedL1 ? 1 : (isBottomBand ? 2 : 6))
                blendFeatheredPatch(
                    resRGB: &resRGB, origRGB: frameRGB, imgW: W, imgH: H,
                    compMaskLocal: compMaskROI, roi: roi,
                    acc: acc, wacc: wacc, ux0: ux0, uy0: uy0, uw: uw, uh: uh,
                    featherPx: compFeatherPx,
                    outwardThinBlend: isThinStrokeComp
                )

                // Pure-black card snap (eliminates RGB 1..15 neural residue on pure #000000 end cards)
                var ringLumaSum = 0
                var ringMaxChan = 0
                var ringSampleCnt = 0
                let rY0 = max(0, ysMin - 2), rY1 = min(rhRoi - 1, ysMax + 2)
                let rX0 = max(0, xsMin - 2), rX1 = min(rw - 1, xsMax + 2)
                for ry in stride(from: rY0, through: rY1, by: 2) {
                    let lRow = ry * rw
                    let gRow = (roi.y0 + ry) * W + roi.x0
                    for rx in stride(from: rX0, through: rX1, by: 2) where !compMaskROI[lRow + rx] {
                        let o = (gRow + rx) * 3
                        let r = Int(resRGB[o]), g = Int(resRGB[o + 1]), b = Int(resRGB[o + 2])
                        ringLumaSum += (r * 77 + g * 150 + b * 29) >> 8
                        ringMaxChan = max(ringMaxChan, max(r, max(g, b)))
                        ringSampleCnt += 1
                    }
                }
                if ringSampleCnt >= 16 && Double(ringLumaSum) / Double(ringSampleCnt) < 4.5 && ringMaxChan <= 18 {
                    for ry in rY0...rY1 {
                        let gRow = (roi.y0 + ry) * W + roi.x0
                        for rx in rX0...rX1 {
                            let o = (gRow + rx) * 3
                            if max(Int(resRGB[o]), max(Int(resRGB[o + 1]), Int(resRGB[o + 2]))) <= 20 {
                                resRGB[o] = 0; resRGB[o + 1] = 0; resRGB[o + 2] = 0
                            }
                        }
                    }
                }

                // Motion-gated temporal stabilization (kills flicker without ghosting on motion)
                if temporalState.prevShotID == curShotID &&
                    temporalState.prevOrigRGB.count == W * H * 3 &&
                    temporalState.prevRestoredRGB.count == W * H * 3 {
                    let ringMask = dilateBox(compMaskROI, w: rw, h: rhRoi, k: 21)
                    if isBottomBand && !isThinStrokeComp {
                        let stripW = 48
                        let midCompY = (hy0 + hy1) / 2
                        var prevBestDx = 0
                        var prevStripRefY: Float = 0
                        var hasPrevStripMotion = false
                        var sX0 = xsMin
                        while sX0 <= xsMax {
                            let sX1 = min(xsMax + 1, sX0 + stripW)
                            let rLo = max(0, sX0 - 16), rHi = min(rw, sX1 + 16)
                            var topPts: [(gx: Int, gy: Int)] = []
                            var botPts: [(gx: Int, gy: Int)] = []
                            var stripLumas: [Float] = []
                            for ry in stride(from: 0, to: rhRoi, by: 2) {
                                let gy = roi.y0 + ry
                                let lRow = ry * rw
                                let gRow = gy * W + roi.x0
                                for rx in rLo..<rHi where ringMask[lRow + rx] && !compMaskROI[lRow + rx] && remPtr[gRow + rx] == 0 {
                                    let pt = (roi.x0 + rx, gy)
                                    if gy < midCompY {
                                        topPts.append(pt)
                                    } else {
                                        botPts.append(pt)
                                    }
                                    let go = (gRow + rx) * 3
                                    let lum = 0.2126 * Float(frameRGB[go]) + 0.7152 * Float(frameRGB[go + 1]) + 0.0722 * Float(frameRGB[go + 2])
                                    stripLumas.append(lum)
                                }
                            }
                            let ptsCount = topPts.count + botPts.count
                            if ptsCount >= 12 {
                                stripLumas.sort()
                                let stripRefY = stripLumas[stripLumas.count / 2]
                                let stripHairScale: Float = (stripRefY >= 68.0) ? 1.0 : ((stripRefY <= 58.0) ? 0.22 : (0.22 + 0.78 * (stripRefY - 58.0) / 10.0))

                                func scoreOffset(_ dx: Int, _ dy: Int) -> (all: Double, top: Double, bot: Double) {
                                    var tSum = 0, tCnt = 0
                                    for pt in topPts {
                                        let sx = pt.gx + dx, sy = pt.gy + dy
                                        guard sx >= 0 && sx < W && sy >= 0 && sy < H else { continue }
                                        let go = (pt.gy * W + pt.gx) * 3
                                        let po = (sy * W + sx) * 3
                                        tSum += abs(Int(frameRGB[go]) - Int(temporalState.prevRestoredRGB[po]))
                                            + abs(Int(frameRGB[go + 1]) - Int(temporalState.prevRestoredRGB[po + 1]))
                                            + abs(Int(frameRGB[go + 2]) - Int(temporalState.prevRestoredRGB[po + 2]))
                                        tCnt += 3
                                    }
                                    var bSum = 0, bCnt = 0
                                    for pt in botPts {
                                        let sx = pt.gx + dx, sy = pt.gy + dy
                                        guard sx >= 0 && sx < W && sy >= 0 && sy < H else { continue }
                                        let go = (pt.gy * W + pt.gx) * 3
                                        let po = (sy * W + sx) * 3
                                        bSum += abs(Int(frameRGB[go]) - Int(temporalState.prevRestoredRGB[po]))
                                            + abs(Int(frameRGB[go + 1]) - Int(temporalState.prevRestoredRGB[po + 1]))
                                            + abs(Int(frameRGB[go + 2]) - Int(temporalState.prevRestoredRGB[po + 2]))
                                        bCnt += 3
                                    }
                                    let allCnt = tCnt + bCnt
                                    guard allCnt > 0 else { return (99.0, 99.0, 99.0) }
                                    let allMAD = Double(tSum + bSum) / Double(allCnt)
                                    let topMAD = tCnt > 0 ? (Double(tSum) / Double(tCnt)) : 0.0
                                    let botMAD = bCnt > 0 ? (Double(bSum) / Double(bCnt)) : 0.0
                                    return (allMAD, topMAD, botMAD)
                                }

                                var bestDx = 0, bestDy = 0
                                var bestScore = scoreOffset(0, 0)
                                for dy in -2...2 {
                                    for dx in -7...7 where !(dx == 0 && dy == 0) {
                                        let sc = scoreOffset(dx, dy)
                                        if sc.all + 1e-6 < bestScore.all {
                                            bestScore = sc
                                            bestDx = dx
                                            bestDy = dy
                                        }
                                    }
                                }
                                if hasPrevStripMotion && abs(stripRefY - prevStripRefY) <= 25.0 && abs(bestDx - prevBestDx) > 3 {
                                    bestDx = min(prevBestDx + 3, max(prevBestDx - 3, bestDx))
                                    bestScore = scoreOffset(bestDx, bestDy)
                                }

                                let aliMAD = bestScore.all
                                let edgeMAD = max(topPts.isEmpty ? 0.0 : bestScore.top, botPts.isEmpty ? 0.0 : bestScore.bot)
                                let conf = exp(-pow(aliMAD / 6.5, 2.0)) * exp(-pow(edgeMAD / 8.5, 2.0))
                                if conf > 0.04 {
                                    hasPrevStripMotion = true
                                    prevBestDx = bestDx
                                    prevStripRefY = stripRefY
                                    let movePenalty: Float = (bestDx == 0 && bestDy == 0) ? 1.0
                                        : ((abs(bestDx) <= 1 && abs(bestDy) <= 1) ? 0.65 : 0.35)
                                    let wBase = min(Float(0.58), Float(0.62 * conf)) * stripHairScale * movePenalty
                                    for ry in 0..<rhRoi {
                                        let gy = roi.y0 + ry
                                        let sy = min(H - 1, max(0, gy + bestDy))
                                        let lRow = ry * rw
                                        let gRow = gy * W + roi.x0
                                        let pRow = sy * W
                                        for rx in sX0..<sX1 where compMaskROI[lRow + rx] {
                                            let gx = roi.x0 + rx
                                            let sx = min(W - 1, max(0, gx + bestDx))
                                            let go = (gRow + rx) * 3
                                            let po = (pRow + sx) * 3
                                            let cr = Float(resRGB[go]), cg = Float(resRGB[go + 1]), cb = Float(resRGB[go + 2])
                                            let pr = Float(temporalState.prevRestoredRGB[po])
                                            let pg = Float(temporalState.prevRestoredRGB[po + 1])
                                            let pb = Float(temporalState.prevRestoredRGB[po + 2])
                                            let pd = (abs(cr - pr) + abs(cg - pg) + abs(cb - pb)) / 3.0
                                            if pd < 64.0 {
                                                let pdScale: Float = (pd <= 26.0) ? 1.0 : max(Float(0.0), 1.0 - (pd - 26.0) / 38.0)
                                                let w = wBase * pdScale
                                                let inv = 1.0 - w
                                                resRGB[go] = UInt8(min(255, max(0, Int((w * pr + inv * cr) + 0.5))))
                                                resRGB[go + 1] = UInt8(min(255, max(0, Int((w * pg + inv * cg) + 0.5))))
                                                resRGB[go + 2] = UInt8(min(255, max(0, Int((w * pb + inv * cb) + 0.5))))
                                            }
                                        }
                                    }
                                }
                            }
                            sX0 = sX1
                        }
                    } else {
                        var ringSum = 0, ringCnt = 0
                        for ry in 0..<rhRoi {
                            let gy = roi.y0 + ry
                            let lRow = ry * rw
                            let gRow = gy * W + roi.x0
                            for rx in 0..<rw where ringMask[lRow + rx] && !compMaskROI[lRow + rx] && remPtr[gRow + rx] == 0 {
                                let go = (gRow + rx) * 3
                                ringSum += abs(Int(origFrameRGB[go]) - Int(temporalState.prevOrigRGB[go]))
                                    + abs(Int(origFrameRGB[go + 1]) - Int(temporalState.prevOrigRGB[go + 1]))
                                    + abs(Int(origFrameRGB[go + 2]) - Int(temporalState.prevOrigRGB[go + 2]))
                                ringCnt += 3
                            }
                        }
                        let ringMotion = ringCnt > 0 ? (Double(ringSum) / Double(ringCnt)) : 99.0
                        let motionConf = exp(-pow(ringMotion / 5.5, 2.0))
                        if motionConf > 0.08 {
                            let wBase = Float(0.24 * motionConf)
                            for ry in 0..<rhRoi {
                                let gy = roi.y0 + ry
                                let lRow = ry * rw
                                let gRow = gy * W + roi.x0
                                for rx in 0..<rw where compMaskROI[lRow + rx] {
                                    let go = (gRow + rx) * 3
                                    let cr = Float(resRGB[go]), cg = Float(resRGB[go + 1]), cb = Float(resRGB[go + 2])
                                    let pr = Float(temporalState.prevRestoredRGB[go])
                                    let pg = Float(temporalState.prevRestoredRGB[go + 1])
                                    let pb = Float(temporalState.prevRestoredRGB[go + 2])
                                    let pd = (abs(cr - pr) + abs(cg - pg) + abs(cb - pb)) / 3.0
                                    if pd < 18.0 {
                                        let w = wBase * (1.0 - pd / 18.0)
                                        let inv = 1.0 - w
                                        resRGB[go] = UInt8(min(255, max(0, Int((w * pr + inv * cr) + 0.5))))
                                        resRGB[go + 1] = UInt8(min(255, max(0, Int((w * pg + inv * cg) + 0.5))))
                                        resRGB[go + 2] = UInt8(min(255, max(0, Int((w * pb + inv * cb) + 0.5))))
                                    }
                                }
                            }
                        }
                    }
                }
                for p in 0..<(rw * rhRoi) where compMaskROI[p] {
                    liveRemROI[p] = false
                }
            }

            temporalState.prevShotID = curShotID
            temporalState.prevOrigRGB = origFrameRGB
            temporalState.prevRestoredRGB = resRGB
            return resRGB
        }

        let encodeCount = max(1, encodeRange.count)
        for (offsetIdx, i) in encodeRange.enumerated() {
            try Task.checkCancellation()
            while !writerInput.isReadyForMoreMediaData {
                try Task.checkCancellation()
                guard writer.status == .writing else {
                    throw writer.error ?? Error("视频写入已中断，请检查可用存储空间。")
                }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            try autoreleasepool {
                var frameRGB = try restoreSingleFrame(i)

                var pbOut: CVPixelBuffer?
                guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pbOut) == kCVReturnSuccess,
                      let pb = pbOut else {
                    throw Error("无法分配编码像素缓冲区。")
                }
                CVPixelBufferLockBaseAddress(pb, [])
                if let dstBase = CVPixelBufferGetBaseAddress(pb) {
                    let dstBPR = CVPixelBufferGetBytesPerRow(pb)
                    frameRGB.withUnsafeMutableBytes { rawSrc in
                        var srcBuf = vImage_Buffer(data: rawSrc.baseAddress!, height: vImagePixelCount(H),
                                                   width: vImagePixelCount(W), rowBytes: W * 3)
                        var dstBuf = vImage_Buffer(data: dstBase, height: vImagePixelCount(H),
                                                   width: vImagePixelCount(W), rowBytes: dstBPR)
                        vImageConvert_RGB888toBGRA8888(&srcBuf, nil, 0xFF, &dstBuf, false, vImage_Flags(kvImageNoFlags))
                    }
                }
                CVPixelBufferUnlockBaseAddress(pb, [])
                guard adaptor.append(pb, withPresentationTime: store.ptsList[i]) else {
                    throw writer.error ?? Error("写入输出视频帧失败。")
                }
            }
            deShadowsPerFrame[i] = []
            slantRayFillsPerFrame[i] = []
            alignedDonorFillsPerFrame[i] = []
            bottomPillDeScrimsPerFrame[i] = []
            fillsPerFrame[i] = []
            motionBorrowedFillsPerFrame[i] = []

            if offsetIdx % 4 == 0 || offsetIdx == encodeCount - 1 {
                let frac = baseProgress + progressSpan * Double(offsetIdx + 1) / Double(encodeCount)
                reporter.report(min(0.99, frac), "正在处理当前窗口第 \(offsetIdx + 1)/\(encodeCount) 帧…")
            }
        }
    }

    // MARK: - Compact Numerical, Morphology & Connected Components Helpers

    struct CCStats { let x0: Int; let y0: Int; let w: Int; let h: Int; let area: Int }
    struct CCResult { let count: Int; let labels: [Int32]; let stats: [CCStats] }

    static func connectedComponents(mask: [Bool], w: Int, h: Int) -> CCResult {
        var labels = [Int32](repeating: 0, count: w * h)
        var stats: [CCStats] = [CCStats(x0: 0, y0: 0, w: 0, h: 0, area: 0)]
        var nextLabel: Int32 = 1
        var stack: [Int] = []
        stack.reserveCapacity(512)

        for start in 0..<(w * h) {
            guard mask[start] && labels[start] == 0 else { continue }
            let lb = nextLabel
            nextLabel += 1
            labels[start] = lb
            stack.append(start)
            var minX = w, minY = h, maxX = -1, maxY = -1, area = 0
            while let p = stack.popLast() {
                let y = p / w, x = p - y * w
                if x < minX { minX = x }; if x > maxX { maxX = x }
                if y < minY { minY = y }; if y > maxY { maxY = y }
                area += 1
                let yLo = max(0, y - 1), yHi = min(h - 1, y + 1)
                let xLo = max(0, x - 1), xHi = min(w - 1, x + 1)
                for ny in yLo...yHi {
                    let row = ny * w
                    for nx in xLo...xHi {
                        let np = row + nx
                        if mask[np] && labels[np] == 0 {
                            labels[np] = lb
                            stack.append(np)
                        }
                    }
                }
            }
            stats.append(CCStats(x0: minX, y0: minY, w: maxX - minX + 1, h: maxY - minY + 1, area: area))
        }
        return CCResult(count: Int(nextLabel), labels: labels, stats: stats)
    }

    static func dilateBox(_ mask: [Bool], w: Int, h: Int, k: Int) -> [Bool] {
        dilateRect(mask, w: w, h: h, kx: k, ky: k)
    }

    static func dilateRect(_ mask: [Bool], w: Int, h: Int, kx: Int, ky: Int) -> [Bool] {
        guard w > 0, h > 0, mask.count == w * h else { return mask }
        let rx = kx / 2
        let ry = ky / 2
        var horizExact = [Bool](repeating: false, count: w * h)
        for y in 0..<h {
            let row = y * w
            var count = 0
            for x in 0..<min(w, rx + 1) where mask[row + x] { count += 1 }
            for x in 0..<w {
                if count > 0 { horizExact[row + x] = true }
                let rem = x - rx
                let add = x + rx + 1
                if rem >= 0 && mask[row + rem] { count -= 1 }
                if add < w && mask[row + add] { count += 1 }
            }
        }
        var out = [Bool](repeating: false, count: w * h)
        for x in 0..<w {
            var count = 0
            for y in 0..<min(h, ry + 1) where horizExact[y * w + x] { count += 1 }
            for y in 0..<h {
                if count > 0 { out[y * w + x] = true }
                let rem = y - ry
                let add = y + ry + 1
                if rem >= 0 && horizExact[rem * w + x] { count -= 1 }
                if add < h && horizExact[add * w + x] { count += 1 }
            }
        }
        return out
    }

    static func erodeBox(_ mask: [Bool], w: Int, h: Int, k: Int) -> [Bool] {
        guard w > 0, h > 0, mask.count == w * h else { return mask }
        let r = k / 2
        var horiz = [Bool](repeating: false, count: w * h)
        for y in 0..<h {
            let row = y * w
            var count = 0, win = 0
            for x in 0..<min(w, r + 1) { win += 1; if mask[row + x] { count += 1 } }
            for x in 0..<w {
                if count == win { horiz[row + x] = true }
                let rem = x - r, add = x + r + 1
                if rem >= 0 { win -= 1; if mask[row + rem] { count -= 1 } }
                if add < w { win += 1; if mask[row + add] { count += 1 } }
            }
        }
        var out = [Bool](repeating: false, count: w * h)
        for x in 0..<w {
            var count = 0, win = 0
            for y in 0..<min(h, r + 1) { win += 1; if horiz[y * w + x] { count += 1 } }
            for y in 0..<h {
                if count == win { out[y * w + x] = true }
                let rem = y - r, add = y + r + 1
                if rem >= 0 { win -= 1; if horiz[rem * w + x] { count -= 1 } }
                if add < h { win += 1; if horiz[add * w + x] { count += 1 } }
            }
        }
        return out
    }

    static func morphCloseBox(_ mask: [Bool], w: Int, h: Int, k: Int) -> [Bool] {
        erodeBox(dilateBox(mask, w: w, h: h, k: k), w: w, h: h, k: k)
    }

    static func dilateEllipse(_ mask: [Bool], w: Int, h: Int, k: Int) -> [Bool] {
        guard w > 0, h > 0, mask.count == w * h else { return mask }
        let rx = k / 2, ry = k / 2
        var spans = [(Int, Int)]()
        spans.reserveCapacity(k)
        for dy in -ry...ry {
            let dxMax = Int(floor(Double(rx) * sqrt(max(0.0, 1.0 - Double(dy * dy) / Double(max(1, ry * ry))))))
            spans.append((dy, dxMax))
        }
        var out = mask
        for y in 0..<h {
            let row = y * w
            for x in 0..<w where mask[row + x] {
                for (dy, dxMax) in spans {
                    let ny = y + dy
                    if ny < 0 || ny >= h { continue }
                    let nRow = ny * w
                    let x0 = max(0, x - dxMax), x1 = min(w - 1, x + dxMax)
                    for nx in x0...x1 { out[nRow + nx] = true }
                }
            }
        }
        return out
    }

    static func sobelMagnitude(_ gray: [Float], w: Int, h: Int) -> [Float] {
        var grad = [Float](repeating: 0, count: w * h)
        guard w >= 2, h >= 2 else { return grad }
        for y in 0..<h {
            let ym = max(0, y - 1), yp = min(h - 1, y + 1)
            for x in 0..<w {
                let xm = max(0, x - 1), xp = min(w - 1, x + 1)
                let p00 = gray[ym * w + xm], p01 = gray[ym * w + x], p02 = gray[ym * w + xp]
                let p10 = gray[y * w + xm],                          p12 = gray[y * w + xp]
                let p20 = gray[yp * w + xm], p21 = gray[yp * w + x], p22 = gray[yp * w + xp]
                let gx = (p02 + 2 * p12 + p22) - (p00 + 2 * p10 + p20)
                let gy = (p20 + 2 * p21 + p22) - (p00 + 2 * p01 + p02)
                grad[y * w + x] = hypot(gx, gy)
            }
        }
        return grad
    }

    private static func laplacian3x3(_ gray: [Float], w: Int, h: Int) -> [Float] {
        var out = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            let ym = max(0, y - 1), yp = min(h - 1, y + 1)
            for x in 0..<w {
                let xm = max(0, x - 1), xp = min(w - 1, x + 1)
                out[y * w + x] = 2.0 * (gray[ym * w + xm] + gray[ym * w + xp] + gray[yp * w + xm] + gray[yp * w + xp]) - 8.0 * gray[y * w + x]
            }
        }
        return out
    }

    @inline(__always)
    private static func sampleBilinearGray(_ img: [Float], w: Int, h: Int, x: Float, y: Float) -> Float {
        let cx = max(0, min(Float(w - 1), x)), cy = max(0, min(Float(h - 1), y))
        let x0 = min(w - 1, Int(cx)), x1 = min(w - 1, x0 + 1)
        let y0 = min(h - 1, Int(cy)), y1 = min(h - 1, y0 + 1)
        let fx = cx - Float(x0), fy = cy - Float(y0)
        return img[y0 * w + x0] * (1 - fx) * (1 - fy) +
            img[y0 * w + x1] * fx * (1 - fy) +
            img[y1 * w + x0] * (1 - fx) * fy +
            img[y1 * w + x1] * fx * fy
    }

    @inline(__always)
    private static func sampleBilinearZeroBorder(_ img: [Float], w: Int, h: Int, x: Float, y: Float) -> Float {
        if x < -1 || y < -1 || x > Float(w) || y > Float(h) { return 0 }
        let x0 = Int(floor(x)), y0 = Int(floor(y))
        let fx = x - Float(x0), fy = y - Float(y0)
        @inline(__always) func at(_ xx: Int, _ yy: Int) -> Float {
            (xx >= 0 && xx < w && yy >= 0 && yy < h) ? img[yy * w + xx] : 0
        }
        return at(x0, y0) * (1 - fx) * (1 - fy) +
            at(x0 + 1, y0) * fx * (1 - fy) +
            at(x0, y0 + 1) * (1 - fx) * fy +
            at(x0 + 1, y0 + 1) * fx * fy
    }

    private static func matchTemplateNCCSubpixel(patch: [Float], pw: Int, ph: Int,
                                                 tmpl: [Float], tw: Int, th: Int) -> (Double, Double, Double)? {
        let sw = pw - tw + 1, sh = ph - th + 1
        guard sw > 0 && sh > 0 else { return nil }
        let mCount = Float(tw * th)
        let tMean = tmpl.reduce(0, +) / mCount
        var tZero = [Float](repeating: 0, count: tmpl.count)
        var tSq: Float = 0
        for i in 0..<tmpl.count {
            let v = tmpl[i] - tMean
            tZero[i] = v
            tSq += v * v
        }
        guard tSq > 1e-6 else { return nil }
        let tNorm = sqrt(tSq)

        let iw = pw + 1
        var pSum = [Double](repeating: 0, count: iw * (ph + 1))
        var pSq = [Double](repeating: 0, count: iw * (ph + 1))
        for y in 0..<ph {
            var rS = 0.0, rQ = 0.0
            for x in 0..<pw {
                let v = Double(patch[y * pw + x])
                rS += v; rQ += v * v
                let idx = (y + 1) * iw + (x + 1)
                pSum[idx] = pSum[y * iw + (x + 1)] + rS
                pSq[idx] = pSq[y * iw + (x + 1)] + rQ
            }
        }

        var scores = [Double](repeating: -1.0, count: sw * sh)
        var bestVal = -1.0, bestX = 0, bestY = 0
        patch.withUnsafeBufferPointer { pp in
            tZero.withUnsafeBufferPointer { tp in
                guard let pBase = pp.baseAddress, let tBase = tp.baseAddress else { return }
                for sy in 0..<sh {
                    for sx in 0..<sw {
                        let a = sy * iw + sx, b = sy * iw + sx + tw
                        let c = (sy + th) * iw + sx, d = (sy + th) * iw + sx + tw
                        let sumP = pSum[d] - pSum[b] - pSum[c] + pSum[a]
                        let sqP = pSq[d] - pSq[b] - pSq[c] + pSq[a]
                        let pVar = max(0.0, sqP - (sumP * sumP) / Double(mCount))
                        guard pVar > 1e-6 else { continue }

                        var dot: Float = 0
                        for ty in 0..<th {
                            let pOff = (sy + ty) * pw + sx
                            let tOff = ty * tw
                            var rowDot: Float = 0
                            vDSP_dotpr(pBase + pOff, 1, tBase + tOff, 1, &rowDot, vDSP_Length(tw))
                            dot += rowDot
                        }
                        let ncc = Double(dot) / (Double(tNorm) * sqrt(pVar))
                        scores[sy * sw + sx] = ncc
                        if ncc > bestVal { bestVal = ncc; bestX = sx; bestY = sy }
                    }
                }
            }
        }

        var subX = 0.0, subY = 0.0
        if bestX > 0 && bestX < sw - 1 {
            let l = scores[bestY * sw + bestX - 1], c = scores[bestY * sw + bestX], r = scores[bestY * sw + bestX + 1]
            let denom = l - 2 * c + r
            if abs(denom) > 1e-6 { subX = max(-0.5, min(0.5, 0.5 * (l - r) / denom)) }
        }
        if bestY > 0 && bestY < sh - 1 {
            let u = scores[(bestY - 1) * sw + bestX], c = scores[bestY * sw + bestX], d = scores[(bestY + 1) * sw + bestX]
            let denom = u - 2 * c + d
            if abs(denom) > 1e-6 { subY = max(-0.5, min(0.5, 0.5 * (u - d) / denom)) }
        }
        return (Double(bestX) + subX, Double(bestY) + subY, bestVal)
    }

    private static func patchMedianAndStd(_ patches: [[Float]], w: Int, h: Int) -> ([Float], [Float]) {
        let count = w * h
        let k = patches.count
        var med = [Float](repeating: 0, count: count * 3)
        var stdMap = [Float](repeating: 0, count: count)
        guard k > 0 else { return (med, stdMap) }

        var colBuf = [Float](repeating: 0, count: k)
        for p in 0..<count {
            let o = p * 3
            var stdSum: Float = 0
            for ch in 0..<3 {
                var mean: Float = 0
                for j in 0..<k {
                    let v = patches[j][o + ch]
                    colBuf[j] = v
                    mean += v
                }
                mean /= Float(k)
                var sq: Float = 0
                for j in 0..<k { let d = colBuf[j] - mean; sq += d * d }
                stdSum += sqrt(sq / Float(k))
                med[o + ch] = fastMedianFloat(&colBuf)
            }
            stdMap[p] = stdSum / 3.0
        }
        return (med, stdMap)
    }

    private static func pixelwiseMedianFloat(_ stack: [[Float]], count: Int) -> [Float] {
        let k = stack.count
        var out = [Float](repeating: 0, count: count)
        guard k > 0 else { return out }
        var buf = [Float](repeating: 0, count: k)
        for p in 0..<count {
            for j in 0..<k { buf[j] = stack[j][p] }
            out[p] = fastMedianFloat(&buf)
        }
        return out
    }

    private static func fastMedianFloat(_ vals: inout [Float]) -> Float {
        vals.sort()
        let n = vals.count
        if n == 0 { return 0 }
        return n % 2 == 1 ? vals[n / 2] : 0.5 * (vals[n / 2 - 1] + vals[n / 2])
    }

    static func histogramMeanAndP90(hist: [Int], sum: Int, total: Int) -> (mean: Double, p90: Double) {
        guard total > 0 else { return (0, 0) }
        let idx = 0.90 * Double(total - 1)
        let lo = Int(floor(idx))
        let hi = Int(ceil(idx))
        let f = idx - Double(lo)
        var acc = 0
        var vLo = 0
        var vHi = 0
        var foundLo = false
        for val in 0..<256 {
            acc += hist[val]
            if !foundLo && acc > lo {
                vLo = val
                foundLo = true
            }
            if acc > hi {
                vHi = val
                break
            }
        }
        let p90 = Double(vLo) * (1.0 - f) + Double(vHi) * f
        return (Double(sum) / Double(total), p90)
    }

    static func percentile(_ vals: [Double], _ p: Double) -> Double {
        guard !vals.isEmpty else { return 0 }
        let sorted = vals.sorted()
        let idx = max(0.0, min(Double(sorted.count - 1), (p / 100.0) * Double(sorted.count - 1)))
        let lo = Int(floor(idx)), hi = Int(ceil(idx))
        let f = idx - Double(lo)
        return sorted[lo] * (1.0 - f) + sorted[hi] * f
    }

    static func linspaceInts(_ a: Int, _ b: Int, count: Int) -> [Int] {
        if count <= 1 { return [a] }
        return (0..<count).map { i in
            Int((Double(a) + Double(b - a) * Double(i) / Double(count - 1)).rounded())
        }
    }

    private static func linearInterp(_ x: Double, xs: [Double], ys: [Double]) -> Double {
        guard !xs.isEmpty else { return 0 }
        if x <= xs.first! { return ys.first! }
        if x >= xs.last! { return ys.last! }
        for k in 0..<(xs.count - 1) {
            if x >= xs[k] && x <= xs[k + 1] {
                let d = xs[k + 1] - xs[k]
                let f = d > 1e-9 ? (x - xs[k]) / d : 0
                return ys[k] * (1 - f) + ys[k + 1] * f
            }
        }
        return ys.last!
    }

    private static func linearFit(_ xs: [Double], _ ys: [Double]) -> (Double, Double) {
        let n = Double(xs.count)
        guard n >= 2 else { return (0, ys.first ?? 0) }
        let xm = xs.reduce(0, +) / n, ym = ys.reduce(0, +) / n
        var num = 0.0, den = 0.0
        for i in 0..<xs.count {
            let dx = xs[i] - xm
            num += dx * (ys[i] - ym)
            den += dx * dx
        }
        let a = den > 1e-9 ? num / den : 0
        return (a, ym - a * xm)
    }
}

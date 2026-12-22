import Foundation
import CoreML

extension SubtitleAutoV9Engine {
    // MARK: - CoreML Engine (Shared by Video Auto, Video Manual & Photo Inpainting)

    final class MiganCoreMLEngine: @unchecked Sendable {
        private struct ResizeTable {
            let up0: [Int]
            let up1: [Int]
            let upNx: [Int]
            let upF: [Float]
            let upOmF: [Float]
            let dn0: [Int]
            let dn1: [Int]
            let dnF: [Float]
            let dnOmF: [Float]
        }

        private let model: MLModel
        private let predictLock = NSLock()
        private let poolLock = NSLock()
        private var freeArrays: [MLMultiArray] = []
        private var resizeTables: [Int: ResizeTable] = [:]
        private let inputName: String
        private let outputName: String
        private let inStrides: [Int]

        static func locateCompiledModelURL() -> URL? {
            if let env = ProcessInfo.processInfo.environment["VIDEOSCRIBE_MIGAN_COREML"],
               FileManager.default.fileExists(atPath: env) {
                return URL(fileURLWithPath: env)
            }
            if let u = Bundle.main.url(forResource: "migan_v2_512", withExtension: "mlmodelc", subdirectory: "Models") {
                return u
            }
            if let u = Bundle.main.url(forResource: "migan_v2_512", withExtension: "mlmodelc") {
                return u
            }
            for bundle in Bundle.allBundles {
                if let u = bundle.url(forResource: "migan_v2_512", withExtension: "mlmodelc", subdirectory: "Models") {
                    return u
                }
            }
            #if DEBUG || os(macOS)
            let srcRoot = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Transcription/Models/migan_v2_512.mlmodelc")
            if FileManager.default.fileExists(atPath: srcRoot.path) {
                return srcRoot
            }
            #endif
            return nil
        }

        init() throws {
            guard #available(iOS 18.1, macOS 15.0, *) else {
                throw Error("智能去字幕与AI无痕修补模型需要 iOS 18.1 或更高版本系统，请升级设备系统后重试，或使用无字幕原片恢复。")
            }
            guard let modelURL = Self.locateCompiledModelURL() else {
                throw Error("缺少内置去字幕模型 migan_v2_512.mlmodelc。")
            }
            let cfg = MLModelConfiguration()
            #if targetEnvironment(simulator)
            cfg.computeUnits = .all
            #else
            cfg.computeUnits = .cpuAndNeuralEngine
            #endif
            cfg.allowLowPrecisionAccumulationOnGPU = true
            do {
                self.model = try MLModel(contentsOf: modelURL, configuration: cfg)
            } catch {
                throw Error("无法加载 AI 去字幕模型（\(error.localizedDescription)）。请确认系统版本为 iOS 18.1 或以上。")
            }
            guard let inN = model.modelDescription.inputDescriptionsByName.keys.first,
                  let outN = model.modelDescription.outputDescriptionsByName.keys.first else {
                throw Error("MI-GAN CoreML 模型输入输出签名无效。")
            }
            self.inputName = inN
            self.outputName = outN
            let arr = try MLMultiArray(shape: [1, 4, 512, 512], dataType: .float32)
            self.inStrides = arr.strides.map(\.intValue)
            self.freeArrays.append(arr)
        }

        private func borrowInputArray() throws -> MLMultiArray {
            poolLock.lock()
            if let reused = freeArrays.popLast() {
                poolLock.unlock()
                return reused
            }
            poolLock.unlock()
            return try MLMultiArray(shape: [1, 4, 512, 512], dataType: .float32)
        }

        private func returnInputArray(_ arr: MLMultiArray) {
            poolLock.lock()
            if freeArrays.count < 8 {
                freeArrays.append(arr)
            }
            poolLock.unlock()
        }

        private func getResizeTable(for T: Int) -> ResizeTable {
            poolLock.lock()
            if let existing = resizeTables[T] {
                poolLock.unlock()
                return existing
            }
            poolLock.unlock()

            let sz = 512
            let scale = Float(max(1, T - 1)) / Float(sz - 1)
            var up0 = [Int](repeating: 0, count: sz)
            var up1 = [Int](repeating: 0, count: sz)
            var upNx = [Int](repeating: 0, count: sz)
            var upF = [Float](repeating: 0, count: sz)
            var upOmF = [Float](repeating: 0, count: sz)
            for i in 0..<sz {
                let sF = Float(i) * scale
                let i0 = min(T - 1, Int(sF))
                let f = sF - Float(i0)
                up0[i] = i0
                up1[i] = min(T - 1, i0 + 1)
                upNx[i] = min(T - 1, Int(sF + 0.5))
                upF[i] = f
                upOmF[i] = 1.0 - f
            }

            let invScale = Float(sz - 1) / Float(max(1, T - 1))
            var dn0 = [Int](repeating: 0, count: T)
            var dn1 = [Int](repeating: 0, count: T)
            var dnF = [Float](repeating: 0, count: T)
            var dnOmF = [Float](repeating: 0, count: T)
            for i in 0..<T {
                let sF = Float(i) * invScale
                let i0 = min(sz - 1, Int(sF))
                let f = sF - Float(i0)
                dn0[i] = i0
                dn1[i] = min(sz - 1, i0 + 1)
                dnF[i] = f
                dnOmF[i] = 1.0 - f
            }

            let tbl = ResizeTable(up0: up0, up1: up1, upNx: upNx, upF: upF, upOmF: upOmF,
                                  dn0: dn0, dn1: dn1, dnF: dnF, dnOmF: dnOmF)
            poolLock.lock()
            resizeTables[T] = tbl
            poolLock.unlock()
            return tbl
        }

        /// Prefills hole perimeter via 2-pass boundary diffusion, runs CoreML 512x512 MI-GAN, returns T*T*3 RGB Float32 [0..255].
        func runTile(rgbPatch: [UInt8], hole: [Bool], tileSize T: Int, rot180: Bool = false) throws -> [Float] {
            try autoreleasepool {
                guard T >= 2, rgbPatch.count == T * T * 3, hole.count == T * T else {
                    throw Error("无效的修复块尺寸。")
                }
                let prefilled = prefillHoles(rgb: rgbPatch, hole: hole, w: T, h: T)

                let sz = 512
                let planeSize = sz * sz
                let inv255x2: Float = 2.0 / 255.0

                let inputArray = try borrowInputArray()
                defer { returnInputArray(inputArray) }

                let tbl: ResizeTable? = T == sz ? nil : getResizeTable(for: T)
                inputArray.withUnsafeMutableBytes { rawIn, strides in
                    guard let pBase = rawIn.baseAddress?.assumingMemoryBound(to: Float.self) else { return }
                    let sC = strides[1], sY = strides[2], sX = strides[3]
                    let isContig = (sX == 1 && sY == sz && sC == planeSize)
                    if T == sz && isContig {
                        let pM = pBase
                        let pR = pBase + planeSize
                        let pG = pBase + 2 * planeSize
                        let pB = pBase + 3 * planeSize
                        prefilled.withUnsafeBufferPointer { preBuf in
                            guard let pre = preBuf.baseAddress else { return }
                            for idx in 0..<planeSize {
                                let sIdx = rot180 ? (planeSize - 1 - idx) : idx
                                let known: Float = hole[sIdx] ? 0.0 : 1.0
                                pM[idx] = known - 0.5
                                if known > 0.5 {
                                    let o = sIdx * 3
                                    pR[idx] = Float(pre[o]) * inv255x2 - 1.0
                                    pG[idx] = Float(pre[o + 1]) * inv255x2 - 1.0
                                    pB[idx] = Float(pre[o + 2]) * inv255x2 - 1.0
                                } else {
                                    pR[idx] = 0; pG[idx] = 0; pB[idx] = 0
                                }
                            }
                        }
                    } else if T == sz {
                        let pM = pBase
                        let pR = pBase + sC
                        let pG = pBase + 2 * sC
                        let pB = pBase + 3 * sC
                        prefilled.withUnsafeBufferPointer { preBuf in
                            guard let pre = preBuf.baseAddress else { return }
                            for y in 0..<sz {
                                let sy = rot180 ? (sz - 1 - y) : y
                                let rowSrc = sy * sz
                                let rowDst = y * sY
                                for x in 0..<sz {
                                    let sx = rot180 ? (sz - 1 - x) : x
                                    let sIdx = rowSrc + sx
                                    let off = rowDst + x * sX
                                    if hole[sIdx] {
                                        pM[off] = -0.5
                                        pR[off] = 0; pG[off] = 0; pB[off] = 0
                                    } else {
                                        let o = sIdx * 3
                                        pM[off] = 0.5
                                        pR[off] = Float(pre[o]) * inv255x2 - 1.0
                                        pG[off] = Float(pre[o + 1]) * inv255x2 - 1.0
                                        pB[off] = Float(pre[o + 2]) * inv255x2 - 1.0
                                    }
                                }
                            }
                        }
                    } else if let tbl {
                        let pM = pBase
                        let pR = pBase + sC
                        let pG = pBase + 2 * sC
                        let pB = pBase + 3 * sC
                        prefilled.withUnsafeBufferPointer { preBuf in
                            hole.withUnsafeBufferPointer { holeBuf in
                                guard let pre = preBuf.baseAddress, let hPtr = holeBuf.baseAddress else { return }
                                for dy in 0..<sz {
                                    let rowOff0 = tbl.up0[dy] * T
                                    let rowOff1 = tbl.up1[dy] * T
                                    let fy = tbl.upF[dy], omFy = tbl.upOmF[dy]
                                    let nyOff = tbl.upNx[dy] * T
                                    let outRowM = dy * sY
                                    for dx in 0..<sz {
                                        let offM = outRowM + dx * sX
                                        if hPtr[nyOff + tbl.upNx[dx]] {
                                            pM[offM] = -0.5
                                            pR[offM] = 0; pG[offM] = 0; pB[offM] = 0
                                        } else {
                                            pM[offM] = 0.5
                                            let sx0 = tbl.up0[dx], sx1 = tbl.up1[dx]
                                            let fx = tbl.upF[dx], omFx = tbl.upOmF[dx]
                                            let i00 = (rowOff0 + sx0) * 3
                                            let i01 = (rowOff0 + sx1) * 3
                                            let i10 = (rowOff1 + sx0) * 3
                                            let i11 = (rowOff1 + sx1) * 3
                                            let w00 = omFx * omFy, w01 = fx * omFy, w10 = omFx * fy, w11 = fx * fy
                                            let r = Float(pre[i00]) * w00 + Float(pre[i01]) * w01 + Float(pre[i10]) * w10 + Float(pre[i11]) * w11
                                            let g = Float(pre[i00 + 1]) * w00 + Float(pre[i01 + 1]) * w01 + Float(pre[i10 + 1]) * w10 + Float(pre[i11 + 1]) * w11
                                            let b = Float(pre[i00 + 2]) * w00 + Float(pre[i01 + 2]) * w01 + Float(pre[i10 + 2]) * w10 + Float(pre[i11 + 2]) * w11
                                            pR[offM] = r * inv255x2 - 1.0
                                            pG[offM] = g * inv255x2 - 1.0
                                            pB[offM] = b * inv255x2 - 1.0
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                let provider = try MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(multiArray: inputArray)])
                predictLock.lock()
                let prediction: MLFeatureProvider
                do {
                    prediction = try model.prediction(from: provider)
                    predictLock.unlock()
                } catch {
                    predictLock.unlock()
                    throw error
                }
                guard let outArr = prediction.featureValue(for: outputName)?.multiArrayValue else {
                    throw Error("MI-GAN CoreML 推理未返回图像张量。")
                }
                let os = outArr.strides.map(\.intValue)
                let oc = os[1], oc2 = oc * 2, oy = os[2], ox = os[3]

                var res = [Float](repeating: 0, count: T * T * 3)
                outArr.withUnsafeBytes { rawOut in
                    guard let outPtr = rawOut.baseAddress?.assumingMemoryBound(to: Float.self) else { return }
                    if T == sz {
                        if ox == 1 && oy == sz && oc == planeSize {
                            for idx in 0..<planeSize {
                                let sIdx = rot180 ? (planeSize - 1 - idx) : idx
                                let o = idx * 3
                                res[o] = outPtr[sIdx]
                                res[o + 1] = outPtr[planeSize + sIdx]
                                res[o + 2] = outPtr[2 * planeSize + sIdx]
                            }
                        } else {
                            for y in 0..<sz {
                                let sy = rot180 ? (sz - 1 - y) : y
                                let rOff = sy * oy
                                for x in 0..<sz {
                                    let sx = rot180 ? (sz - 1 - x) : x
                                    let base = rOff + sx * ox
                                    let o = (y * sz + x) * 3
                                    res[o] = outPtr[base]
                                    res[o + 1] = outPtr[oc + base]
                                    res[o + 2] = outPtr[oc2 + base]
                                }
                            }
                        }
                        return
                    }

                    guard let tbl else { return }
                    res.withUnsafeMutableBufferPointer { dstBuf in
                        guard let dst = dstBuf.baseAddress else { return }
                        for ty in 0..<T {
                            let row0 = tbl.dn0[ty] * oy, row1 = tbl.dn1[ty] * oy
                            let fy = tbl.dnF[ty], omFy = tbl.dnOmF[ty]
                            let dstRow = ty * T * 3
                            for tx in 0..<T {
                                let sx0 = tbl.dn0[tx], sx1 = tbl.dn1[tx]
                                let fx = tbl.dnF[tx], omFx = tbl.dnOmF[tx]
                                let w00 = omFx * omFy, w01 = fx * omFy, w10 = omFx * fy, w11 = fx * fy
                                let p00 = row0 + sx0 * ox
                                let p01 = row0 + sx1 * ox
                                let p10 = row1 + sx0 * ox
                                let p11 = row1 + sx1 * ox
                                let o = dstRow + tx * 3
                                dst[o] = outPtr[p00] * w00 + outPtr[p01] * w01 + outPtr[p10] * w10 + outPtr[p11] * w11
                                dst[o + 1] = outPtr[oc + p00] * w00 + outPtr[oc + p01] * w01 + outPtr[oc + p10] * w10 + outPtr[oc + p11] * w11
                                dst[o + 2] = outPtr[oc2 + p00] * w00 + outPtr[oc2 + p01] * w01 + outPtr[oc2 + p10] * w10 + outPtr[oc2 + p11] * w11
                            }
                        }
                    }
                }
                return res
            }
        }

        private func prefillHoles(rgb: [UInt8], hole: [Bool], w: Int, h: Int) -> [UInt8] {
            var holesIdx: [Int] = []
            holesIdx.reserveCapacity(w * h / 8)
            var valid = [Bool](repeating: false, count: w * h)
            for i in 0..<(w * h) {
                if hole[i] { holesIdx.append(i) } else { valid[i] = true }
            }
            if holesIdx.isEmpty { return rgb }

            var out = rgb
            var remaining = holesIdx
            var updates: [(Int, UInt8, UInt8, UInt8)] = []
            updates.reserveCapacity(min(holesIdx.count, w * 4))

            for _ in 0..<2 {
                if remaining.isEmpty { break }
                updates.removeAll(keepingCapacity: true)
                var nextRemaining: [Int] = []
                for idx in remaining {
                    let y = idx / w, x = idx - y * w
                    var sr: Float = 0, sg: Float = 0, sb: Float = 0, sw: Float = 0
                    let yLo = max(0, y - 1), yHi = min(h - 1, y + 1)
                    let xLo = max(0, x - 1), xHi = min(w - 1, x + 1)
                    for yy in yLo...yHi {
                        let rowBase = yy * w
                        for xx in xLo...xHi where !(yy == y && xx == x) {
                            let ni = rowBase + xx
                            if valid[ni] {
                                let wt: Float = (xx == x || yy == y) ? 1.414 : 1.0
                                let o = ni * 3
                                sr += Float(out[o]) * wt
                                sg += Float(out[o + 1]) * wt
                                sb += Float(out[o + 2]) * wt
                                sw += wt
                            }
                        }
                    }
                    if sw > 0 {
                        updates.append((
                            idx,
                            UInt8(min(255, max(0, Int(sr / sw + 0.5)))),
                            UInt8(min(255, max(0, Int(sg / sw + 0.5)))),
                            UInt8(min(255, max(0, Int(sb / sw + 0.5))))
                        ))
                    } else {
                        nextRemaining.append(idx)
                    }
                }
                if updates.isEmpty { break }
                for (idx, r, g, b) in updates {
                    let o = idx * 3
                    out[o] = r; out[o + 1] = g; out[o + 2] = b
                    valid[idx] = true
                }
                remaining = nextRemaining
            }
            return out
        }
    }

    // MARK: - Exact TileCache (Eliminates /8 Quantization Seams & Ghost Frames)

    struct TileCacheKey: Hashable {
        let tx0: Int
        let ty0: Int
        let T: Int
        let maskHash: UInt64
        let holeSum: Int
    }

    private struct TileCacheEntry {
        let thole: [Bool]
        let ringIdx: [Int]
        let ringVals: [UInt8]
        let restored: [UInt8]
        var lastUsed: Int
    }

    final class TileCache: @unchecked Sendable {
        private let lock = NSLock()
        private var map: [TileCacheKey: TileCacheEntry] = [:]
        private var tick = 0

        static func makeKey(tx0: Int, ty0: Int, T: Int, holeSum: Int, thole: [Bool]) -> TileCacheKey {
            var h: UInt64 = 14695981039346656037
            var acc: UInt64 = 0
            var bit = 0
            for flag in thole {
                if flag { acc |= (UInt64(1) << bit) }
                bit += 1
                if bit == 64 {
                    h ^= acc
                    h &*= 1099511628211
                    acc = 0
                    bit = 0
                }
            }
            if bit > 0 {
                h ^= acc
                h &*= 1099511628211
            }
            return TileCacheKey(tx0: tx0, ty0: ty0, T: T, maskHash: h, holeSum: holeSum)
        }

        func lookup(_ key: TileCacheKey, patchRGB: [UInt8], thole: [Bool]) -> [UInt8]? {
            lock.lock()
            defer { lock.unlock() }
            guard var entry = map[key],
                  entry.thole.count == thole.count,
                  entry.thole == thole,
                  !entry.ringIdx.isEmpty else {
                return nil
            }
            var hist = [Int](repeating: 0, count: 256)
            var dSum = 0
            var validBytes = 0
            for k in 0..<entry.ringIdx.count {
                let p = entry.ringIdx[k]
                if thole[p] { return nil }
                let po = p * 3
                let ro = k * 3
                let dr = abs(Int(patchRGB[po]) - Int(entry.ringVals[ro]))
                let dg = abs(Int(patchRGB[po + 1]) - Int(entry.ringVals[ro + 1]))
                let db = abs(Int(patchRGB[po + 2]) - Int(entry.ringVals[ro + 2]))
                hist[dr] += 1; hist[dg] += 1; hist[db] += 1
                dSum += dr + dg + db
                validBytes += 3
            }
            guard validBytes > 0 else { return nil }
            let (meanD, p90D) = SubtitleAutoV9Engine.histogramMeanAndP90(hist: hist, sum: dSum, total: validBytes)
            guard meanD < 2.2 && p90D < 7.0 else { return nil }
            tick += 1
            entry.lastUsed = tick
            map[key] = entry
            return entry.restored
        }

        func store(_ key: TileCacheKey, thole: [Bool], ringIdx: [Int], ringVals: [UInt8], restored: [UInt8]) {
            lock.lock()
            defer { lock.unlock() }
            tick += 1
            if map[key] == nil && map.count >= 48 {
                if let oldestKey = map.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
                    map.removeValue(forKey: oldestKey)
                }
            }
            map[key] = TileCacheEntry(thole: thole, ringIdx: ringIdx, ringVals: ringVals,
                                      restored: restored, lastUsed: tick)
        }
    }

    // MARK: - Multi-Tile Compositing & Blending Helpers

    static func boxBlurFloat(_ src: [Float], w: Int, h: Int, r: Int) -> [Float] {
        guard w > 0, h > 0, src.count == w * h, r > 0 else { return src }
        var tmp = [Float](repeating: 0, count: w * h)
        var dst = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            let row = y * w
            var acc: Float = 0, cnt = 0
            for x in 0..<min(w, r + 1) { acc += src[row + x]; cnt += 1 }
            for x in 0..<w {
                tmp[row + x] = acc / Float(max(1, cnt))
                if x + r + 1 < w { acc += src[row + x + r + 1]; cnt += 1 }
                if x - r >= 0 { acc -= src[row + x - r]; cnt -= 1 }
            }
        }
        for x in 0..<w {
            var acc: Float = 0, cnt = 0
            for y in 0..<min(h, r + 1) { acc += tmp[y * w + x]; cnt += 1 }
            for y in 0..<h {
                dst[y * w + x] = acc / Float(max(1, cnt))
                if y + r + 1 < h { acc += tmp[(y + r + 1) * w + x]; cnt += 1 }
                if y - r >= 0 { acc -= tmp[(y - r) * w + x]; cnt -= 1 }
            }
        }
        return dst
    }

    /// Blends normal and 180-degree-rotated MI-GAN outputs using a doubly smoothed local color
    /// deviation advantage field, replacing outlier hallucinations while keeping sharp edges seamless.
    static func smoothRot180ColorGate(
        normal: [Float], rot180: [Float], patchRGB: [UInt8], thole: [Bool], T: Int
    ) -> [Float] {
        let count = T * T
        guard normal.count == count * 3, rot180.count == count * 3,
              patchRGB.count == count * 3, thole.count == count else { return normal }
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
        var adv = [Float](repeating: 0, count: count)
        let rad = 32
        for y in 0..<T {
            let y0 = max(0, y - rad), y1 = min(T, y + rad + 1)
            let r0 = y0 * strideI, r1 = y1 * strideI
            for x in 0..<T {
                let p = y * T + x
                guard thole[p] else { continue }
                let x0 = max(0, x - rad), x1 = min(T, x + rad + 1)
                let cnt = sc[r1 + x1] - sc[r0 + x1] - sc[r1 + x0] + sc[r0 + x0]
                guard cnt >= 24 else { continue }
                let mr = (sr[r1 + x1] - sr[r0 + x1] - sr[r1 + x0] + sr[r0 + x0]) / cnt
                let mg = (sg[r1 + x1] - sg[r0 + x1] - sg[r1 + x0] + sg[r0 + x0]) / cnt
                let mb = (sb[r1 + x1] - sb[r0 + x1] - sb[r1 + x0] + sb[r0 + x0]) / cnt
                let o = p * 3
                let da = abs(normal[o] - mr) + abs(normal[o + 1] - mg) + abs(normal[o + 2] - mb)
                let db = abs(rot180[o] - mr) + abs(rot180[o + 1] - mg) + abs(rot180[o + 2] - mb)
                adv[p] = max(-80.0, min(80.0, da - db))
            }
        }
        let sm1 = boxBlurFloat(adv, w: T, h: T, r: 14)
        let sm2 = boxBlurFloat(sm1, w: T, h: T, r: 10)
        var comb = [Float](repeating: 0, count: count * 3)
        for p in 0..<count {
            let o = p * 3
            if !thole[p] {
                comb[o] = normal[o]; comb[o + 1] = normal[o + 1]; comb[o + 2] = normal[o + 2]
                continue
            }
            let logit = max(Float(-20.0), min(Float(20.0), (sm2[p] - 6.0) / 5.0))
            let wb = Float(1.0) / (Float(1.0) + exp(-logit))
            let wa = Float(1.0) - wb
            comb[o] = normal[o] * wa + rot180[o] * wb
            comb[o + 1] = normal[o + 1] * wa + rot180[o + 1] * wb
            comb[o + 2] = normal[o + 2] * wa + rot180[o + 2] * wb
        }
        return comb
    }

    static func adaptiveTileSize(holeW: Int, holeH: Int, imgW: Int, imgH: Int) -> Int {
        // Ensure >= 2.8x vertical context relative to hole height, forcing full 512x512 on wide subtitle bands.
        let minNeeded = max(256, Int(ceil(Double(holeH) * 2.8)))
        var T: Int
        if holeH > 90 || holeW > 340 {
            T = 512
        } else if minNeeded > 448 {
            T = 512
        } else if minNeeded > 384 || holeW > 280 {
            T = 448
        } else if minNeeded > 320 || holeW > 200 {
            T = 384
        } else {
            T = 320
        }
        T = min(T, min(imgW, imgH))
        return max(32, T)
    }

    /// Computes distance-field cosine feathering weights INWARD inside `compMaskLocal` (leaving all
    /// unmasked background pixels completely untouched so zero ringing halos leak outward).
    static func blendFeatheredPatch(resRGB: inout [UInt8], origRGB: [UInt8], imgW: Int, imgH: Int,
                                    compMaskLocal: [Bool], roi: ROI,
                                    acc: [Float], wacc: [Float], ux0: Int, uy0: Int, uw: Int, uh: Int,
                                    featherPx: Int = 5,
                                    outwardThinBlend: Bool = false,
                                    outwardFeatherPx: Int = 1) {
        let rw = roi.w, rh = roi.h
        guard rw > 0 && rh > 0, compMaskLocal.count == rw * rh else { return }

        let cY0 = max(uy0, roi.y0), cY1 = min(uy0 + uh, roi.y1)
        let cX0 = max(ux0, roi.x0), cX1 = min(ux0 + uw, roi.x1)
        guard cY1 > cY0 && cX1 > cX0 else { return }

        if outwardThinBlend {
            var outRing: [UInt8] = []
            if outwardFeatherPx >= 2 {
                outRing = [UInt8](repeating: 255, count: rw * rh)
                for p in 0..<(rw * rh) where compMaskLocal[p] {
                    outRing[p] = 0
                }
                for ly in 0..<rh {
                    let row = ly * rw
                    for lx in 0..<rw {
                        let p = row + lx
                        guard outRing[p] == 255 else { continue }
                        if (lx > 0 && outRing[p - 1] == 0) ||
                            (lx + 1 < rw && outRing[p + 1] == 0) ||
                            (ly > 0 && outRing[p - rw] == 0) ||
                            (ly + 1 < rh && outRing[p + rw] == 0) {
                            outRing[p] = 1
                        }
                    }
                }
                for ly in 0..<rh {
                    let row = ly * rw
                    for lx in 0..<rw {
                        let p = row + lx
                        guard outRing[p] == 255 else { continue }
                        let hasOrtho1 = (lx > 0 && outRing[p - 1] == 1) ||
                            (lx + 1 < rw && outRing[p + 1] == 1) ||
                            (ly > 0 && outRing[p - rw] == 1) ||
                            (ly + 1 < rh && outRing[p + rw] == 1)
                        let hasDiag0 = (lx > 0 && ly > 0 && outRing[p - rw - 1] == 0) ||
                            (lx + 1 < rw && ly > 0 && outRing[p - rw + 1] == 0) ||
                            (lx > 0 && ly + 1 < rh && outRing[p + rw - 1] == 0) ||
                            (lx + 1 < rw && ly + 1 < rh && outRing[p + rw + 1] == 0)
                        if hasOrtho1 || hasDiag0 {
                            outRing[p] = 2
                        }
                    }
                }
            }
            for y in cY0..<cY1 {
                let ly = y - roi.y0
                let rpRow = ly * rw - roi.x0
                let gpRow = y * imgW
                let lpRow = (y - uy0) * uw - ux0
                for x in cX0..<cX1 {
                    let p = rpRow + x
                    let lp = lpRow + x
                    let wt = wacc[lp]
                    guard wt > 1e-4 else { continue }
                    let predR = min(Float(255), max(Float(0), acc[lp * 3] / wt))
                    let predG = min(Float(255), max(Float(0), acc[lp * 3 + 1] / wt))
                    let predB = min(Float(255), max(Float(0), acc[lp * 3 + 2] / wt))
                    let go = (gpRow + x) * 3
                    if compMaskLocal[p] {
                        resRGB[go] = UInt8(predR + 0.5)
                        resRGB[go + 1] = UInt8(predG + 0.5)
                        resRGB[go + 2] = UInt8(predB + 0.5)
                    } else if outwardFeatherPx >= 2 {
                        let ring = outRing[p]
                        if ring == 1 || ring == 2 {
                            let alpha: Float = (ring == 1) ? 0.55 : 0.22
                            let inv: Float = 1.0 - alpha
                            resRGB[go] = UInt8(min(255, max(0, Int((alpha * predR + inv * Float(origRGB[go])) + 0.5))))
                            resRGB[go + 1] = UInt8(min(255, max(0, Int((alpha * predG + inv * Float(origRGB[go + 1])) + 0.5))))
                            resRGB[go + 2] = UInt8(min(255, max(0, Int((alpha * predB + inv * Float(origRGB[go + 2])) + 0.5))))
                        }
                    } else {
                        let lx = x - roi.x0
                        let adjMask = (lx > 0 && compMaskLocal[p - 1]) ||
                            (lx + 1 < rw && compMaskLocal[p + 1]) ||
                            (ly > 0 && compMaskLocal[p - rw]) ||
                            (ly + 1 < rh && compMaskLocal[p + rw])
                        if adjMask {
                            let alpha: Float = 0.35
                            let inv: Float = 0.65
                            resRGB[go] = UInt8(min(255, max(0, Int((alpha * predR + inv * Float(origRGB[go])) + 0.5))))
                            resRGB[go + 1] = UInt8(min(255, max(0, Int((alpha * predG + inv * Float(origRGB[go + 1])) + 0.5))))
                            resRGB[go + 2] = UInt8(min(255, max(0, Int((alpha * predB + inv * Float(origRGB[go + 2])) + 0.5))))
                        }
                    }
                }
            }
            return
        }

        let effFeather = min(max(1, featherPx), 4)
        var inDist = [Int](repeating: Int.max, count: rw * rh)
        var queue: [Int] = []
        queue.reserveCapacity(rw * rh / 3)

        for y in 0..<rh {
            let row = y * rw
            for x in 0..<rw {
                let p = row + x
                if !compMaskLocal[p] {
                    inDist[p] = 0
                    queue.append(p)
                } else if x == 0 || x == rw - 1 || y == 0 || y == rh - 1 {
                    inDist[p] = 1
                    queue.append(p)
                }
            }
        }
        var head = 0
        while head < queue.count {
            let p = queue[head]
            head += 1
            let d = inDist[p]
            if d > effFeather { continue }
            let y = p / rw, x = p - y * rw
            let nd = d + 1
            if x > 0 { let np = p - 1; if compMaskLocal[np] && inDist[np] > nd { inDist[np] = nd; queue.append(np) } }
            if x + 1 < rw { let np = p + 1; if compMaskLocal[np] && inDist[np] > nd { inDist[np] = nd; queue.append(np) } }
            if y > 0 { let np = p - rw; if compMaskLocal[np] && inDist[np] > nd { inDist[np] = nd; queue.append(np) } }
            if y + 1 < rh { let np = p + rw; if compMaskLocal[np] && inDist[np] > nd { inDist[np] = nd; queue.append(np) } }
        }

        let denom = Float(effFeather + 1)
        for y in cY0..<cY1 {
            let rpRow = (y - roi.y0) * rw - roi.x0
            let gpRow = y * imgW
            let lpRow = (y - uy0) * uw - ux0
            for x in cX0..<cX1 {
                let p = rpRow + x
                guard compMaskLocal[p] else { continue }
                let d = inDist[p]
                let lp = lpRow + x
                let wt = wacc[lp]
                guard wt > 1e-4 else { continue }
                let alpha: Float = d > effFeather
                    ? 1.0
                    : 0.5 * (1.0 - cos(Float.pi * Float(max(1, d)) / denom))
                let go = (gpRow + x) * 3
                let lo = lp * 3
                let predR = min(Float(255), max(Float(0), acc[lo] / wt))
                let predG = min(Float(255), max(Float(0), acc[lo + 1] / wt))
                let predB = min(Float(255), max(Float(0), acc[lo + 2] / wt))
                let origLuma = Float(0.299) * Float(origRGB[go]) + Float(0.587) * Float(origRGB[go + 1]) + Float(0.114) * Float(origRGB[go + 2])
                let predLuma = Float(0.299) * predR + Float(0.587) * predG + Float(0.114) * predB
                var effAlpha = alpha
                if effFeather <= 3 {
                    let lDiff = abs(predLuma - origLuma)
                    if lDiff > 14.0 {
                        let boost = min(Float(1.0), (lDiff - Float(14.0)) / Float(14.0))
                        effAlpha = alpha + (Float(1.0) - alpha) * boost
                    }
                }
                if effAlpha >= 0.999 {
                    resRGB[go] = UInt8(predR + 0.5)
                    resRGB[go + 1] = UInt8(predG + 0.5)
                    resRGB[go + 2] = UInt8(predB + 0.5)
                } else {
                    let inv = 1.0 - effAlpha
                    resRGB[go] = UInt8(min(255, max(0, Int((effAlpha * predR + inv * Float(origRGB[go])) + 0.5))))
                    resRGB[go + 1] = UInt8(min(255, max(0, Int((effAlpha * predG + inv * Float(origRGB[go + 1])) + 0.5))))
                    resRGB[go + 2] = UInt8(min(255, max(0, Int((effAlpha * predB + inv * Float(origRGB[go + 2])) + 0.5))))
                }
            }
        }
    }

    static func makeTileWeight(_ T: Int) -> [Float] {
        var wy = [Float](repeating: 1.0, count: T)
        var wx = [Float](repeating: 1.0, count: T)
        let ramp = min(T / 4, T <= 256 ? 48 : 96)
        if ramp > 0 {
            for k in 0..<ramp {
                let frac = ramp > 1 ? Float(k) / Float(ramp - 1) : 1.0
                let v: Float = 0.04 + 0.96 * 0.5 * (1.0 - cos(Float.pi * frac))
                wy[k] = v; wy[T - 1 - k] = v
                wx[k] = v; wx[T - 1 - k] = v
            }
        }
        var tbl = [Float](repeating: 0, count: T * T)
        for y in 0..<T {
            for x in 0..<T { tbl[y * T + x] = wy[y] * wx[x] }
        }
        return tbl
    }

    static func makeEvenStarts(_ a0: Int, _ a1: Int, limit: Int, tsz: Int, margin: Int = 28) -> [Int] {
        guard limit >= tsz, tsz >= 2 else { return [0] }
        let minOverlap = min(max(1, tsz / 2), max(64, tsz / 3))
        if (a1 - a0) + 2 * margin <= tsz {
            return [max(0, min(limit - tsz, (a0 + a1) / 2 - tsz / 2))]
        }
        let s0 = min(limit - tsz, max(0, a0 - margin))
        let sEnd = min(limit - tsz, max(s0, a1 + margin - tsz))
        if sEnd <= s0 { return [s0] }
        let strideMax = max(1, tsz - minOverlap)
        let nTiles = Int(ceil(Double(sEnd - s0) / Double(strideMax))) + 1
        var vals: [Int] = []
        vals.reserveCapacity(nTiles)
        for v in linspaceInts(s0, sEnd, count: nTiles) {
            if vals.last != v { vals.append(v) }
        }
        return vals
    }
}

import Foundation

extension SubtitleAutoV9Engine {
    // MARK: - Multi-Feature Shot Cut Detector & Physical-Border UI Card Segmenter

    /// Compact per-frame visual summary combining 16x12 block RGB means, 16-bin luma histogram,
    /// top-30% band luma grid (32x8), and full-frame luma thumbnail (64x36).
    struct ShotFeature: Sendable {
        let gridRGB: [Float]        // 16 * 12 * 3 = 576 floats
        let lumaHist: [Float]       // 16 bins summing to 1.0
        let topThumbLuma: [Float]   // 32 * 8 = 256 floats across top 30%
        let fullThumbLuma: [Float]  // 64 * 36 = 2304 floats
    }

    /// Computes multi-scale visual features for shot boundary detection and top-band change triggers.
    static func computeShotFeature(_ rgb: [UInt8], W: Int, H: Int) -> ShotFeature {
        let cols = 16, rows = 12, nBlocks = cols * rows
        var gridRGB = [Float](repeating: 0, count: nBlocks * 3)
        var hist = [Float](repeating: 0, count: 16)
        let tw = 64, th = 36
        var fullThumb = [Float](repeating: 0, count: tw * th)
        let topW = 32, topH = 8
        var topThumb = [Float](repeating: 0, count: topW * topH)

        guard W > 0, H > 0, rgb.count >= W * H * 3 else {
            return ShotFeature(gridRGB: gridRGB, lumaHist: hist, topThumbLuma: topThumb, fullThumbLuma: fullThumb)
        }

        var histTotal = 0
        for by in 0..<rows {
            let y0 = (by * H) / rows
            let y1 = max(y0 + 1, ((by + 1) * H) / rows)
            let sy = max(1, (y1 - y0) / 4)
            for bx in 0..<cols {
                let x0 = (bx * W) / cols
                let x1 = max(x0 + 1, ((bx + 1) * W) / cols)
                let sx = max(1, (x1 - x0) / 4)
                var sr: Float = 0, sg: Float = 0, sb: Float = 0
                var cnt = 0
                var y = y0
                while y < y1 {
                    let rowBase = y * W
                    var x = x0
                    while x < x1 {
                        let o = (rowBase + x) * 3
                        let r = Float(rgb[o]), g = Float(rgb[o + 1]), b = Float(rgb[o + 2])
                        sr += r; sg += g; sb += b
                        cnt += 1
                        let luma = 0.299 * r + 0.587 * g + 0.114 * b
                        let bin = min(15, max(0, Int(luma / 16.0)))
                        hist[bin] += 1.0
                        histTotal += 1
                        x += sx
                    }
                    y += sy
                }
                let inv = 1.0 / Float(max(1, cnt))
                let dst = (by * cols + bx) * 3
                gridRGB[dst] = sr * inv
                gridRGB[dst + 1] = sg * inv
                gridRGB[dst + 2] = sb * inv
            }
        }

        if histTotal > 0 {
            let invH = 1.0 / Float(histTotal)
            for k in 0..<16 { hist[k] *= invH }
        }

        for ty in 0..<th {
            let sy = min(H - 1, (ty * H) / th)
            let row = sy * W
            for tx in 0..<tw {
                let sx = min(W - 1, (tx * W) / tw)
                let o = (row + sx) * 3
                fullThumb[ty * tw + tx] = 0.299 * Float(rgb[o]) + 0.587 * Float(rgb[o + 1]) + 0.114 * Float(rgb[o + 2])
            }
        }

        let topBandMaxH = max(8, (H * 30) / 100)
        for ty in 0..<topH {
            let sy = min(topBandMaxH - 1, (ty * topBandMaxH) / topH)
            let row = sy * W
            for tx in 0..<topW {
                let sx = min(W - 1, (tx * W) / topW)
                let o = (row + sx) * 3
                topThumb[ty * topW + tx] = 0.299 * Float(rgb[o]) + 0.587 * Float(rgb[o + 1]) + 0.114 * Float(rgb[o + 2])
            }
        }

        return ShotFeature(gridRGB: gridRGB, lumaHist: hist, topThumbLuma: topThumb, fullThumbLuma: fullThumb)
    }

    /// Computes mean absolute luminance change across the top 30% band to catch sudden title transitions.
    static func computeTopBandMAD(_ a: ShotFeature, _ b: ShotFeature) -> Double {
        guard a.topThumbLuma.count == b.topThumbLuma.count, !a.topThumbLuma.isEmpty else { return 0 }
        var sum: Float = 0
        for i in 0..<a.topThumbLuma.count {
            sum += abs(a.topThumbLuma[i] - b.topThumbLuma[i])
        }
        return Double(sum) / Double(a.topThumbLuma.count)
    }

    /// Calibrated multi-feature shot cut detector (hard cuts and UI screen swaps, ignoring small body motion).
    static func detectShotCut(prev: ShotFeature, cur: ShotFeature) -> Bool {
        let nBlocks = 16 * 12
        guard prev.gridRGB.count == nBlocks * 3, cur.gridRGB.count == nBlocks * 3,
              prev.lumaHist.count == 16, cur.lumaHist.count == 16,
              prev.fullThumbLuma.count == cur.fullThumbLuma.count, !prev.fullThumbLuma.isEmpty else {
            return false
        }

        var blockErrSum: Float = 0
        var changedBlocks = 0
        for b in 0..<nBlocks {
            let o = b * 3
            let dr = abs(prev.gridRGB[o] - cur.gridRGB[o])
            let dg = abs(prev.gridRGB[o + 1] - cur.gridRGB[o + 1])
            let db = abs(prev.gridRGB[o + 2] - cur.gridRGB[o + 2])
            let meanDiff = (dr + dg + db) / 3.0
            blockErrSum += meanDiff
            if meanDiff > 12.0 { changedBlocks += 1 }
        }
        let blockRGBMAD = Double(blockErrSum) / Double(nBlocks)
        let changedBlockFrac = Double(changedBlocks) / Double(nBlocks)

        var histL1: Float = 0
        for k in 0..<16 { histL1 += abs(prev.lumaHist[k] - cur.lumaHist[k]) }

        var lumaSum: Float = 0
        for i in 0..<prev.fullThumbLuma.count {
            lumaSum += abs(prev.fullThumbLuma[i] - cur.fullThumbLuma[i])
        }
        let lumaMAD = Double(lumaSum) / Double(prev.fullThumbLuma.count)

        return (blockRGBMAD > 18.0 && changedBlockFrac > 0.50)
            || (Double(histL1) > 0.50 && blockRGBMAD > 16.0 && changedBlockFrac > 0.45)
            || lumaMAD > 26.0
    }

    /// Detects middle-screen UI / screen-recording card overlays using text clustering plus physical
    /// card surface expansion so headers without OCR text are protected and large mid captions/watermarks
    /// are never falsely locked.
    static func detectMidScreenUIRect(dets: [OCRDet], rgb: [UInt8]? = nil, W: Int, H: Int) -> ROI? {
        let dW = Double(W), dH = Double(H)
        let coreMid = dets.filter { d in
            let isCenteredBottomSpeech = d.cy >= 0.67 * dH && abs(d.cx - 0.5 * dW) <= 0.25 * dW && d.angle <= 3.5
            let isWatermark = looksLikeWatermark(d.text)
            let isLargeDisplayBanner = d.h > 0.068 * dH && d.w > 0.40 * dW
            return d.cy >= 0.21 * dH && d.cy <= 0.73 * dH && d.y1 < 0.75 * dH
                && !isCenteredBottomSpeech && !isWatermark && !isLargeDisplayBanner
        }
        guard !coreMid.isEmpty else { return nil }

        // Attach small UI header labels just above (e.g. table header row) without capturing large display titles.
        var midDets = coreMid
        for d in dets where d.cy >= 0.18 * dH && d.cy < 0.21 * dH && d.h < 0.032 * dH && !looksLikeWatermark(d.text) {
            if coreMid.contains(where: { abs($0.cx - d.cx) <= max(120.0, dW * 0.25) && ($0.y0 - d.y1) <= max(44.0, d.h * 2.5) }) {
                midDets.append(d)
            }
        }

        let minX = midDets.map(\.x0).min() ?? 0
        let maxX = midDets.map(\.x1).max() ?? 0
        let minY = midDets.map(\.y0).min() ?? 0
        let maxY = midDets.map(\.y1).max() ?? 0
        let vSpan = maxY - minY
        let hSpan = maxX - minX

        var colCenters: [Double] = []
        for d in midDets where !colCenters.contains(where: { abs($0 - d.x0) < dW * 0.12 }) {
            colCenters.append(d.x0)
        }

        let isStrongCluster = (midDets.count >= 3)
            || (midDets.count >= 2 && vSpan > 0.10 * dH)
            || (midDets.count >= 2 && hSpan > 0.35 * dW && colCenters.count >= 2)
        guard isStrongCluster else { return nil }

        let heights = midDets.map(\.h).sorted()
        let medH = heights[heights.count / 2]
        let hasDenseSmallControls = midDets.count >= 4 && medH <= 0.032 * dH && colCenters.count >= 2

        if let rgb, rgb.count == W * H * 3 {
            return expandUICardContainer(
                rgb: rgb, W: W, H: H,
                ocrMinX: minX, ocrMinY: minY, ocrMaxX: maxX, ocrMaxY: maxY,
                hasDenseSmallControls: hasDenseSmallControls
            )
        }

        guard hasDenseSmallControls || (midDets.count >= 3 && colCenters.count >= 2) else {
            return nil
        }
        let yLoClamp = Int((0.14 * dH).rounded())
        let yHiClamp = Int((0.70 * dH).rounded())
        return ROI.clamped(
            x0: Int(floor(minX)) - 36,
            y0: max(yLoClamp, Int(floor(minY)) - 36),
            x1: Int(ceil(maxX)) + 36,
            y1: min(yHiClamp, Int(ceil(maxY)) + 36),
            width: W, height: H
        )
    }

    /// Verifies an actual uniform/neutral UI card backing surface and floods upward/downward/sideways
    /// to physical card borders (e.g. blank white titlebars above OCR text rows).
    private static func expandUICardContainer(
        rgb: [UInt8], W: Int, H: Int,
        ocrMinX: Double, ocrMinY: Double, ocrMaxX: Double, ocrMaxY: Double,
        hasDenseSmallControls: Bool
    ) -> ROI? {
        let dW = Double(W), dH = Double(H)
        let bx0 = max(0, Int(floor(ocrMinX)))
        let by0 = max(0, Int(floor(ocrMinY)))
        let bx1 = min(W, Int(ceil(ocrMaxX)))
        let by1 = min(H, Int(ceil(ocrMaxY)))
        guard bx1 > bx0 + 8, by1 > by0 + 8 else { return nil }

        var totalSamples = 0
        var lowChromaCnt = 0
        var cardLumas: [Float] = []
        cardLumas.reserveCapacity(((bx1 - bx0) / 3 + 1) * ((by1 - by0) / 3 + 1))

        for y in stride(from: by0, to: by1, by: 3) {
            let row = y * W
            for x in stride(from: bx0, to: bx1, by: 3) {
                let o = (row + x) * 3
                let r = Float(rgb[o]), g = Float(rgb[o + 1]), b = Float(rgb[o + 2])
                let chroma = max(r, max(g, b)) - min(r, min(g, b))
                let luma = 0.299 * r + 0.587 * g + 0.114 * b
                totalSamples += 1
                if chroma <= 28.0 {
                    lowChromaCnt += 1
                    cardLumas.append(luma)
                }
            }
        }
        guard totalSamples > 0 else { return nil }
        let lowChromaFrac = Double(lowChromaCnt) / Double(totalSamples)
        let hasFlatCardSurface = lowChromaFrac >= 0.55

        guard hasFlatCardSurface || hasDenseSmallControls else {
            return nil
        }

        let yLoClamp = Int((0.14 * dH).rounded())
        let yHiClamp = Int((0.70 * dH).rounded())

        guard hasFlatCardSurface, !cardLumas.isEmpty else {
            return ROI.clamped(
                x0: bx0 - 24,
                y0: max(yLoClamp, by0 - 20),
                x1: bx1 + 24,
                y1: min(yHiClamp, by1 + 20),
                width: W, height: H
            )
        }

        let brightLumas = cardLumas.filter { $0 >= 45.0 }
        let lumPool = (brightLumas.count * 5 >= cardLumas.count ? brightLumas : cardLumas).sorted()
        let cardMedLuma = lumPool[lumPool.count / 2]

        let inset = min(28, max(0, (bx1 - bx0) / 8))
        let scanX0 = bx0 + inset
        let scanX1 = max(scanX0 + 4, bx1 - inset)

        @inline(__always)
        func rowMatchesCard(_ y: Int) -> Bool {
            guard y >= 0 && y < H else { return false }
            let row = y * W
            var cnt = 0, lcCnt = 0
            var lumSum: Float = 0, chromaSum: Float = 0
            for x in stride(from: scanX0, to: scanX1, by: 2) {
                let o = (row + x) * 3
                let r = Float(rgb[o]), g = Float(rgb[o + 1]), b = Float(rgb[o + 2])
                let c = max(r, max(g, b)) - min(r, min(g, b))
                let l = 0.299 * r + 0.587 * g + 0.114 * b
                cnt += 1
                if c <= 28.0 { lcCnt += 1 }
                lumSum += l
                chromaSum += c
            }
            guard cnt > 0 else { return false }
            let lcFrac = Float(lcCnt) / Float(cnt)
            let meanL = lumSum / Float(cnt)
            let meanC = chromaSum / Float(cnt)
            return lcFrac >= 0.58 && meanC <= 26.0 && abs(meanL - cardMedLuma) <= 48.0
        }

        var cardY0 = by0
        let upLimit = max(yLoClamp, by0 - Int((0.18 * dH).rounded()))
        var failStreak = 0
        if by0 > upLimit {
            for y in stride(from: by0 - 1, through: upLimit, by: -1) {
                if rowMatchesCard(y) {
                    cardY0 = y
                    failStreak = 0
                } else {
                    failStreak += 1
                    if failStreak >= 2 { break }
                }
            }
        }

        var cardY1 = min(yHiClamp, by1)
        let dnLimit = min(yHiClamp, by1 + Int((0.10 * dH).rounded()))
        failStreak = 0
        if by1 < dnLimit {
            for y in by1..<dnLimit {
                if rowMatchesCard(y) {
                    cardY1 = y + 1
                    failStreak = 0
                } else {
                    failStreak += 1
                    if failStreak >= 2 { break }
                }
            }
        }

        @inline(__always)
        func colMatchesCard(_ x: Int, y0: Int, y1: Int) -> Bool {
            guard x >= 0 && x < W && y1 > y0 else { return false }
            var cnt = 0, lcCnt = 0
            var lumSum: Float = 0, chromaSum: Float = 0
            for y in stride(from: y0, to: y1, by: 4) {
                let o = (y * W + x) * 3
                let r = Float(rgb[o]), g = Float(rgb[o + 1]), b = Float(rgb[o + 2])
                let c = max(r, max(g, b)) - min(r, min(g, b))
                let l = 0.299 * r + 0.587 * g + 0.114 * b
                cnt += 1
                if c <= 28.0 { lcCnt += 1 }
                lumSum += l
                chromaSum += c
            }
            guard cnt > 0 else { return false }
            let lcFrac = Float(lcCnt) / Float(cnt)
            let meanL = lumSum / Float(cnt)
            let meanC = chromaSum / Float(cnt)
            return lcFrac >= 0.58 && meanC <= 26.0 && abs(meanL - cardMedLuma) <= 48.0
        }

        var cardX0 = bx0
        let leftLimit = max(0, bx0 - Int((0.12 * dW).rounded()))
        failStreak = 0
        if bx0 > leftLimit {
            for x in stride(from: bx0 - 1, through: leftLimit, by: -1) {
                if colMatchesCard(x, y0: cardY0, y1: cardY1) {
                    cardX0 = x
                    failStreak = 0
                } else {
                    failStreak += 1
                    if failStreak >= 2 { break }
                }
            }
        }

        var cardX1 = bx1
        let rightLimit = min(W, bx1 + Int((0.12 * dW).rounded()))
        failStreak = 0
        if bx1 < rightLimit {
            for x in bx1..<rightLimit {
                if colMatchesCard(x, y0: cardY0, y1: cardY1) {
                    cardX1 = x + 1
                    failStreak = 0
                } else {
                    failStreak += 1
                    if failStreak >= 2 { break }
                }
            }
        }

        return ROI.clamped(
            x0: cardX0 - 16,
            y0: max(yLoClamp, cardY0 - 10),
            x1: cardX1 + 16,
            y1: min(yHiClamp, cardY1 + 12),
            width: W, height: H
        )
    }
}

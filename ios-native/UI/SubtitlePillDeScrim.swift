import Foundation

extension SubtitleAutoV9Engine {
    struct BottomYCbCrPill {
        let workROI: ROI
        let pillROI: ROI
        let cornerRadius: Int
        var tY: Float
        var tC: Float
        let tR: Float
        let tG: Float
        let tB: Float
        let rowAlpha: [Float]
        let colAlpha: [Float]
        let errTopR: [Float]
        let errTopG: [Float]
        let errTopB: [Float]
        let errBotR: [Float]
        let errBotG: [Float]
        let errBotB: [Float]
        let keepHoleMask: [Bool]
        let topMarginEndY: Int
        let topRevealCols: [Bool]
        let botOuterAlpha: Float
        let topChromaStartY: Int
        var topRowCbT: [Float]
        var topRowCrT: [Float]
        var topRowLumaT: [Float]
        let topColEndY: [Int]
        let botMarginStartY: Int
        let botRevealCols: [Bool]
        let botRowStartY: Int
        var botRowLumaT: [Float]
        var botRowCbT: [Float]
        var botRowCrT: [Float]
    }

    @inline(__always)
    static func signedDistToRoundedRect(x: Int, y: Int, roi: ROI, radius: Int) -> Float {
        let r = Float(min(radius, max(0, min(roi.w - 1, roi.h - 1) / 2)))
        let cx = 0.5 * Float(roi.x0 + roi.x1 - 1)
        let cy = 0.5 * Float(roi.y0 + roi.y1 - 1)
        let hw = 0.5 * Float(max(1, roi.w - 1))
        let hh = 0.5 * Float(max(1, roi.h - 1))
        let dx = abs(Float(x) - cx) - (hw - r)
        let dy = abs(Float(y) - cy) - (hh - r)
        let qx = max(dx, 0.0), qy = max(dy, 0.0)
        return sqrt(qx * qx + qy * qy) + min(max(dx, dy), 0.0) - r
    }

    @inline(__always)
    static func rgbToYCbCr(_ r: Float, _ g: Float, _ b: Float) -> (Float, Float, Float) {
        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let cb = (b - y) / 1.8556
        let cr = (r - y) / 1.5748
        return (y, cb, cr)
    }

    @inline(__always)
    static func yCbCrToRGB(_ y: Float, _ cb: Float, _ cr: Float) -> (Float, Float, Float) {
        let r = y + 1.5748 * cr
        let b = y + 1.8556 * cb
        let g = (y - 0.2126 * r - 0.0722 * b) / 0.7152
        return (
            min(255.0, max(0.0, r)),
            min(255.0, max(0.0, g)),
            min(255.0, max(0.0, b))
        )
    }

    static func fitBottomYCbCrPill(
        store: MappedFrameStore,
        localFrame i: Int,
        raw: ROI,
        sortedRaws: [ROI],
        idx: Int,
        uiROI: ROI?
    ) -> BottomYCbCrPill? {
        let W = store.width, H = store.height
        guard W >= 32 && H >= 32, raw.w >= 16 && raw.h >= 12 else { return nil }

        let bh = max(16.0, Double(raw.h))
        let scanROI = ROI.clamped(
            x0: raw.x0 - max(56, Int((bh * 1.5).rounded())),
            y0: raw.y0 - max(38, Int((bh * 1.0).rounded())),
            x1: raw.x1 + max(56, Int((bh * 1.5).rounded())),
            y1: raw.y1 + max(38, Int((bh * 1.0).rounded())),
            width: W, height: H
        )
        let sw = scanROI.w, sh = scanROI.h
        guard sw > 24 && sh > 20 else { return nil }
        let patch = store.readRGBPatch(frame: i, roi: scanROI)
        guard patch.count == sw * sh * 3 else { return nil }

        @inline(__always)
        func rgbAt(_ gx: Int, _ gy: Int) -> (Float, Float, Float) {
            let lx = min(sw - 1, max(0, gx - scanROI.x0))
            let ly = min(sh - 1, max(0, gy - scanROI.y0))
            let o = (ly * sw + lx) * 3
            return (Float(patch[o]), Float(patch[o + 1]), Float(patch[o + 2]))
        }

        @inline(__always)
        func yAt(_ gx: Int, _ gy: Int) -> Float {
            let (r, g, b) = rgbAt(gx, gy)
            return 0.2126 * r + 0.7152 * g + 0.0722 * b
        }

        @inline(__always)
        func medianFloat(_ vals: [Float]) -> Float {
            guard !vals.isEmpty else { return 0.0 }
            let s = vals.sorted()
            return s.count % 2 == 1 ? s[s.count / 2] : 0.5 * (s[s.count / 2 - 1] + s[s.count / 2])
        }

        // Step 1: Self-calibrating vertical probe for exact pill bounds (py0, py1)
        var hasPlateTop = false
        var plateY0 = raw.y0
        var hasPlateBot = false
        var plateY1 = raw.y1

        let vxLo = max(scanROI.x0, raw.x0), vxHi = min(scanROI.x1, raw.x1)
        let vyLo = max(scanROI.y0, raw.y0), vyHi = min(scanROI.y1, raw.y1)
        if vxHi > vxLo && vyHi > vyLo {
            var validXs: [Int] = []
            var pillYs: [Float] = []
            validXs.reserveCapacity((vxHi - vxLo) / 4 + 1)
            pillYs.reserveCapacity((vxHi - vxLo) / 4 + 1)
            let minDark = max(3, raw.h / 8)
            var darks: [Float] = []
            darks.reserveCapacity(raw.h / 2 + 2)

            for gx in stride(from: vxLo, to: vxHi, by: 4) {
                darks.removeAll(keepingCapacity: true)
                for gy in stride(from: vyLo, to: vyHi, by: 2) {
                    let yv = yAt(gx, gy)
                    if yv < 115.0 { darks.append(yv) }
                }
                if darks.count >= minDark {
                    let pL = medianFloat(darks)
                    if pL >= 10.0 {
                        validXs.append(gx)
                        pillYs.append(pL)
                    }
                }
            }
            guard validXs.count >= 6 else { return nil }

            var rels: [Float] = []
            rels.reserveCapacity(validXs.count)
            func rowRel(_ gy: Int) -> Float {
                rels.removeAll(keepingCapacity: true)
                for j in 0..<validXs.count {
                    let yv = yAt(validXs[j], gy)
                    if yv < 150.0 { rels.append(yv / pillYs[j]) }
                }
                guard rels.count >= 6 else { return 1.0 }
                return medianFloat(rels)
            }

            let prevFloor = idx > 0 ? (sortedRaws[idx - 1].y1 + 1) : (scanROI.y0 + 5)
            let yUpLim = max(scanROI.y0 + 5, max(prevFloor, raw.y0 - max(30, Int((bh * 0.90).rounded()))))
            if raw.y0 >= yUpLim {
                var upVals: [(Int, Float)] = []
                upVals.reserveCapacity(raw.y0 - yUpLim + 1)
                var upClean: Float = 1.0
                for gy in stride(from: raw.y0, through: yUpLim, by: -1) {
                    let rv = rowRel(gy)
                    upVals.append((gy, rv))
                    if rv > upClean { upClean = rv }
                }
                if upClean >= 1.32 {
                    let thUp: Float = 1.0 + 0.58 * (upClean - 1.0)
                    var streak = 0
                    for (gy, rv) in upVals {
                        if rv < thUp { plateY0 = gy; streak = 0 }
                        else { streak += 1; if streak >= 2 { break } }
                    }
                    hasPlateTop = true
                }
            }

            let nextCeil = idx + 1 < sortedRaws.count ? (sortedRaws[idx + 1].y0 - 1) : (scanROI.y1 - 6)
            let yDnLim = min(scanROI.y1 - 6, min(nextCeil, raw.y1 + max(30, Int((bh * 0.90).rounded()))))
            let yDnStart = raw.y1 - 1
            if yDnStart >= scanROI.y0 && yDnStart <= yDnLim {
                var dnVals: [(Int, Float)] = []
                dnVals.reserveCapacity(yDnLim - yDnStart + 1)
                var dnClean: Float = 1.0
                for gy in yDnStart...yDnLim {
                    let rv = rowRel(gy)
                    dnVals.append((gy, rv))
                    if rv > dnClean { dnClean = rv }
                }
                if dnClean >= 1.32 {
                    let thDn: Float = 1.0 + 0.58 * (dnClean - 1.0)
                    var streak = 0
                    for (gy, rv) in dnVals {
                        if rv < thDn { plateY1 = gy + 1; streak = 0 }
                        else { streak += 1; if streak >= 2 { break } }
                    }
                    hasPlateBot = true
                }
            }
        }

        let py0 = plateY0, py1 = plateY1
        let pillH = py1 - py0
        guard hasPlateTop && hasPlateBot,
              pillH >= raw.h + 4,
              pillH <= max(110, Int((bh * 3.0).rounded())),
              py0 >= scanROI.y0 + 5,
              py1 <= scanROI.y1 - 6 else { return nil }
        if let ui = uiROI, !ui.isEmpty && raw.x1 + 24 > ui.x0 && raw.x0 - 24 < ui.x1 && py0 - 5 < ui.y1 + 2 {
            return nil
        }

        // Step 2: Detect exact horizontal pill bounds (px0, px1) via top+bottom non-text column transmission
        var cTopY = [Float](repeating: 0, count: sw)
        var cBotY = [Float](repeating: 0, count: sw)
        var colR = [Float](repeating: 1.0, count: sw)
        var colValid = [Bool](repeating: false, count: sw)
        var colHasTxt = [Bool](repeating: false, count: sw)
        let inT0 = py0 + 4, inT1 = min(py1 - 4, py0 + 11)
        let inB0 = max(py0 + 4, py1 - 11), inB1 = py1 - 4
        var scratchTop: [Float] = []
        var scratchBot: [Float] = []
        scratchTop.reserveCapacity(8)
        scratchBot.reserveCapacity(8)

        for lx in 0..<sw {
            let gx = scanROI.x0 + lx
            scratchTop.removeAll(keepingCapacity: true)
            for gy in (py0 - 5)..<(py0 - 1) { scratchTop.append(yAt(gx, gy)) }
            let ct = medianFloat(scratchTop)
            cTopY[lx] = ct

            scratchBot.removeAll(keepingCapacity: true)
            for gy in (py1 + 1)..<(py1 + 5) { scratchBot.append(yAt(gx, gy)) }
            let cb = medianFloat(scratchBot)
            cBotY[lx] = cb

            var rTop: Float? = nil
            if ct >= 3.0 && inT1 > inT0 {
                scratchTop.removeAll(keepingCapacity: true)
                for gy in inT0..<inT1 {
                    let yv = yAt(gx, gy)
                    if yv < 110.0 { scratchTop.append(yv) }
                }
                if scratchTop.count >= 2 { rTop = medianFloat(scratchTop) / ct }
            }
            var rBot: Float? = nil
            if cb >= 3.0 && inB1 > inB0 {
                scratchBot.removeAll(keepingCapacity: true)
                for gy in inB0..<inB1 {
                    let yv = yAt(gx, gy)
                    if yv < 110.0 { scratchBot.append(yv) }
                }
                if scratchBot.count >= 2 { rBot = medianFloat(scratchBot) / cb }
            }
            let cRef = max(ct, cb)
            if py1 - 1 > py0 + 2 {
                for gy in (py0 + 2)..<(py1 - 1) {
                    let yv = yAt(gx, gy)
                    if yv >= 110.0 && (cRef < 105.0 || yv > cRef + 25.0) {
                        colHasTxt[lx] = true
                        break
                    }
                }
            }
            if let a = rTop, let b = rBot {
                colR[lx] = 0.5 * (a + b)
                colValid[lx] = true
            } else if let a = rTop {
                colR[lx] = a
                colValid[lx] = true
            } else if let b = rBot {
                colR[lx] = b
                colValid[lx] = true
            }
        }

        var sColR = colR
        if sw >= 3 {
            var vals: [Float] = []
            vals.reserveCapacity(3)
            for lx in 0..<sw {
                guard colValid[lx] else { continue }
                vals.removeAll(keepingCapacity: true)
                if lx > 0 && colValid[lx - 1] { vals.append(colR[lx - 1]) }
                vals.append(colR[lx])
                if lx + 1 < sw && colValid[lx + 1] { vals.append(colR[lx + 1]) }
                if vals.count == 3 {
                    sColR[lx] = vals[0] + vals[1] + vals[2] - min(vals[0], min(vals[1], vals[2])) - max(vals[0], max(vals[1], vals[2]))
                } else {
                    sColR[lx] = vals.count == 2 ? 0.5 * (vals[0] + vals[1]) : vals[0]
                }
            }
        }

        var rawColRatios: [Float] = []
        let rXLo = max(scanROI.x0, raw.x0), rXHi = min(scanROI.x1, raw.x1)
        guard rXHi > rXLo else { return nil }
        rawColRatios.reserveCapacity(rXHi - rXLo)
        for gx in rXLo..<rXHi {
            let lx = gx - scanROI.x0
            if colValid[lx] { rawColRatios.append(sColR[lx]) }
        }
        let tEst: Float = rawColRatios.isEmpty ? 0.46 : min(Float(0.80), max(Float(0.20), medianFloat(rawColRatios)))
        let midR = 0.5 * (tEst + 1.0)

        var lIn = rXLo
        while lIn < rXHi - 1 {
            let lx = lIn - scanROI.x0
            if colValid[lx] && sColR[lx] > midR + 0.08 && !colHasTxt[lx] { lIn += 1 }
            else { break }
        }
        var rIn = rXHi
        while rIn > lIn + 1 {
            let lx = (rIn - 1) - scanROI.x0
            if colValid[lx] && sColR[lx] > midR + 0.08 && !colHasTxt[lx] { rIn -= 1 }
            else { break }
        }
        guard rIn > lIn else { return nil }

        let maxSidePad = max(36, Int((Double(pillH) * 0.95).rounded()))
        var px0 = lIn
        let leftStop = max(scanROI.x0 + 3, lIn - maxSidePad)
        if lIn - 1 >= leftStop {
            var streak = 0
            var unkStreak = 0
            for gx in stride(from: lIn - 1, through: leftStop, by: -1) {
                let lx = gx - scanROI.x0
                if colValid[lx] {
                    unkStreak = 0
                    if sColR[lx] <= midR {
                        px0 = gx
                        streak = 0
                    } else {
                        streak += 1
                        if streak >= 3 { break }
                    }
                } else {
                    unkStreak += 1
                    if unkStreak > 4 { break }
                }
            }
        }
        var px1 = rIn
        let rightStop = min(scanROI.x1 - 5, rIn + maxSidePad - 1)
        if rIn <= rightStop {
            var streak = 0
            var unkStreak = 0
            for gx in rIn...rightStop {
                let lx = gx - scanROI.x0
                if colValid[lx] {
                    unkStreak = 0
                    if sColR[lx] <= midR {
                        px1 = gx + 1
                        streak = 0
                    } else {
                        streak += 1
                        if streak >= 3 { break }
                    }
                } else {
                    unkStreak += 1
                    if unkStreak > 4 { break }
                }
            }
        }
        guard px1 - px0 >= max(24, Int((Double(rIn - lIn) * 0.85).rounded())),
              px0 >= scanROI.x0 + 3,
              px1 <= scanROI.x1 - 4 else { return nil }

        // Step 3: Exact BT.709 YCbCr multiplicative fit (tY, tC) with c = 0
        let workROI = ROI.clamped(x0: px0 - 3, y0: py0 - 3, x1: px1 + 3, y1: py1 + 3, width: W, height: H)
        let pillROI = ROI(x0: px0, y0: py0, x1: px1, y1: py1)
        let ww = workROI.w, wh = workROI.h
        guard ww >= 24 && wh >= 18 else { return nil }

        func medRGBCol(_ gx: Int, _ y0: Int, _ y1: Int, _ maxY: Float?) -> (Float, Float, Float, Bool) {
            var rs: [Float] = [], gs: [Float] = [], bs: [Float] = []
            rs.reserveCapacity(max(1, y1 - y0))
            gs.reserveCapacity(max(1, y1 - y0))
            bs.reserveCapacity(max(1, y1 - y0))
            for gy in y0..<y1 {
                let (r, g, b) = rgbAt(gx, gy)
                if let limit = maxY {
                    let yv = 0.2126 * r + 0.7152 * g + 0.0722 * b
                    if yv >= limit { continue }
                }
                rs.append(r); gs.append(g); bs.append(b)
            }
            let minNeeded = (maxY == nil) ? 1 : 2
            guard rs.count >= minNeeded else { return (0, 0, 0, false) }
            return (medianFloat(rs), medianFloat(gs), medianFloat(bs), true)
        }

        var cTRGB = [(r: Float, g: Float, b: Float)](repeating: (0, 0, 0), count: ww)
        var cBRGB = [(r: Float, g: Float, b: Float)](repeating: (0, 0, 0), count: ww)
        var iTRGB = [(r: Float, g: Float, b: Float)](repeating: (0, 0, 0), count: ww)
        var iBRGB = [(r: Float, g: Float, b: Float)](repeating: (0, 0, 0), count: ww)
        var cTY = [Float](repeating: 0, count: ww)
        var cBY = [Float](repeating: 0, count: ww)
        var iTOk = [Bool](repeating: false, count: ww)
        var iBOk = [Bool](repeating: false, count: ww)

        let mT0 = py0 + 3, mT1 = min(py1 - 2, py0 + 7)
        let mB0 = max(py0 + 2, py1 - 6), mB1 = py1 - 1
        for wx in 0..<ww {
            let gx = workROI.x0 + wx
            let ct = medRGBCol(gx, py0 - 5, py0 - 2, nil)
            let cb = medRGBCol(gx, py1 + 1, py1 + 5, nil)
            cTRGB[wx] = (ct.0, ct.1, ct.2)
            cBRGB[wx] = (cb.0, cb.1, cb.2)
            cTY[wx] = 0.2126 * ct.0 + 0.7152 * ct.1 + 0.0722 * ct.2
            cBY[wx] = 0.2126 * cb.0 + 0.7152 * cb.1 + 0.0722 * cb.2

            if mT1 > mT0 {
                let limT = min(Float(108.0), max(Float(18.0), cTY[wx] * 0.68))
                let it = medRGBCol(gx, mT0, mT1, limT)
                if it.3 { iTRGB[wx] = (it.0, it.1, it.2); iTOk[wx] = true }
            }
            if mB1 > mB0 {
                let limB = min(Float(108.0), max(Float(18.0), cBY[wx] * 0.68))
                let ib = medRGBCol(gx, mB0, mB1, limB)
                if ib.3 { iBRGB[wx] = (ib.0, ib.1, ib.2); iBOk[wx] = true }
            }
        }

        let intX0 = px0 + 8, intX1 = px1 - 8
        guard intX1 > intX0 else { return nil }
        var tYs: [Float] = [], tCs: [Float] = []
        var tRs: [Float] = [], tGs: [Float] = [], tBs: [Float] = []
        tYs.reserveCapacity((intX1 - intX0) * 2)
        tCs.reserveCapacity((intX1 - intX0) * 2)
        tRs.reserveCapacity((intX1 - intX0) * 2)
        tGs.reserveCapacity((intX1 - intX0) * 2)
        tBs.reserveCapacity((intX1 - intX0) * 2)
        struct SanityPair { let cR: Float; let cG: Float; let cB: Float; let iY: Float; let iCb: Float; let iCr: Float }
        var sanityPairs: [SanityPair] = []
        sanityPairs.reserveCapacity((intX1 - intX0) * 2)

        for gx in intX0..<intX1 {
            let wx = gx - workROI.x0
            if iTOk[wx] {
                let (cy, ccb, ccr) = rgbToYCbCr(cTRGB[wx].r, cTRGB[wx].g, cTRGB[wx].b)
                let (iy, icb, icr) = rgbToYCbCr(iTRGB[wx].r, iTRGB[wx].g, iTRGB[wx].b)
                if cy > 22.0 && iy < 108.0 && (iy / cy) < 0.75 {
                    tYs.append(iy / cy)
                    sanityPairs.append(SanityPair(cR: cTRGB[wx].r, cG: cTRGB[wx].g, cB: cTRGB[wx].b, iY: iy, iCb: icb, iCr: icr))
                    let ca = abs(ccb) + abs(ccr)
                    if ca > 10.0 { tCs.append((abs(icb) + abs(icr)) / ca) }
                    if cTRGB[wx].r > 18.0 { tRs.append(iTRGB[wx].r / cTRGB[wx].r) }
                    if cTRGB[wx].g > 18.0 { tGs.append(iTRGB[wx].g / cTRGB[wx].g) }
                    if cTRGB[wx].b > 18.0 { tBs.append(iTRGB[wx].b / cTRGB[wx].b) }
                }
            }
            if iBOk[wx] {
                let (cy, ccb, ccr) = rgbToYCbCr(cBRGB[wx].r, cBRGB[wx].g, cBRGB[wx].b)
                let (iy, icb, icr) = rgbToYCbCr(iBRGB[wx].r, iBRGB[wx].g, iBRGB[wx].b)
                if cy > 22.0 && iy < 108.0 && (iy / cy) < 0.75 {
                    tYs.append(iy / cy)
                    sanityPairs.append(SanityPair(cR: cBRGB[wx].r, cG: cBRGB[wx].g, cB: cBRGB[wx].b, iY: iy, iCb: icb, iCr: icr))
                    let ca = abs(ccb) + abs(ccr)
                    if ca > 10.0 { tCs.append((abs(icb) + abs(icr)) / ca) }
                    if cBRGB[wx].r > 18.0 { tRs.append(iBRGB[wx].r / cBRGB[wx].r) }
                    if cBRGB[wx].g > 18.0 { tGs.append(iBRGB[wx].g / cBRGB[wx].g) }
                    if cBRGB[wx].b > 18.0 { tBs.append(iBRGB[wx].b / cBRGB[wx].b) }
                }
            }
        }
        guard tYs.count >= 16 else { return nil }
        let tY = min(Float(0.82), max(Float(0.22), medianFloat(tYs)))
        let tC = tCs.count >= 12 ? min(Float(0.92), max(tY, medianFloat(tCs))) : tY
        let tR = tRs.count >= 12 ? min(Float(0.82), max(Float(0.24), medianFloat(tRs))) : tY
        let tG = tGs.count >= 12 ? min(Float(0.82), max(Float(0.24), medianFloat(tGs))) : tY
        let tB = tBs.count >= 12 ? min(Float(0.82), max(Float(0.24), medianFloat(tBs))) : tY

        var sanityErrs: [Float] = []
        sanityErrs.reserveCapacity(sanityPairs.count * 3)
        for sp in sanityPairs {
            let (pr, pg, pb) = yCbCrToRGB(sp.iY / tY, sp.iCb / tC, sp.iCr / tC)
            sanityErrs.append(abs(pr - sp.cR))
            sanityErrs.append(abs(pg - sp.cG))
            sanityErrs.append(abs(pb - sp.cB))
        }
        guard medianFloat(sanityErrs) < 10.5 else { return nil }

        // Step 4: 1D luma-bilateral per-column RGB residual matching via per-channel (tR, tG, tB) at top edge py0+2..<py0+6
        var rawErrTR = [Float](repeating: 0, count: ww)
        var rawErrTG = [Float](repeating: 0, count: ww)
        var rawErrTB = [Float](repeating: 0, count: ww)
        var valT = [Bool](repeating: false, count: ww)
        var rawErrBR = [Float](repeating: 0, count: ww)
        var rawErrBG = [Float](repeating: 0, count: ww)
        var rawErrBB = [Float](repeating: 0, count: ww)
        var valB = [Bool](repeating: false, count: ww)

        let eT0 = py0 + 3, eT1 = min(py1 - 2, py0 + 7)
        for wx in 0..<ww {
            let gx = workROI.x0 + wx
            let inPillX = (gx >= px0 && gx < px1)
            if inPillX && eT1 > eT0 && cTY[wx] >= 4.0 {
                let limT = min(Float(108.0), max(Float(18.0), cTY[wx] * 0.68))
                let itEdge = medRGBCol(gx, eT0, eT1, limT)
                if itEdge.3 {
                    let pr = min(Float(255.0), itEdge.0 / tR)
                    let pg = min(Float(255.0), itEdge.1 / tG)
                    let pb = min(Float(255.0), itEdge.2 / tB)
                    let dr = cTRGB[wx].r - pr, dg = cTRGB[wx].g - pg, db = cTRGB[wx].b - pb
                    if max(abs(dr), max(abs(dg), abs(db))) <= 26.0 {
                        rawErrTR[wx] = dr; rawErrTG[wx] = dg; rawErrTB[wx] = db; valT[wx] = true
                    }
                }
            }
            if inPillX && iBOk[wx] && cBY[wx] >= 4.0 {
                let pr = min(Float(255.0), iBRGB[wx].r / tR)
                let pg = min(Float(255.0), iBRGB[wx].g / tG)
                let pb = min(Float(255.0), iBRGB[wx].b / tB)
                let dr = cBRGB[wx].r - pr, dg = cBRGB[wx].g - pg, db = cBRGB[wx].b - pb
                if max(abs(dr), max(abs(dg), abs(db))) <= 26.0 {
                    rawErrBR[wx] = dr; rawErrBG[wx] = dg; rawErrBB[wx] = db; valB[wx] = true
                }
            }
        }

        func bilateral1D(
            _ er: [Float], _ eg: [Float], _ eb: [Float],
            _ valid: [Bool], _ lumaRef: [Float]
        ) -> ([Float], [Float], [Float]) {
            var or = [Float](repeating: 0, count: ww)
            var og = [Float](repeating: 0, count: ww)
            var ob = [Float](repeating: 0, count: ww)
            let rad = 14
            let inv2s: Float = 1.0 / (2.0 * 12.0 * 12.0)
            for wx in 0..<ww {
                let lo = max(0, wx - rad), hi = min(ww - 1, wx + rad)
                var sr: Float = 0, sg: Float = 0, sb: Float = 0, ws: Float = 0
                let l0 = lumaRef[wx]
                for kx in lo...hi where valid[kx] {
                    let dl = lumaRef[kx] - l0
                    let w = exp(-(dl * dl) * inv2s)
                    sr += er[kx] * w; sg += eg[kx] * w; sb += eb[kx] * w; ws += w
                }
                if ws > 1e-6 {
                    or[wx] = min(Float(18.0), max(Float(-18.0), sr / ws))
                    og[wx] = min(Float(18.0), max(Float(-18.0), sg / ws))
                    ob[wx] = min(Float(18.0), max(Float(-18.0), sb / ws))
                }
            }
            return (or, og, ob)
        }
        let (errTopR, errTopG, errTopB) = bilateral1D(rawErrTR, rawErrTG, rawErrTB, valT, cTY)
        let (errBotR, errBotG, errBotB) = bilateral1D(rawErrBR, rawErrBG, rawErrBB, valB, cBY)

        // Step 5: Measured monotonic sub-pixel rowAlpha, colAlpha, and auto-fit cornerRadius
        var rowAlpha = [Float](repeating: 1.0, count: wh)
        let axLo = min(px1 - 1, px0 + 8), axHi = max(axLo + 1, px1 - 8)
        let invOneMinusTY = 1.0 / max(Float(1e-3), 1.0 - tY)
        var rSamples: [Float] = []
        rSamples.reserveCapacity(axHi - axLo)

        let topEnd = min(wh, (py0 + 5) - workROI.y0)
        if topEnd > 0 {
            for wy in 0..<topEnd {
                let gy = workROI.y0 + wy
                rSamples.removeAll(keepingCapacity: true)
                for gx in axLo..<axHi {
                    let wx = gx - workROI.x0
                    let ref = cTY[wx]
                    let yv = yAt(gx, gy)
                    let lim = max(Float(145.0), ref + Float(18.0))
                    if ref > 22.0 && yv < lim {
                        rSamples.append(yv / ref)
                    }
                }
                let rMed = rSamples.count >= 6 ? min(Float(1.0), max(tY, medianFloat(rSamples))) : ((gy < py0) ? Float(1.0) : tY)
                var a = min(Float(1.0), max(Float(0.0), (1.0 - rMed) * invOneMinusTY))
                if gy < py0 - 1 && a < 0.06 { a = 0.0 }
                rowAlpha[wy] = a
            }
            if topEnd >= 2 {
                for wy in 1..<topEnd { rowAlpha[wy] = max(rowAlpha[wy], rowAlpha[wy - 1]) }
            }
        }

        let botStart = max(topEnd, (py1 - 4) - workROI.y0)
        if botStart < wh {
            for wy in botStart..<wh {
                let gy = workROI.y0 + wy
                rSamples.removeAll(keepingCapacity: true)
                for gx in axLo..<axHi {
                    let wx = gx - workROI.x0
                    let ref = cBY[wx]
                    let yv = yAt(gx, gy)
                    let lim = max(Float(145.0), ref + Float(18.0))
                    if ref > 22.0 && yv < lim {
                        rSamples.append(yv / ref)
                    }
                }
                let rMed = rSamples.count >= 6 ? min(Float(1.0), max(tY, medianFloat(rSamples))) : ((gy >= py1) ? Float(1.0) : tY)
                var a = min(Float(1.0), max(Float(0.0), (1.0 - rMed) * invOneMinusTY))
                if gy >= py1 + 1 && a < 0.06 { a = 0.0 }
                rowAlpha[wy] = a
            }
            if botStart + 1 < wh {
                for wy in (botStart + 1)..<wh { rowAlpha[wy] = min(rowAlpha[wy], rowAlpha[wy - 1]) }
            }
        }
        let botOuterWY = py1 - workROI.y0
        let botOuterAlpha: Float = (botOuterWY >= 0 && botOuterWY < wh) ? rowAlpha[botOuterWY] : Float(0.0)

        var colAlpha = [Float](repeating: 1.0, count: ww)
        let leftEnd = min(ww, (px0 + 5) - workROI.x0)
        if leftEnd > 0 {
            for wx in 0..<leftEnd {
                let gx = workROI.x0 + wx
                let lx = gx - scanROI.x0
                var a: Float
                if !colValid[lx] {
                    a = (gx < px0 || gx >= px1) ? Float(0.0) : Float(1.0)
                } else {
                    let r = min(Float(1.0), max(tY, colR[lx]))
                    a = min(Float(1.0), max(Float(0.0), (1.0 - r) * invOneMinusTY))
                    if gx < px0 - 2 && a < 0.04 { a = 0.0 }
                }
                colAlpha[wx] = a
            }
            if leftEnd >= 2 {
                for wx in 1..<leftEnd { colAlpha[wx] = max(colAlpha[wx], colAlpha[wx - 1]) }
            }
        }
        let rightStart = max(leftEnd, (px1 - 4) - workROI.x0)
        if rightStart < ww {
            for wx in rightStart..<ww {
                let gx = workROI.x0 + wx
                let lx = gx - scanROI.x0
                var a: Float
                if !colValid[lx] {
                    a = (gx < px0 || gx >= px1) ? Float(0.0) : Float(1.0)
                } else {
                    let r = min(Float(1.0), max(tY, colR[lx]))
                    a = min(Float(1.0), max(Float(0.0), (1.0 - r) * invOneMinusTY))
                    if gx >= px1 + 2 && a < 0.04 { a = 0.0 }
                }
                colAlpha[wx] = a
            }
            if rightStart + 1 < ww {
                for wx in (rightStart + 1)..<ww { colAlpha[wx] = min(colAlpha[wx], colAlpha[wx - 1]) }
            }
        }

        let rCap = min(14, max(4, pillH / 2))
        var candRadii = [4, 6, 8, 10, 12, 14].filter { $0 <= rCap }
        if candRadii.isEmpty { candRadii = [rCap] }
        let rBox = min(14, min(pillROI.w / 2, pillH / 2))
        var cornerSamples: [(gx: Int, gy: Int, yv: Float, yRef: Float)] = []
        cornerSamples.reserveCapacity(rBox * rBox * 4)
        let midPy = (py0 + py1) / 2
        for wy in 0..<wh {
            let gy = workROI.y0 + wy
            guard gy < py0 + rBox || gy >= py1 - rBox else { continue }
            let isTopCorner = (gy < midPy)
            for wx in 0..<ww {
                let gx = workROI.x0 + wx
                guard gx < px0 + rBox || gx >= px1 - rBox else { continue }
                let yv = yAt(gx, gy)
                let yRef = isTopCorner ? cTY[wx] : cBY[wx]
                if yv < 115.0 && yRef >= 20.0 {
                    cornerSamples.append((gx, gy, yv, yRef))
                }
            }
        }
        var bestRadius = min(10, rCap)
        if !cornerSamples.isEmpty {
            var bestScore = Float.greatestFiniteMagnitude
            for r in candRadii {
                var errSum: Float = 0
                for cs in cornerSamples {
                    let sd = signedDistToRoundedRect(x: cs.gx, y: cs.gy, roi: pillROI, radius: r)
                    let a = min(Float(1.0), max(Float(0.0), Float(0.5) - sd))
                    let predY = (1.0 - a * (1.0 - tY)) * cs.yRef
                    errSum += abs(cs.yv - predY)
                }
                if errSum < bestScore { bestScore = errSum; bestRadius = r }
            }
        }

        // Step 6: Zero-false-positive seed + grow2/grow3 hysteresis + drop-shadow undershoot absorption + 4 corner arcs
        var yInv = [Float](repeating: 0, count: ww * wh)
        var cbInv = [Float](repeating: 0, count: ww * wh)
        var crInv = [Float](repeating: 0, count: ww * wh)
        var yRaw = [Float](repeating: 0, count: ww * wh)
        var rawChArr = [Float](repeating: 0, count: ww * wh)
        var alphaMap = [Float](repeating: 0, count: ww * wh)
        var inCornerArc = [Bool](repeating: false, count: ww * wh)

        for wy in 0..<wh {
            let gy = workROI.y0 + wy
            let inCornerY = (gy < py0 + bestRadius || gy >= py1 - bestRadius)
            let rowOff = wy * ww
            for wx in 0..<ww {
                let gx = workROI.x0 + wx
                let wp = rowOff + wx
                let rectA = rowAlpha[wy] * colAlpha[wx]
                var a = rectA
                if inCornerY && (gx < px0 + bestRadius || gx >= px1 - bestRadius) {
                    let sd = signedDistToRoundedRect(x: gx, y: gy, roi: pillROI, radius: bestRadius)
                    a = min(rectA, min(Float(1.0), max(Float(0.0), Float(0.5) - sd)))
                    if abs(sd) <= 2.5 { inCornerArc[wp] = true }
                }
                alphaMap[wp] = a
                let tyEff = 1.0 - a * (1.0 - tY)
                let tcEff = 1.0 - a * (1.0 - tC)
                let (rr, rg, rb) = rgbAt(gx, gy)
                let (yv, cbv, crv) = rgbToYCbCr(rr, rg, rb)
                yRaw[wp] = yv
                rawChArr[wp] = max(rr, max(rg, rb)) - min(rr, min(rg, rb))
                yInv[wp] = yv / max(Float(0.15), tyEff)
                cbInv[wp] = cbv / max(Float(0.15), tcEff)
                crInv[wp] = crv / max(Float(0.15), tcEff)
            }
        }

        var cTCb = [Float](repeating: 0, count: ww)
        var cTCr = [Float](repeating: 0, count: ww)
        var cBCb = [Float](repeating: 0, count: ww)
        var cBCr = [Float](repeating: 0, count: ww)
        for wx in 0..<ww {
            let (_, tcb, tcr) = rgbToYCbCr(cTRGB[wx].r, cTRGB[wx].g, cTRGB[wx].b)
            let (_, bcb, bcr) = rgbToYCbCr(cBRGB[wx].r, cBRGB[wx].g, cBRGB[wx].b)
            cTCb[wx] = tcb; cTCr[wx] = tcr
            cBCb[wx] = bcb; cBCr[wx] = bcr
        }

        var strokeSeed = [Bool](repeating: false, count: ww * wh)
        let textY0 = max(py0 + 2, raw.y0 - 6), textY1 = min(py1 - 1, raw.y1 + 6)
        let textX0 = max(px0 + 2, raw.x0 - 8), textX1 = min(px1 - 2, raw.x1 + 8)
        let denomH = Float(max(1, pillH - 1))
        for wy in 0..<wh {
            let gy = workROI.y0 + wy
            guard gy >= textY0 && gy < textY1 else { continue }
            let fy = min(Float(1.0), max(Float(0.0), Float(gy - py0) / denomH))
            let iy = 1.0 - fy
            let wyU = max(0, wy - 1), wyD = min(wh - 1, wy + 1)
            let rowOff = wy * ww
            for wx in 0..<ww {
                let gx = workROI.x0 + wx
                guard gx >= textX0 && gx < textX1 else { continue }
                let wp = rowOff + wx
                let yi = yInv[wp]
                let yr = yRaw[wp]
                let maxO = max(cTY[wx], cBY[wx])
                let rawCh = rawChArr[wp]
                let s1 = yi > 250.0 || (yi > 235.0 && yi > maxO + 35.0)
                let s2 = yi > 140.0 && rawCh < 36.0 && yi > maxO + 38.0
                let s3 = yr > 36.0 && rawCh < 18.0 && yi > maxO + 45.0
                var s4 = false
                if yr > 24.0 {
                    let bgCb = iy * cTCb[wx] + fy * cBCb[wx]
                    let bgCr = iy * cTCr[wx] + fy * cBCr[wx]
                    let dC = abs(cbInv[wp] - bgCb) + abs(crInv[wp] - bgCr)
                    if dC > 42.0 {
                        let wxL = max(0, wx - 1), wxR = min(ww - 1, wx + 1)
                        let localGrad = max(
                            max(abs(yInv[rowOff + wxL] - yi), abs(yInv[rowOff + wxR] - yi)),
                            max(abs(yInv[wyU * ww + wx] - yi), abs(yInv[wyD * ww + wx] - yi))
                        )
                        if localGrad > 22.0 { s4 = true }
                    }
                }
                if s1 || s2 || s3 || s4 { strokeSeed[wp] = true }
            }
        }

        let grow2 = dilateEllipse(strokeSeed, w: ww, h: wh, k: 5)
        let grow3 = dilateEllipse(strokeSeed, w: ww, h: wh, k: 7)
        var finalStroke = grow2
        for wy in 0..<wh {
            let gy = workROI.y0 + wy
            guard gy >= textY0 && gy < textY1 else { continue }
            let rowOff = wy * ww
            for wx in 0..<ww {
                let gx = workROI.x0 + wx
                guard gx >= textX0 && gx < textX1 else { continue }
                let wp = rowOff + wx
                let yi = yInv[wp]
                let maxO = max(cTY[wx], cBY[wx])
                let minO = min(cTY[wx], cBY[wx])
                let rawCh = rawChArr[wp]
                if grow3[wp] && !grow2[wp] {
                    if yi > 220.0 || (yi > maxO + 22.0 && rawCh < 32.0) || (minO >= 45.0 && yi < minO - 22.0) {
                        finalStroke[wp] = true
                    }
                }
                if !finalStroke[wp] && minO >= 55.0 && yi < minO - 24.0 && wy >= 4 {
                    let seedRow = (wy - 4) * ww
                    let xL = max(0, wx - 1), xR = min(ww - 1, wx + 1)
                    if strokeSeed[seedRow + xL] || strokeSeed[seedRow + wx] || strokeSeed[seedRow + xR] {
                        finalStroke[wp] = true
                    }
                }
            }
        }

        var keepHoleMask = [Bool](repeating: false, count: ww * wh)
        for wp in 0..<(ww * wh) {
            keepHoleMask[wp] = (finalStroke[wp] && alphaMap[wp] > 0.05) || inCornerArc[wp]
        }

        var topMarginEndY = py0
        var topRevealCols = [Bool](repeating: false, count: ww)
        var topColEndY = [Int](repeating: 0, count: ww)
        var botMarginStartY = py1
        var botRevealCols = [Bool](repeating: false, count: ww)
        if pillH > 58 {
            var firstTxtY = py1
            let scanX0 = px0 + 4, scanX1 = px1 - 4
            if scanX1 > scanX0 {
                for gy in (py0 + 2)..<py1 {
                    let wy = gy - workROI.y0
                    let rowOff = wy * ww
                    var cnt = 0
                    for gx in scanX0..<scanX1 {
                        let wx = gx - workROI.x0
                        let wp = rowOff + wx
                        let isTxt = strokeSeed[wp] || (
                            yRaw[wp] > max(Float(115.0), Float(0.75) * max(cTY[wx], cBY[wx]) + 28.0) &&
                            rawChArr[wp] < 40.0
                        )
                        if isTxt {
                            cnt += 1
                            if cnt >= 3 { break }
                        }
                    }
                    if cnt >= 3 {
                        firstTxtY = gy
                        break
                    }
                }
            }

            let candEndY = firstTxtY - 2
            let revX0 = max(0, (px0 + 14) - workROI.x0)
            let revX1 = min(ww, (px1 - 14) - workROI.x0)
            if candEndY - py0 >= 6 && revX1 > revX0 {
                var rawRev = [Bool](repeating: false, count: ww)
                for wx in revX0..<revX1 {
                    rawRev[wx] = (cTY[wx] >= 42.0)
                }
                var gapStart = -1
                var prevTrue = false
                for wx in revX0..<revX1 {
                    if rawRev[wx] {
                        if prevTrue && gapStart >= 0 && (wx - gapStart) <= 10 {
                            for gx in gapStart..<wx { rawRev[gx] = true }
                        }
                        prevTrue = true
                        gapStart = -1
                    } else if prevTrue && gapStart < 0 {
                        gapStart = wx
                    }
                }
                var rx = revX0
                while rx < revX1 {
                    if !rawRev[rx] {
                        rx += 1
                        continue
                    }
                    let r0 = rx
                    while rx < revX1 && rawRev[rx] { rx += 1 }
                    if rx - r0 >= 24 {
                        for k in r0..<rx { topRevealCols[k] = true }
                    }
                }

                let uY0 = py0 + 3, uY1 = min(candEndY, py0 + 6)
                let lY0 = max(py0 + 3, candEndY - 3), lY1 = candEndY
                if uY1 > uY0 && lY1 > lY0 && topRevealCols.contains(true) {
                    var uRats: [Float] = []
                    var lRats: [Float] = []
                    uRats.reserveCapacity((uY1 - uY0) * (revX1 - revX0))
                    lRats.reserveCapacity((lY1 - lY0) * (revX1 - revX0))
                    for wx in revX0..<revX1 where topRevealCols[wx] {
                        let ref = cTY[wx]
                        guard ref > 10.0 else { continue }
                        for gy in uY0..<uY1 {
                            let wp = (gy - workROI.y0) * ww + wx
                            uRats.append(yRaw[wp] / ref)
                        }
                        for gy in lY0..<lY1 {
                            let wp = (gy - workROI.y0) * ww + wx
                            lRats.append(yRaw[wp] / ref)
                        }
                    }
                    if uRats.count >= 12 && lRats.count >= 12 && medianFloat(lRats) >= medianFloat(uRats) * Float(0.85) {
                        topMarginEndY = candEndY
                        for wx in 0..<ww where topRevealCols[wx] {
                            topColEndY[wx] = topMarginEndY
                        }
                        let scanY0 = py0 + 2
                        let scanY1 = min(py1, py0 + 30)
                        let scanH = scanY1 - scanY0
                        if scanH >= 8 {
                            var txtOcc = [Bool](repeating: false, count: scanH * ww)
                            for gy in scanY0..<scanY1 {
                                let rowOff = (gy - workROI.y0) * ww
                                let occRow = (gy - scanY0) * ww
                                for wx in 0..<ww {
                                    let wp = rowOff + wx
                                    if strokeSeed[wp] || (yRaw[wp] > max(Float(95.0), Float(0.72) * max(cTY[wx], cBY[wx]) + 22.0) && rawChArr[wp] < 42.0) {
                                        txtOcc[occRow + wx] = true
                                    }
                                }
                            }
                            var txtDil = [Bool](repeating: false, count: scanH * ww)
                            for dy in 0..<scanH {
                                let row = dy * ww
                                for wx in 0..<ww where txtOcc[row + wx] {
                                    let xL = max(0, wx - 8), xR = min(ww - 1, wx + 8)
                                    for kx in xL...xR { txtDil[row + kx] = true }
                                }
                            }
                            var rawEnd = [Int](repeating: topMarginEndY, count: ww)
                            for wx in revX0..<revX1 where topRevealCols[wx] {
                                var colFirstTxt = scanY1
                                for dy in 0..<scanH where txtDil[dy * ww + wx] {
                                    colFirstTxt = scanY0 + dy
                                    break
                                }
                                rawEnd[wx] = min(py0 + 22, max(topMarginEndY, colFirstTxt - 5))
                            }
                            var cx = revX0
                            while cx < revX1 {
                                if !(topRevealCols[cx] && rawEnd[cx] > topMarginEndY + 2) {
                                    cx += 1
                                    continue
                                }
                                let r0 = cx
                                while cx < revX1 && topRevealCols[cx] && rawEnd[cx] > topMarginEndY + 2 { cx += 1 }
                                if cx - r0 >= 24 {
                                    for wx in r0..<cx {
                                        let dEdge = min(wx - r0, cx - 1 - wx)
                                        let extra = rawEnd[wx] - topMarginEndY
                                        topColEndY[wx] = topMarginEndY + (extra * min(6, dEdge + 1)) / 6
                                    }
                                }
                            }
                        }
                    } else {
                        topRevealCols = [Bool](repeating: false, count: ww)
                    }
                } else {
                    topRevealCols = [Bool](repeating: false, count: ww)
                }
            }

            var lastTxtY = py0
            if scanX1 > scanX0 {
                for gy in stride(from: py1 - 2, through: py0 + 2, by: -1) {
                    let wy = gy - workROI.y0
                    let rowOff = wy * ww
                    var cnt = 0
                    for gx in scanX0..<scanX1 {
                        let wx = gx - workROI.x0
                        let wp = rowOff + wx
                        let isTxt = strokeSeed[wp] || (
                            yRaw[wp] > max(Float(115.0), Float(0.75) * max(cTY[wx], cBY[wx]) + 28.0) &&
                            rawChArr[wp] < 40.0
                        )
                        if isTxt {
                            cnt += 1
                            if cnt >= 3 { break }
                        }
                    }
                    if cnt >= 3 {
                        lastTxtY = gy
                        break
                    }
                }
            }

            let candBotStartY = max(lastTxtY + 3, py1 - 9)
            if py1 - candBotStartY >= 6 && revX1 > revX0 {
                var rawBotRev = [Bool](repeating: false, count: ww)
                for wx in revX0..<revX1 {
                    rawBotRev[wx] = (cBY[wx] >= 42.0)
                }
                var gapStart = -1
                var prevTrue = false
                for wx in revX0..<revX1 {
                    if rawBotRev[wx] {
                        if prevTrue && gapStart >= 0 && (wx - gapStart) <= 10 {
                            for gx in gapStart..<wx { rawBotRev[gx] = true }
                        }
                        prevTrue = true
                        gapStart = -1
                    } else if prevTrue && gapStart < 0 {
                        gapStart = wx
                    }
                }
                var rx = revX0
                while rx < revX1 {
                    if !rawBotRev[rx] {
                        rx += 1
                        continue
                    }
                    let r0 = rx
                    while rx < revX1 && rawBotRev[rx] { rx += 1 }
                    if rx - r0 >= 24 {
                        for k in r0..<rx { botRevealCols[k] = true }
                    }
                }

                let uBY0 = candBotStartY, uBY1 = min(py1 - 2, candBotStartY + 3)
                let lBY0 = max(candBotStartY, py1 - 5), lBY1 = py1 - 2
                if uBY1 > uBY0 && lBY1 > lBY0 && botRevealCols.contains(true) {
                    var uBRats: [Float] = []
                    var lBRats: [Float] = []
                    uBRats.reserveCapacity((uBY1 - uBY0) * (revX1 - revX0))
                    lBRats.reserveCapacity((lBY1 - lBY0) * (revX1 - revX0))
                    for wx in revX0..<revX1 where botRevealCols[wx] {
                        let ref = cBY[wx]
                        guard ref > 10.0 else { continue }
                        for gy in uBY0..<uBY1 {
                            let wp = (gy - workROI.y0) * ww + wx
                            uBRats.append(yRaw[wp] / ref)
                        }
                        for gy in lBY0..<lBY1 {
                            let wp = (gy - workROI.y0) * ww + wx
                            lBRats.append(yRaw[wp] / ref)
                        }
                    }
                    if uBRats.count >= 12 && lBRats.count >= 12 && medianFloat(uBRats) >= medianFloat(lBRats) * Float(0.92) {
                        botMarginStartY = candBotStartY
                    } else {
                        botRevealCols = [Bool](repeating: false, count: ww)
                    }
                } else {
                    botRevealCols = [Bool](repeating: false, count: ww)
                }
            }
        }

        let topChromaStartY = max(0, py0 - 5)
        var topRowCbT: [Float] = []
        var topRowCrT: [Float] = []
        var topRowLumaT: [Float] = []
        if topMarginEndY > py0 + 3 && px1 - px0 > 16 && py0 - 9 >= scanROI.y0 {
            let cScanX0 = px0 + 8, cScanX1 = px1 - 8
            var cCleanCb = [Float](repeating: 0, count: ww)
            var cCleanCr = [Float](repeating: 0, count: ww)
            var cCleanOk = [Bool](repeating: false, count: ww)
            for gx in cScanX0..<cScanX1 {
                let wx = gx - workROI.x0
                guard wx >= 0 && wx < ww else { continue }
                let cc = medRGBCol(gx, py0 - 9, py0 - 5, nil)
                if cc.3 {
                    let (_, cb, cr) = rgbToYCbCr(cc.0, cc.1, cc.2)
                    cCleanCb[wx] = cb
                    cCleanCr[wx] = cr
                    cCleanOk[wx] = true
                }
            }
            var steadyLumaCols: [(gx: Int, refY: Float)] = []
            var strictCbCols: [(gx: Int, refCb: Float)] = []
            var relaxedCbCols: [(gx: Int, refCb: Float)] = []
            var strictCrCols: [(gx: Int, refCr: Float)] = []
            var relaxedCrCols: [(gx: Int, refCr: Float)] = []
            let cCap = max(1, cScanX1 - cScanX0)
            steadyLumaCols.reserveCapacity(cCap)
            strictCbCols.reserveCapacity(cCap)
            relaxedCbCols.reserveCapacity(cCap)
            strictCrCols.reserveCapacity(cCap)
            relaxedCrCols.reserveCapacity(cCap)
            for gx in cScanX0..<cScanX1 {
                let wx = gx - workROI.x0
                guard wx >= 0 && wx < ww && iTOk[wx] else { continue }
                let iTY = 0.2126 * iTRGB[wx].r + 0.7152 * iTRGB[wx].g + 0.0722 * iTRGB[wx].b
                let ratY = iTY / max(Float(1.0), cTY[wx])
                guard iTY < 110.0 && abs(ratY - tY) < 0.06 else { continue }
                let vGrad = abs(yAt(gx, py0 - 2) - yAt(gx, py0 - 6))
                let wxL = max(0, wx - 4), wxR = min(ww - 1, wx + 4)
                let hGrad = abs(cTY[wx] - cTY[wxL]) + abs(cTY[wx] - cTY[wxR])
                if cTY[wx] > 38.0 && vGrad < 4.5 && hGrad < 10.0 {
                    steadyLumaCols.append((gx, cTY[wx]))
                }
                guard cCleanOk[wx] && cTY[wx] > 18.0 else { continue }
                let (r6, g6, b6) = rgbAt(gx, py0 - 6)
                let (r9, g9, b9) = rgbAt(gx, py0 - 9)
                let (_, cb6, cr6) = rgbToYCbCr(r6, g6, b6)
                let (_, cb9, cr9) = rgbToYCbCr(r9, g9, b9)
                let cVGrad = abs(cb6 - cb9) + abs(cr6 - cr9)
                let cHGrad = abs(cCleanCr[wx] - cCleanCr[wxL]) + abs(cCleanCr[wx] - cCleanCr[wxR])
                let absCb = abs(cCleanCb[wx]), absCr = abs(cCleanCr[wx])
                if vGrad < 5.0 && cVGrad < 6.0 && hGrad < 10.0 && cHGrad < 8.0 {
                    if absCb > 8.0 { strictCbCols.append((gx, cCleanCb[wx])) }
                    if absCr > 10.0 { strictCrCols.append((gx, cCleanCr[wx])) }
                }
                if vGrad < 8.0 && cVGrad < 9.0 && hGrad < 14.0 && cHGrad < 12.0 {
                    if absCb > 5.0 { relaxedCbCols.append((gx, cCleanCb[wx])) }
                    if absCr > 6.0 { relaxedCrCols.append((gx, cCleanCr[wx])) }
                }
            }
            let cbCols = strictCbCols.count >= 10 ? strictCbCols : (relaxedCbCols.count >= 6 ? relaxedCbCols : [])
            let crCols = strictCrCols.count >= 10 ? strictCrCols : (relaxedCrCols.count >= 6 ? relaxedCrCols : [])
            let rowStopY = min(H - 1, topMarginEndY)
            if rowStopY >= topChromaStartY {
                topRowCbT.reserveCapacity(rowStopY - topChromaStartY + 1)
                topRowCrT.reserveCapacity(rowStopY - topChromaStartY + 1)
                topRowLumaT.reserveCapacity(rowStopY - topChromaStartY + 1)
                var prevTCb: Float = 1.0
                var prevTCr: Float = 1.0
                var prevTY: Float = 1.0
                var cbRats: [Float] = []
                var crRats: [Float] = []
                var yRats: [Float] = []
                cbRats.reserveCapacity(cbCols.count)
                crRats.reserveCapacity(crCols.count)
                yRats.reserveCapacity(steadyLumaCols.count)
                for gy in topChromaStartY...rowStopY {
                    let wy = gy - workROI.y0
                    let a: Float = (wy >= 0 && wy < wh) ? rowAlpha[wy] : 0.0
                    let tYEff = 1.0 - a * (1.0 - tY)
                    if gy <= py0 + 2 || steadyLumaCols.count < 12 {
                        topRowLumaT.append(tYEff)
                    } else {
                        yRats.removeAll(keepingCapacity: true)
                        for item in steadyLumaCols {
                            yRats.append(yAt(item.gx, gy) / item.refY)
                        }
                        let rawTY = min(min(Float(0.85), tY * 1.12), max(max(Float(0.35), tY * 0.80), medianFloat(yRats)))
                        let ty = min(prevTY, rawTY)
                        prevTY = ty
                        topRowLumaT.append(ty)
                    }
                    let loClamp: Float = (gy < py0 - 1) ? 0.72 : max(Float(0.36), tY * 0.80)
                    if !cbCols.isEmpty {
                        cbRats.removeAll(keepingCapacity: true)
                        for item in cbCols {
                            let (r, g, b) = rgbAt(item.gx, gy)
                            let (_, cb, _) = rgbToYCbCr(r, g, b)
                            if cb * item.refCb > 0 {
                                cbRats.append(cb / item.refCb)
                            }
                        }
                        if cbRats.count >= 4 {
                            var rawTCb = min(Float(1.0), max(loClamp, medianFloat(cbRats)))
                            if gy < py0 - 1 && rawTCb > 0.98 { rawTCb = 1.0 }
                            prevTCb = min(prevTCb, rawTCb)
                            topRowCbT.append(prevTCb)
                        } else {
                            prevTCb = min(prevTCb, tYEff)
                            topRowCbT.append(prevTCb)
                        }
                    } else {
                        prevTCb = min(prevTCb, tYEff)
                        topRowCbT.append(prevTCb)
                    }
                    if !crCols.isEmpty {
                        crRats.removeAll(keepingCapacity: true)
                        for item in crCols {
                            let (r, g, b) = rgbAt(item.gx, gy)
                            let (_, _, cr) = rgbToYCbCr(r, g, b)
                            if cr * item.refCr > 0 {
                                crRats.append(cr / item.refCr)
                            }
                        }
                        if crRats.count >= 4 {
                            var rawTCr = min(Float(1.0), max(loClamp, medianFloat(crRats)))
                            if gy < py0 - 1 && rawTCr > 0.98 { rawTCr = 1.0 }
                            prevTCr = min(prevTCr, rawTCr)
                            topRowCrT.append(prevTCr)
                        } else {
                            prevTCr = min(prevTCr, tYEff)
                            topRowCrT.append(prevTCr)
                        }
                    } else {
                        prevTCr = min(prevTCr, tYEff)
                        topRowCrT.append(prevTCr)
                    }
                }
            }
        }

        let botRowStartY = max(0, botMarginStartY - 1)
        var botRowLumaT: [Float] = []
        var botRowCbT: [Float] = []
        var botRowCrT: [Float] = []
        if botMarginStartY < py1 - 3 && px1 - px0 > 16 && py1 + 6 <= scanROI.y1 {
            let bScanX0 = px0 + 8, bScanX1 = px1 - 8
            var steadyBotLumaCols: [(gx: Int, refY: Float)] = []
            var strictBotCbCols: [(gx: Int, refCb: Float)] = []
            var relaxedBotCbCols: [(gx: Int, refCb: Float)] = []
            var strictBotCrCols: [(gx: Int, refCr: Float)] = []
            var relaxedBotCrCols: [(gx: Int, refCr: Float)] = []
            let bCap = max(1, bScanX1 - bScanX0)
            steadyBotLumaCols.reserveCapacity(bCap)
            strictBotCbCols.reserveCapacity(bCap)
            relaxedBotCbCols.reserveCapacity(bCap)
            strictBotCrCols.reserveCapacity(bCap)
            relaxedBotCrCols.reserveCapacity(bCap)
            for gx in bScanX0..<bScanX1 {
                let wx = gx - workROI.x0
                guard wx >= 0 && wx < ww && iBOk[wx] else { continue }
                let cbClean = medRGBCol(gx, py1 + 2, py1 + 6, nil)
                guard cbClean.3 else { continue }
                let (cBotY, cBotCb, cBotCr) = rgbToYCbCr(cbClean.0, cbClean.1, cbClean.2)
                let iBY = 0.2126 * iBRGB[wx].r + 0.7152 * iBRGB[wx].g + 0.0722 * iBRGB[wx].b
                let ratYB = iBY / max(Float(1.0), cBotY)
                let vGradB = abs(yAt(gx, py1 + 2) - yAt(gx, py1 + 5))
                let wxL = max(0, wx - 4), wxR = min(ww - 1, wx + 4)
                let hGradB = abs(cBY[wx] - cBY[wxL]) + abs(cBY[wx] - cBY[wxR])
                if cBotY > 38.0 && iBY < 110.0 && abs(ratYB - tY) < 0.06 && vGradB < 4.5 && hGradB < 10.0 {
                    steadyBotLumaCols.append((gx, cBotY))
                    if abs(cBotCb) > 4.5 {
                        strictBotCbCols.append((gx, cBotCb))
                    }
                    if abs(cBotCb) > 3.5 {
                        relaxedBotCbCols.append((gx, cBotCb))
                    }
                    if abs(cBotCr) > 6.0 {
                        strictBotCrCols.append((gx, cBotCr))
                    }
                    if abs(cBotCr) > 4.5 {
                        relaxedBotCrCols.append((gx, cBotCr))
                    }
                }
            }
            let botCbCols = strictBotCbCols.count >= 8 ? strictBotCbCols : (relaxedBotCbCols.count >= 6 ? relaxedBotCbCols : [])
            let botCrCols = strictBotCrCols.count >= 8 ? strictBotCrCols : (relaxedBotCrCols.count >= 6 ? relaxedBotCrCols : [])
            let botRowStopY = min(H - 1, py1 + 1)
            if botRowStopY >= botRowStartY {
                botRowLumaT.reserveCapacity(botRowStopY - botRowStartY + 1)
                botRowCbT.reserveCapacity(botRowStopY - botRowStartY + 1)
                botRowCrT.reserveCapacity(botRowStopY - botRowStartY + 1)
                var prevBotTY: Float = 0.0
                var prevBotTCb: Float = 0.0
                var prevBotTCr: Float = 0.0
                var lastMidBotTCb: Float = tY
                var lastMidBotTCr: Float = tY
                var ybRats: [Float] = []
                var cbRats: [Float] = []
                var crRats: [Float] = []
                ybRats.reserveCapacity(steadyBotLumaCols.count)
                cbRats.reserveCapacity(botCbCols.count)
                crRats.reserveCapacity(botCrCols.count)
                for gy in botRowStartY...botRowStopY {
                    let wy = gy - workROI.y0
                    let a: Float = (wy >= 0 && wy < wh) ? rowAlpha[wy] : 0.0
                    let tYEff = 1.0 - a * (1.0 - tY)
                    if gy >= py1 - 2 || steadyBotLumaCols.count < 12 {
                        botRowLumaT.append(tYEff)
                    } else {
                        ybRats.removeAll(keepingCapacity: true)
                        for item in steadyBotLumaCols {
                            ybRats.append(yAt(item.gx, gy) / item.refY)
                        }
                        let rawBotTY = min(min(Float(0.85), tY * 1.12), max(max(Float(0.36), tY * 0.82), medianFloat(ybRats)))
                        let ty = max(prevBotTY, rawBotTY)
                        prevBotTY = ty
                        botRowLumaT.append(ty)
                    }
                    if gy >= py1 - 2 || botCbCols.isEmpty {
                        botRowCbT.append(1.0 - a * (1.0 - lastMidBotTCb))
                    } else {
                        cbRats.removeAll(keepingCapacity: true)
                        for item in botCbCols {
                            let (r, g, b) = rgbAt(item.gx, gy)
                            let (_, cb, _) = rgbToYCbCr(r, g, b)
                            if cb * item.refCb > 0 {
                                cbRats.append(cb / item.refCb)
                            }
                        }
                        if cbRats.count >= 4 {
                            let rawTCb = min(Float(1.0), max(max(Float(0.42), tY * 0.90), medianFloat(cbRats)))
                            let tcb = max(prevBotTCb, rawTCb)
                            prevBotTCb = tcb
                            lastMidBotTCb = tcb
                            botRowCbT.append(tcb)
                        } else {
                            botRowCbT.append(1.0 - a * (1.0 - lastMidBotTCb))
                        }
                    }
                    if gy >= py1 - 2 || botCrCols.isEmpty {
                        botRowCrT.append(1.0 - a * (1.0 - lastMidBotTCr))
                    } else {
                        crRats.removeAll(keepingCapacity: true)
                        for item in botCrCols {
                            let (r, g, b) = rgbAt(item.gx, gy)
                            let (_, _, cr) = rgbToYCbCr(r, g, b)
                            if cr * item.refCr > 0 {
                                crRats.append(cr / item.refCr)
                            }
                        }
                        if crRats.count >= 4 {
                            let rawTCr = min(Float(1.0), max(max(Float(0.42), tY * 0.90), medianFloat(crRats)))
                            let tcr = max(prevBotTCr, rawTCr)
                            prevBotTCr = tcr
                            lastMidBotTCr = tcr
                            botRowCrT.append(tcr)
                        } else {
                            botRowCrT.append(1.0 - a * (1.0 - lastMidBotTCr))
                        }
                    }
                }
            }
        }

        return BottomYCbCrPill(
            workROI: workROI, pillROI: pillROI, cornerRadius: bestRadius,
            tY: tY, tC: tC, tR: tR, tG: tG, tB: tB,
            rowAlpha: rowAlpha, colAlpha: colAlpha,
            errTopR: errTopR, errTopG: errTopG, errTopB: errTopB,
            errBotR: errBotR, errBotG: errBotG, errBotB: errBotB,
            keepHoleMask: keepHoleMask,
            topMarginEndY: topMarginEndY,
            topRevealCols: topRevealCols,
            botOuterAlpha: botOuterAlpha,
            topChromaStartY: topChromaStartY,
            topRowCbT: topRowCbT,
            topRowCrT: topRowCrT,
            topRowLumaT: topRowLumaT,
            topColEndY: topColEndY,
            botMarginStartY: botMarginStartY,
            botRevealCols: botRevealCols,
            botRowStartY: botRowStartY,
            botRowLumaT: botRowLumaT,
            botRowCbT: botRowCbT,
            botRowCrT: botRowCrT
        )
    }

    static func applyBottomYCbCrPillDeScrim(
        resRGB: inout [UInt8],
        imgW: Int,
        imgH: Int,
        pill: BottomYCbCrPill
    ) {
        let wROI = pill.workROI
        let pROI = pill.pillROI
        let ww = wROI.w, wh = wROI.h
        let hasTop = (pill.topMarginEndY > pROI.y0 + 3 && pill.topRevealCols.count == ww && pill.topRevealCols.contains(true))
        let hasBot = (pill.botMarginStartY < pROI.y1 - 3 && pill.botRevealCols.count == ww && pill.botRevealCols.contains(true))
        guard ww > 0 && wh > 0, (hasTop || hasBot), resRGB.count == imgW * imgH * 3 else { return }

        if hasTop {
            var deScrimCols = [Bool](repeating: false, count: ww)
            for wx in 0..<ww {
                deScrimCols[wx] = pill.topRevealCols[wx]
                    || (wx > 0 && pill.topRevealCols[wx - 1])
                    || (wx + 1 < ww && pill.topRevealCols[wx + 1])
            }

            // Pass 0: Repair H.264 4:2:0 chroma bleed 4-5 rows above py0 (preserve full-res luma Y, restore Cb/Cr separately)
            let preChromaEndY = min(imgH, pROI.y0 - 1)
            if (!pill.topRowCbT.isEmpty || !pill.topRowCrT.isEmpty) && preChromaEndY > pill.topChromaStartY {
                let xLo = max(0, pROI.x0)
                let xHi = min(imgW, pROI.x1)
                for gy in pill.topChromaStartY..<preChromaEndY {
                    let cIdx = gy - pill.topChromaStartY
                    let tCb = (cIdx >= 0 && cIdx < pill.topRowCbT.count) ? pill.topRowCbT[cIdx] : Float(1.0)
                    let tCr = (cIdx >= 0 && cIdx < pill.topRowCrT.count) ? pill.topRowCrT[cIdx] : Float(1.0)
                    guard tCb < 0.995 || tCr < 0.995 else { continue }
                    let gRow = gy * imgW
                    for gx in xLo..<xHi {
                        let go = (gRow + gx) * 3
                        let (y, cb, cr) = rgbToYCbCr(Float(resRGB[go]), Float(resRGB[go + 1]), Float(resRGB[go + 2]))
                        let tCbPre = max(Float(0.72), min(Float(1.0), tCb))
                        let tCrPre = max(Float(0.72), min(Float(1.0), tCr))
                        let dCb = min(Float(18.0), max(Float(-18.0), cb / tCbPre - cb))
                        let dCr = min(Float(18.0), max(Float(-18.0), cr / tCrPre - cr))
                        let (nr, ng, nb) = yCbCrToRGB(y, cb + dCb, cr + dCr)
                        resRGB[go] = UInt8(min(255, max(0, Int(nr + 0.5))))
                        resRGB[go + 1] = UInt8(min(255, max(0, Int(ng + 0.5))))
                        resRGB[go + 2] = UInt8(min(255, max(0, Int(nb + 0.5))))
                    }
                }
            }

            let maxTopEndY = max(pill.topMarginEndY, pill.topColEndY.max() ?? pill.topMarginEndY)
            let hasColEndY = (pill.topColEndY.count == ww)
            let yStartDeScrim = max(wROI.y0, pROI.y0 - 1)
            let yEndDeScrim = min(wROI.y0 + wh, maxTopEndY + 1)
            if yEndDeScrim > yStartDeScrim {
                let tailFloor = max(Float(0.40), pill.tY * Float(0.88))
                let tailTY = max(tailFloor, pill.topRowLumaT.last ?? pill.tY)
                let tailTCb = max(tailFloor, pill.topRowCbT.last ?? pill.tY)
                let tailTCr = max(tailFloor, pill.topRowCrT.last ?? pill.tY)
                var topGexLim = [Float](repeating: 999.0, count: ww)
                let gYLo = max(0, pROI.y0 - 6), gYHi = max(0, pROI.y0 - 2)
                if gYHi > gYLo {
                    for wx in 0..<ww where deScrimCols[wx] {
                        let kxLo = max(0, wx - 4), kxHi = min(ww - 1, wx + 4)
                        var maxGex: Float = -255.0
                        var gCnt = 0
                        for gy in gYLo..<gYHi {
                            let rowOff = gy * imgW
                            for kx in kxLo...kxHi {
                                let gx = wROI.x0 + kx
                                guard gx >= 0 && gx < imgW else { continue }
                                let go = (rowOff + gx) * 3
                                let r = Float(resRGB[go]), g = Float(resRGB[go + 1]), b = Float(resRGB[go + 2])
                                let gex = g - Float(0.5) * (r + b)
                                if gex > maxGex { maxGex = gex }
                                gCnt += 1
                            }
                        }
                        if gCnt >= 4 {
                            topGexLim[wx] = max(Float(0.5), maxGex + Float(2.0))
                        }
                    }
                }
                // Pass 1: Pure BT.709 YCbCr de-scrim (Y / tYEff, Cb / tCbEff, Cr / tCrEff) with ZERO errTop to keep diagonal collars razor-sharp
                for gy in yStartDeScrim..<yEndDeScrim {
                    let wy = gy - wROI.y0
                    let a = pill.rowAlpha[wy]
                    guard a >= 0.01 else { continue }
                    let cIdx = gy - pill.topChromaStartY
                    let defaultY = (gy > pill.topMarginEndY) ? tailTY : (1.0 - a * (1.0 - pill.tY))
                    let defaultCb = (gy > pill.topMarginEndY) ? tailTCb : (1.0 - a * (1.0 - pill.tY))
                    let defaultCr = (gy > pill.topMarginEndY) ? tailTCr : (1.0 - a * (1.0 - pill.tY))
                    let tYEff: Float = (cIdx >= 0 && cIdx < pill.topRowLumaT.count) ? pill.topRowLumaT[cIdx] : defaultY
                    let tCbEff: Float = (cIdx >= 0 && cIdx < pill.topRowCbT.count) ? pill.topRowCbT[cIdx] : defaultCb
                    let tCrEff: Float = (cIdx >= 0 && cIdx < pill.topRowCrT.count) ? pill.topRowCrT[cIdx] : defaultCr
                    let gRow = gy * imgW + wROI.x0
                    for wx in 0..<ww where deScrimCols[wx] {
                        let baseColLimit: Int
                        if hasColEndY {
                            let cL = wx > 0 ? pill.topColEndY[wx - 1] : 0
                            let cR = wx + 1 < ww ? pill.topColEndY[wx + 1] : 0
                            baseColLimit = max(pill.topMarginEndY, pill.topColEndY[wx], cL, cR)
                        } else {
                            baseColLimit = pill.topMarginEndY
                        }
                        if gy > baseColLimit { continue }
                        let go = (gRow + wx) * 3
                        let (y, cb, cr) = rgbToYCbCr(Float(resRGB[go]), Float(resRGB[go + 1]), Float(resRGB[go + 2]))
                        if gy > baseColLimit && y >= 85.0 { continue }
                        let darkBlend = min(Float(1.0), max(Float(0.0), (Float(28.0) - y) / Float(14.0)))
                        let tCbUse = max(Float(0.32), tCbEff + darkBlend * (max(tYEff, tCbEff) - tCbEff))
                        let tCrUse = max(Float(0.32), tCrEff + darkBlend * (max(tYEff, tCrEff) - tCrEff))
                        let yOut = min(Float(255.0), y / tYEff)
                        let cbOut = cb / tCbUse
                        let crOut = cr / tCrUse
                        var (nr, ng, nb) = yCbCrToRGB(yOut, cbOut, crOut)
                        let gex = ng - Float(0.5) * (nr + nb)
                        let gLim = topGexLim[wx]
                        if gex > gLim {
                            let excess = gex - gLim
                            let dCb = Float(0.50) * excess / Float(1.1151)
                            let dCr = Float(0.50) * excess / Float(1.2555)
                            (nr, ng, nb) = yCbCrToRGB(yOut, cbOut + dCb, crOut + dCr)
                        }
                        resRGB[go] = UInt8(min(255, max(0, Int(nr + 0.5))))
                        resRGB[go + 1] = UInt8(min(255, max(0, Int(ng + 0.5))))
                        resRGB[go + 2] = UInt8(min(255, max(0, Int(nb + 0.5))))
                    }
                }

                // Pass 2: Gentle 1-pass 3x3 edge-preserving bilateral denoise (sigmaColor = 4.5) strictly in revealed top margin
                let snapY0 = max(wROI.y0, pROI.y0 - 1)
                let snapH = yEndDeScrim - snapY0
                if snapH > 0 && maxTopEndY > pROI.y0 {
                    var snapRGB = [UInt8](repeating: 0, count: ww * snapH * 3)
                    for gy in snapY0..<yEndDeScrim {
                        let gRow = gy * imgW + wROI.x0
                        let sRow = (gy - snapY0) * ww
                        for wx in 0..<ww {
                            let go = (gRow + wx) * 3
                            let so = (sRow + wx) * 3
                            snapRGB[so] = resRGB[go]
                            snapRGB[so + 1] = resRGB[go + 1]
                            snapRGB[so + 2] = resRGB[go + 2]
                        }
                    }
                    let invTwoSigmaSq: Float = 1.0 / (2.0 * 4.5 * 4.5)
                    for gy in max(wROI.y0, pROI.y0)..<min(wROI.y0 + wh, maxTopEndY) {
                        let sy0 = gy - snapY0
                        let gRow = gy * imgW + wROI.x0
                        for wx in 0..<ww where pill.topRevealCols[wx] {
                            let colEnd = (hasColEndY && pill.topColEndY[wx] > pill.topMarginEndY) ? pill.topColEndY[wx] : pill.topMarginEndY
                            if gy >= colEnd { continue }
                            let so0 = (sy0 * ww + wx) * 3
                            let r0 = Float(snapRGB[so0]), g0 = Float(snapRGB[so0 + 1]), b0 = Float(snapRGB[so0 + 2])
                            let l0 = 0.2126 * r0 + 0.7152 * g0 + 0.0722 * b0
                            guard l0 >= 38.0 else { continue }
                            var sumR: Float = 0, sumG: Float = 0, sumB: Float = 0, wSum: Float = 0
                            for dy in -1...1 {
                                let ny = sy0 + dy
                                guard ny >= 0 && ny < snapH else { continue }
                                let sw: Float = (dy == 0) ? 2.0 : 1.0
                                for dx in -1...1 {
                                    let nx = wx + dx
                                    guard nx >= 0 && nx < ww && deScrimCols[nx] else { continue }
                                    let spatialW = sw * ((dx == 0) ? 2.0 : 1.0)
                                    let nso = (ny * ww + nx) * 3
                                    let nr = Float(snapRGB[nso]), ng = Float(snapRGB[nso + 1]), nb = Float(snapRGB[nso + 2])
                                    let nl = 0.2126 * nr + 0.7152 * ng + 0.0722 * nb
                                    let dl = nl - l0
                                    let wt = spatialW * exp(-(dl * dl) * invTwoSigmaSq)
                                    sumR += nr * wt; sumG += ng * wt; sumB += nb * wt; wSum += wt
                                }
                            }
                            if wSum > 0 {
                                let invW = 1.0 / wSum
                                let go = (gRow + wx) * 3
                                resRGB[go] = UInt8(min(255, max(0, Int((sumR * invW) + 0.5))))
                                resRGB[go + 1] = UInt8(min(255, max(0, Int((sumG * invW) + 0.5))))
                                resRGB[go + 2] = UInt8(min(255, max(0, Int((sumB * invW) + 0.5))))
                            }
                        }
                    }
                }
            }

            // Pass 3: 4-row H.264 Gibbs-ringing top rim bridge at py0-1..py0+2 strictly for topRevealCols (with 2-row fallback)
            let yTop4A = pROI.y0 - 3
            let yTop4B = pROI.y0 - 2
            let yBot4A = pROI.y0 + 3
            let yBot4B = pROI.y0 + 4
            let yTopRef = pROI.y0 - 2
            let yRowA = pROI.y0 - 1
            let yRowB = pROI.y0
            let yBotRef = pROI.y0 + 1
            let can4Row = (yTop4A >= 0 && yBot4B < imgH && yBot4B < pill.topMarginEndY)
            let can2Row = (yTopRef >= 0 && yBotRef < imgH && yBotRef < pill.topMarginEndY)
            if can2Row {
                let bridgeFracs: [Float] = [0.2, 0.4, 0.6, 0.8]
                for wx in 0..<ww where pill.topRevealCols[wx] {
                    let gx = wROI.x0 + wx
                    var bridged4 = false
                    if can4Row {
                        let goT0 = (yTop4A * imgW + gx) * 3
                        let goT1 = (yTop4B * imgW + gx) * 3
                        let goB0 = (yBot4A * imgW + gx) * 3
                        let goB1 = (yBot4B * imgW + gx) * 3
                        let rT = 0.5 * (Float(resRGB[goT0]) + Float(resRGB[goT1]))
                        let gT = 0.5 * (Float(resRGB[goT0 + 1]) + Float(resRGB[goT1 + 1]))
                        let bT = 0.5 * (Float(resRGB[goT0 + 2]) + Float(resRGB[goT1 + 2]))
                        let rB = 0.5 * (Float(resRGB[goB0]) + Float(resRGB[goB1]))
                        let gB = 0.5 * (Float(resRGB[goB0 + 1]) + Float(resRGB[goB1 + 1]))
                        let bB = 0.5 * (Float(resRGB[goB0 + 2]) + Float(resRGB[goB1 + 2]))
                        let lT = 0.2126 * rT + 0.7152 * gT + 0.0722 * bT
                        let lB = 0.2126 * rB + 0.7152 * gB + 0.0722 * bB
                        if abs(lT - lB) < 36.0 {
                            for (idx, f) in bridgeFracs.enumerated() {
                                let yDst = yRowA + idx
                                let go = (yDst * imgW + gx) * 3
                                let inv = 1.0 - f
                                resRGB[go] = UInt8(min(255, max(0, Int((inv * rT + f * rB) + 0.5))))
                                resRGB[go + 1] = UInt8(min(255, max(0, Int((inv * gT + f * gB) + 0.5))))
                                resRGB[go + 2] = UInt8(min(255, max(0, Int((inv * bT + f * bB) + 0.5))))
                            }
                            bridged4 = true
                        }
                    }
                    if !bridged4 {
                        let goT = (yTopRef * imgW + gx) * 3
                        let goB = (yBotRef * imgW + gx) * 3
                        let rT = Float(resRGB[goT]), gT = Float(resRGB[goT + 1]), bT = Float(resRGB[goT + 2])
                        let rB = Float(resRGB[goB]), gB = Float(resRGB[goB + 1]), bB = Float(resRGB[goB + 2])
                        let lT = 0.2126 * rT + 0.7152 * gT + 0.0722 * bT
                        let lB = 0.2126 * rB + 0.7152 * gB + 0.0722 * bB
                        guard abs(lT - lB) < 28.0 else { continue }
                        let goA = (yRowA * imgW + gx) * 3
                        let goRowB = (yRowB * imgW + gx) * 3
                        resRGB[goA] = UInt8(min(255, max(0, Int(((2.0 * rT + rB) / 3.0) + 0.5))))
                        resRGB[goA + 1] = UInt8(min(255, max(0, Int(((2.0 * gT + gB) / 3.0) + 0.5))))
                        resRGB[goA + 2] = UInt8(min(255, max(0, Int(((2.0 * bT + bB) / 3.0) + 0.5))))
                        resRGB[goRowB] = UInt8(min(255, max(0, Int(((rT + 2.0 * rB) / 3.0) + 0.5))))
                        resRGB[goRowB + 1] = UInt8(min(255, max(0, Int(((gT + 2.0 * gB) / 3.0) + 0.5))))
                        resRGB[goRowB + 2] = UInt8(min(255, max(0, Int(((bT + 2.0 * bB) / 3.0) + 0.5))))
                    }
                }
            }
        }

        if hasBot {
            var botDeScrimCols = [Bool](repeating: false, count: ww)
            for wx in 0..<ww {
                botDeScrimCols[wx] = pill.botRevealCols[wx]
                    || (wx > 0 && pill.botRevealCols[wx - 1])
                    || (wx + 1 < ww && pill.botRevealCols[wx + 1])
            }

            let yStartBot = max(wROI.y0, pill.botMarginStartY - 1)
            let yEndBot = min(wROI.y0 + wh, pROI.y1 + 2)
            if yEndBot > yStartBot {
                var botGexLim = [Float](repeating: 999.0, count: ww)
                let gbYLo = min(imgH, pROI.y1 + 2), gbYHi = min(imgH, pROI.y1 + 6)
                if gbYHi > gbYLo {
                    for wx in 0..<ww where botDeScrimCols[wx] {
                        let kxLo = max(0, wx - 4), kxHi = min(ww - 1, wx + 4)
                        var maxGex: Float = -255.0
                        var gCnt = 0
                        for gy in gbYLo..<gbYHi {
                            let rowOff = gy * imgW
                            for kx in kxLo...kxHi {
                                let gx = wROI.x0 + kx
                                guard gx >= 0 && gx < imgW else { continue }
                                let go = (rowOff + gx) * 3
                                let r = Float(resRGB[go]), g = Float(resRGB[go + 1]), b = Float(resRGB[go + 2])
                                let gex = g - Float(0.5) * (r + b)
                                if gex > maxGex { maxGex = gex }
                                gCnt += 1
                            }
                        }
                        if gCnt >= 4 {
                            botGexLim[wx] = max(Float(0.5), maxGex + Float(2.0))
                        }
                    }
                }
                // Pass 1B: Pure BT.709 YCbCr de-scrim for bottom margin (Y / tYEff, Cb / tCbEff, Cr / tCrEff)
                for gy in yStartBot..<yEndBot {
                    let wy = gy - wROI.y0
                    let a = pill.rowAlpha[wy]
                    guard a >= 0.01 else { continue }
                    let bIdx = gy - pill.botRowStartY
                    let tYEff: Float = (bIdx >= 0 && bIdx < pill.botRowLumaT.count) ? pill.botRowLumaT[bIdx] : (1.0 - a * (1.0 - pill.tY))
                    let tCbEff: Float = (bIdx >= 0 && bIdx < pill.botRowCbT.count) ? pill.botRowCbT[bIdx] : tYEff
                    let tCrEff: Float = (bIdx >= 0 && bIdx < pill.botRowCrT.count) ? pill.botRowCrT[bIdx] : tYEff
                    let gRow = gy * imgW + wROI.x0
                    for wx in 0..<ww where botDeScrimCols[wx] {
                        let go = (gRow + wx) * 3
                        let (y, cb, cr) = rgbToYCbCr(Float(resRGB[go]), Float(resRGB[go + 1]), Float(resRGB[go + 2]))
                        if gy < pill.botMarginStartY && y >= 85.0 { continue }
                        let darkBlend = min(Float(1.0), max(Float(0.0), (Float(28.0) - y) / Float(14.0)))
                        let tCbUse = max(Float(0.32), tCbEff + darkBlend * (max(tYEff, tCbEff) - tCbEff))
                        let tCrUse = max(Float(0.32), tCrEff + darkBlend * (max(tYEff, tCrEff) - tCrEff))
                        let yOut = min(Float(255.0), y / tYEff)
                        let cbOut = cb / tCbUse
                        let crOut = cr / tCrUse
                        var (nr, ng, nb) = yCbCrToRGB(yOut, cbOut, crOut)
                        let gex = ng - Float(0.5) * (nr + nb)
                        let gLim = botGexLim[wx]
                        if gex > gLim {
                            let excess = gex - gLim
                            let dCb = Float(0.50) * excess / Float(1.1151)
                            let dCr = Float(0.50) * excess / Float(1.2555)
                            (nr, ng, nb) = yCbCrToRGB(yOut, cbOut + dCb, crOut + dCr)
                        }
                        resRGB[go] = UInt8(min(255, max(0, Int(nr + 0.5))))
                        resRGB[go + 1] = UInt8(min(255, max(0, Int(ng + 0.5))))
                        resRGB[go + 2] = UInt8(min(255, max(0, Int(nb + 0.5))))
                    }
                }

                // Pass 2B: Gentle 1-pass 3x3 edge-preserving bilateral denoise (sigmaColor = 4.5) in revealed bottom margin
                let snapY0B = max(wROI.y0, pill.botMarginStartY - 1)
                let snapY1B = min(wROI.y0 + wh, pROI.y1 + 1)
                let snapHB = snapY1B - snapY0B
                if snapHB > 0 && pROI.y1 > pill.botMarginStartY {
                    var snapRGB = [UInt8](repeating: 0, count: ww * snapHB * 3)
                    for gy in snapY0B..<snapY1B {
                        let gRow = gy * imgW + wROI.x0
                        let sRow = (gy - snapY0B) * ww
                        for wx in 0..<ww {
                            let go = (gRow + wx) * 3
                            let so = (sRow + wx) * 3
                            snapRGB[so] = resRGB[go]
                            snapRGB[so + 1] = resRGB[go + 1]
                            snapRGB[so + 2] = resRGB[go + 2]
                        }
                    }
                    let invTwoSigmaSq: Float = 1.0 / (2.0 * 4.5 * 4.5)
                    for gy in max(wROI.y0, pill.botMarginStartY)..<min(wROI.y0 + wh, pROI.y1) {
                        let sy0 = gy - snapY0B
                        let gRow = gy * imgW + wROI.x0
                        for wx in 0..<ww where pill.botRevealCols[wx] {
                            let so0 = (sy0 * ww + wx) * 3
                            let r0 = Float(snapRGB[so0]), g0 = Float(snapRGB[so0 + 1]), b0 = Float(snapRGB[so0 + 2])
                            let l0 = 0.2126 * r0 + 0.7152 * g0 + 0.0722 * b0
                            guard l0 >= 38.0 else { continue }
                            var sumR: Float = 0, sumG: Float = 0, sumB: Float = 0, wSum: Float = 0
                            for dy in -1...1 {
                                let ny = sy0 + dy
                                guard ny >= 0 && ny < snapHB else { continue }
                                let sw: Float = (dy == 0) ? 2.0 : 1.0
                                for dx in -1...1 {
                                    let nx = wx + dx
                                    guard nx >= 0 && nx < ww && botDeScrimCols[nx] else { continue }
                                    let spatialW = sw * ((dx == 0) ? 2.0 : 1.0)
                                    let nso = (ny * ww + nx) * 3
                                    let nr = Float(snapRGB[nso]), ng = Float(snapRGB[nso + 1]), nb = Float(snapRGB[nso + 2])
                                    let nl = 0.2126 * nr + 0.7152 * ng + 0.0722 * nb
                                    let dl = nl - l0
                                    let wt = spatialW * exp(-(dl * dl) * invTwoSigmaSq)
                                    sumR += nr * wt; sumG += ng * wt; sumB += nb * wt; wSum += wt
                                }
                            }
                            if wSum > 0 {
                                let invW = 1.0 / wSum
                                let go = (gRow + wx) * 3
                                resRGB[go] = UInt8(min(255, max(0, Int((sumR * invW) + 0.5))))
                                resRGB[go + 1] = UInt8(min(255, max(0, Int((sumG * invW) + 0.5))))
                                resRGB[go + 2] = UInt8(min(255, max(0, Int((sumB * invW) + 0.5))))
                            }
                        }
                    }
                }
            }

            // Pass 3B: 4-row H.264 Gibbs-ringing bottom rim bridge at py1-2..py1+1 strictly for botRevealCols (with 2-row fallback)
            let yBotTop4A = pROI.y1 - 4
            let yBotTop4B = pROI.y1 - 3
            let yBotBot4A = pROI.y1 + 2
            let yBotBot4B = pROI.y1 + 3
            let yBotTopRef2 = pROI.y1 - 2
            let yBotRowA = pROI.y1 - 1
            let yBotRowB = pROI.y1
            let yBotBotRef2 = pROI.y1 + 1
            let can4RowB = (yBotTop4A >= 0 && yBotTop4A >= pill.botMarginStartY && yBotBot4B < imgH)
            let can2RowB = (yBotTopRef2 >= 0 && yBotTopRef2 >= pill.botMarginStartY && yBotBotRef2 < imgH)
            if can2RowB {
                let bridgeFracs: [Float] = [0.2, 0.4, 0.6, 0.8]
                for wx in 0..<ww where pill.botRevealCols[wx] {
                    let gx = wROI.x0 + wx
                    var bridged4 = false
                    if can4RowB {
                        let goT0 = (yBotTop4A * imgW + gx) * 3
                        let goT1 = (yBotTop4B * imgW + gx) * 3
                        let goB0 = (yBotBot4A * imgW + gx) * 3
                        let goB1 = (yBotBot4B * imgW + gx) * 3
                        let rT = 0.5 * (Float(resRGB[goT0]) + Float(resRGB[goT1]))
                        let gT = 0.5 * (Float(resRGB[goT0 + 1]) + Float(resRGB[goT1 + 1]))
                        let bT = 0.5 * (Float(resRGB[goT0 + 2]) + Float(resRGB[goT1 + 2]))
                        let rB = 0.5 * (Float(resRGB[goB0]) + Float(resRGB[goB1]))
                        let gB = 0.5 * (Float(resRGB[goB0 + 1]) + Float(resRGB[goB1 + 1]))
                        let bB = 0.5 * (Float(resRGB[goB0 + 2]) + Float(resRGB[goB1 + 2]))
                        let lT = 0.2126 * rT + 0.7152 * gT + 0.0722 * bT
                        let lB = 0.2126 * rB + 0.7152 * gB + 0.0722 * bB
                        if abs(lT - lB) < 36.0 {
                            for (idx, f) in bridgeFracs.enumerated() {
                                let yDst = yBotTopRef2 + idx
                                let go = (yDst * imgW + gx) * 3
                                let inv = 1.0 - f
                                resRGB[go] = UInt8(min(255, max(0, Int((inv * rT + f * rB) + 0.5))))
                                resRGB[go + 1] = UInt8(min(255, max(0, Int((inv * gT + f * gB) + 0.5))))
                                resRGB[go + 2] = UInt8(min(255, max(0, Int((inv * bT + f * bB) + 0.5))))
                            }
                            bridged4 = true
                        }
                    }
                    if !bridged4 {
                        let goT = (yBotTopRef2 * imgW + gx) * 3
                        let goB = (yBotBotRef2 * imgW + gx) * 3
                        let rT = Float(resRGB[goT]), gT = Float(resRGB[goT + 1]), bT = Float(resRGB[goT + 2])
                        let rB = Float(resRGB[goB]), gB = Float(resRGB[goB + 1]), bB = Float(resRGB[goB + 2])
                        let lT = 0.2126 * rT + 0.7152 * gT + 0.0722 * bT
                        let lB = 0.2126 * rB + 0.7152 * gB + 0.0722 * bB
                        guard abs(lT - lB) < 28.0 else { continue }
                        let goA = (yBotRowA * imgW + gx) * 3
                        let goRowB = (yBotRowB * imgW + gx) * 3
                        resRGB[goA] = UInt8(min(255, max(0, Int(((2.0 * rT + rB) / 3.0) + 0.5))))
                        resRGB[goA + 1] = UInt8(min(255, max(0, Int(((2.0 * gT + gB) / 3.0) + 0.5))))
                        resRGB[goA + 2] = UInt8(min(255, max(0, Int(((2.0 * bT + bB) / 3.0) + 0.5))))
                        resRGB[goRowB] = UInt8(min(255, max(0, Int(((rT + 2.0 * rB) / 3.0) + 0.5))))
                        resRGB[goRowB + 1] = UInt8(min(255, max(0, Int(((gT + 2.0 * gB) / 3.0) + 0.5))))
                        resRGB[goRowB + 2] = UInt8(min(255, max(0, Int(((bT + 2.0 * bB) / 3.0) + 0.5))))
                    }
                }
            }
        }
    }

    /// Smooths fitted pill transmission factors across adjacent frames of the same shot
    /// to prevent subtle frame-to-frame luminance/chroma pumping during full-pill de-scrimming.
    static func smoothPillTransmission(
        _ pill: BottomYCbCrPill,
        prevTY: inout Float?,
        prevTC: inout Float?
    ) -> BottomYCbCrPill {
        var out = pill
        let origTY = out.tY
        let origTC = out.tC
        if let pY = prevTY, abs(origTY - pY) <= 0.12 {
            let smoothedY = 0.7 * pY + 0.3 * origTY
            let deltaY = smoothedY - origTY
            out.tY = smoothedY
            if !out.topRowLumaT.isEmpty {
                out.topRowLumaT = out.topRowLumaT.map { val in
                    val < 0.995 ? min(Float(0.99), max(Float(0.25), val + deltaY * Float(0.6))) : val
                }
            }
            if !out.botRowLumaT.isEmpty {
                out.botRowLumaT = out.botRowLumaT.map { val in
                    val < 0.995 ? min(Float(0.99), max(Float(0.25), val + deltaY * Float(0.6))) : val
                }
            }
        }
        prevTY = out.tY

        if let pC = prevTC, abs(origTC - pC) <= 0.12 {
            let smoothedC = 0.7 * pC + 0.3 * origTC
            let deltaC = smoothedC - origTC
            out.tC = smoothedC
            if !out.topRowCbT.isEmpty {
                out.topRowCbT = out.topRowCbT.map { val in
                    val < 0.995 ? min(Float(1.0), max(Float(0.32), val + deltaC * Float(0.6))) : val
                }
            }
            if !out.topRowCrT.isEmpty {
                out.topRowCrT = out.topRowCrT.map { val in
                    val < 0.995 ? min(Float(1.0), max(Float(0.32), val + deltaC * Float(0.6))) : val
                }
            }
            if !out.botRowCbT.isEmpty {
                out.botRowCbT = out.botRowCbT.map { val in
                    val < 0.995 ? min(Float(1.0), max(Float(0.32), val + deltaC * Float(0.6))) : val
                }
            }
            if !out.botRowCrT.isEmpty {
                out.botRowCrT = out.botRowCrT.map { val in
                    val < 0.995 ? min(Float(1.0), max(Float(0.32), val + deltaC * Float(0.6))) : val
                }
            }
        }
        prevTC = out.tC
        return out
    }

    /// Reverses semi-transparent dark subtitle backing pills across ALL pixels of `pill.pillROI`
    /// using BT.709 YCbCr inversion, edge-preserving bilateral denoise, and 4-side H.264 Gibbs rim bridging.
    static func applyFullPillYCbCrDeScrim(
        resRGB: inout [UInt8],
        imgW: Int,
        imgH: Int,
        pill: BottomYCbCrPill,
        strokeMaskLocal: [Bool]? = nil
    ) {
        let wROI = pill.workROI
        let pROI = pill.pillROI
        let ww = wROI.w, wh = wROI.h
        guard pill.tY >= 0.25 && pill.tY <= 0.88,
              ww > 0 && wh > 0,
              !pROI.isEmpty,
              resRGB.count == imgW * imgH * 3 else {
            return
        }

        let hasStrokeMask = (strokeMaskLocal?.count == ww * wh)
        @inline(__always)
        func isStrokeGlobal(_ gx: Int, _ gy: Int) -> Bool {
            guard hasStrokeMask, let mask = strokeMaskLocal else { return false }
            let wx = gx - wROI.x0, wy = gy - wROI.y0
            guard wx >= 0 && wx < ww && wy >= 0 && wy < wh else { return false }
            return mask[wy * ww + wx]
        }

        // Pass 0: Repair H.264 4:2:0 chroma bleed just above py0 and below py1 (preserving full-res Y)
        let xBleedLo = max(0, pROI.x0), xBleedHi = min(imgW, pROI.x1)
        if (!pill.topRowCbT.isEmpty || !pill.topRowCrT.isEmpty) && pROI.y0 - 1 > pill.topChromaStartY {
            for gy in max(0, pill.topChromaStartY)..<min(imgH, pROI.y0 - 1) {
                let cIdx = gy - pill.topChromaStartY
                let tCb = (cIdx >= 0 && cIdx < pill.topRowCbT.count) ? max(Float(0.32), pill.topRowCbT[cIdx]) : Float(1.0)
                let tCr = (cIdx >= 0 && cIdx < pill.topRowCrT.count) ? max(Float(0.32), pill.topRowCrT[cIdx]) : Float(1.0)
                guard tCb < 0.995 || tCr < 0.995 else { continue }
                let gRow = gy * imgW
                for gx in xBleedLo..<xBleedHi where !isStrokeGlobal(gx, gy) {
                    let go = (gRow + gx) * 3
                    let (y, cb, cr) = rgbToYCbCr(Float(resRGB[go]), Float(resRGB[go + 1]), Float(resRGB[go + 2]))
                    let dCb = min(Float(18.0), max(Float(-18.0), cb / tCb - cb))
                    let dCr = min(Float(18.0), max(Float(-18.0), cr / tCr - cr))
                    let (nr, ng, nb) = yCbCrToRGB(y, cb + dCb, cr + dCr)
                    resRGB[go] = UInt8(min(255, max(0, Int(nr + 0.5))))
                    resRGB[go + 1] = UInt8(min(255, max(0, Int(ng + 0.5))))
                    resRGB[go + 2] = UInt8(min(255, max(0, Int(nb + 0.5))))
                }
            }
        }
        if (!pill.botRowCbT.isEmpty || !pill.botRowCrT.isEmpty) && pROI.y1 + 1 < imgH {
            let botBleedEnd = min(imgH, pill.botRowStartY + min(pill.botRowCbT.count, pill.botRowCrT.count))
            if botBleedEnd > pROI.y1 + 1 {
                for gy in (pROI.y1 + 1)..<botBleedEnd {
                    let cIdx = gy - pill.botRowStartY
                    let tCb = (cIdx >= 0 && cIdx < pill.botRowCbT.count) ? max(Float(0.32), pill.botRowCbT[cIdx]) : Float(1.0)
                    let tCr = (cIdx >= 0 && cIdx < pill.botRowCrT.count) ? max(Float(0.32), pill.botRowCrT[cIdx]) : Float(1.0)
                    guard tCb < 0.995 || tCr < 0.995 else { continue }
                    let gRow = gy * imgW
                    for gx in xBleedLo..<xBleedHi where !isStrokeGlobal(gx, gy) {
                        let go = (gRow + gx) * 3
                        let (y, cb, cr) = rgbToYCbCr(Float(resRGB[go]), Float(resRGB[go + 1]), Float(resRGB[go + 2]))
                        let dCb = min(Float(18.0), max(Float(-18.0), cb / tCb - cb))
                        let dCr = min(Float(18.0), max(Float(-18.0), cr / tCr - cr))
                        let (nr, ng, nb) = yCbCrToRGB(y, cb + dCb, cr + dCr)
                        resRGB[go] = UInt8(min(255, max(0, Int(nr + 0.5))))
                        resRGB[go + 1] = UInt8(min(255, max(0, Int(ng + 0.5))))
                        resRGB[go + 2] = UInt8(min(255, max(0, Int(nb + 0.5))))
                    }
                }
            }
        }

        // Pass 1: Full-pill sub-pixel YCbCr inversion across every pixel inside pillROI (+/-2px AA apron)
        let gxLo = max(0, max(wROI.x0, pROI.x0 - 2))
        let gxHi = min(imgW, min(wROI.x1, pROI.x1 + 2))
        let gyLo = max(0, max(wROI.y0, pROI.y0 - 2))
        let gyHi = min(imgH, min(wROI.y1, pROI.y1 + 2))
        guard gxHi > gxLo && gyHi > gyLo else { return }

        let cornerR = min(max(2, pill.cornerRadius), max(2, min(pROI.w, pROI.h) / 2))
        for gy in gyLo..<gyHi {
            let wy = gy - wROI.y0
            let rA = (wy >= 0 && wy < pill.rowAlpha.count) ? pill.rowAlpha[wy] : Float(1.0)
            let inCornerY = (gy < pROI.y0 + cornerR || gy >= pROI.y1 - cornerR)
            let cTopIdx = gy - pill.topChromaStartY
            let hasTopRow = (gy <= pill.topMarginEndY && cTopIdx >= 0 && cTopIdx < pill.topRowLumaT.count)
            let cBotIdx = gy - pill.botRowStartY
            let hasBotRow = (gy >= pill.botRowStartY && cBotIdx >= 0 && cBotIdx < pill.botRowLumaT.count)
            let gRow = gy * imgW

            for gx in gxLo..<gxHi {
                let wx = gx - wROI.x0
                let cA = (wx >= 0 && wx < pill.colAlpha.count) ? pill.colAlpha[wx] : Float(1.0)
                var a = rA * cA
                if inCornerY && (gx < pROI.x0 + cornerR || gx >= pROI.x1 - cornerR) {
                    let sd = signedDistToRoundedRect(x: gx, y: gy, roi: pROI, radius: cornerR)
                    a = min(a, min(Float(1.0), max(Float(0.0), Float(0.5) - sd)))
                }
                guard a >= 0.01 else { continue }

                var tYEff = 1.0 - a * (1.0 - pill.tY)
                var tCbEff = 1.0 - a * (1.0 - pill.tC)
                var tCrEff = 1.0 - a * (1.0 - pill.tC)

                if a >= 0.96 || (cA >= 0.95 && !inCornerY) {
                    if hasTopRow {
                        let rY = min(Float(1.0), max(Float(0.25), pill.topRowLumaT[cTopIdx]))
                        let rCb = (cTopIdx < pill.topRowCbT.count) ? min(Float(1.0), max(Float(0.32), pill.topRowCbT[cTopIdx])) : rY
                        let rCr = (cTopIdx < pill.topRowCrT.count) ? min(Float(1.0), max(Float(0.32), pill.topRowCrT[cTopIdx])) : rY
                        tYEff = 1.0 - cA * (1.0 - rY)
                        tCbEff = 1.0 - cA * (1.0 - rCb)
                        tCrEff = 1.0 - cA * (1.0 - rCr)
                    } else if hasBotRow {
                        let rY = min(Float(1.0), max(Float(0.25), pill.botRowLumaT[cBotIdx]))
                        let rCb = (cBotIdx < pill.botRowCbT.count) ? min(Float(1.0), max(Float(0.32), pill.botRowCbT[cBotIdx])) : rY
                        let rCr = (cBotIdx < pill.botRowCrT.count) ? min(Float(1.0), max(Float(0.32), pill.botRowCrT[cBotIdx])) : rY
                        tYEff = 1.0 - cA * (1.0 - rY)
                        tCbEff = 1.0 - cA * (1.0 - rCb)
                        tCrEff = 1.0 - cA * (1.0 - rCr)
                    }
                }

                let go = (gRow + gx) * 3
                let (y, cb, cr) = rgbToYCbCr(Float(resRGB[go]), Float(resRGB[go + 1]), Float(resRGB[go + 2]))
                let yOut = min(Float(255.0), y / max(Float(0.25), tYEff))
                let chromaWeight = min(Float(1.0), max(Float(0.0), (y - 6.0) / 14.0))
                let cbTarget = cb / max(Float(0.32), tCbEff)
                let crTarget = cr / max(Float(0.32), tCrEff)
                let cbOut = cb + chromaWeight * (cbTarget - cb)
                let crOut = cr + chromaWeight * (crTarget - cr)
                let (nr, ng, nb) = yCbCrToRGB(yOut, cbOut, crOut)
                resRGB[go] = UInt8(min(255, max(0, Int(nr + 0.5))))
                resRGB[go + 1] = UInt8(min(255, max(0, Int(ng + 0.5))))
                resRGB[go + 2] = UInt8(min(255, max(0, Int(nb + 0.5))))
            }
        }

        // Pass 2: 1-pass 3x3 edge-preserving bilateral denoise inside non-stroke pill interior
        let snapW = gxHi - gxLo
        let snapH = gyHi - gyLo
        var snapRGB = [UInt8](repeating: 0, count: snapW * snapH * 3)
        for gy in gyLo..<gyHi {
            let gRow = gy * imgW + gxLo
            let sRow = (gy - gyLo) * snapW
            for sx in 0..<snapW {
                let go = (gRow + sx) * 3
                let so = (sRow + sx) * 3
                snapRGB[so] = resRGB[go]
                snapRGB[so + 1] = resRGB[go + 1]
                snapRGB[so + 2] = resRGB[go + 2]
            }
        }
        let sigmaC: Float = (pill.tY < 0.65) ? 5.5 : 4.2
        let invTwoSigmaSq: Float = 1.0 / (2.0 * sigmaC * sigmaC)
        for gy in max(gyLo, pROI.y0)..<min(gyHi, pROI.y1) {
            let sy0 = gy - gyLo
            let gRow = gy * imgW
            for gx in max(gxLo, pROI.x0)..<min(gxHi, pROI.x1) {
                if isStrokeGlobal(gx, gy) { continue }
                let sd = signedDistToRoundedRect(x: gx, y: gy, roi: pROI, radius: cornerR)
                guard sd <= -0.5 else { continue }
                let sx0 = gx - gxLo
                let so0 = (sy0 * snapW + sx0) * 3
                let r0 = Float(snapRGB[so0]), g0 = Float(snapRGB[so0 + 1]), b0 = Float(snapRGB[so0 + 2])
                let l0 = 0.2126 * r0 + 0.7152 * g0 + 0.0722 * b0
                guard l0 >= 28.0 else { continue }

                var sumR: Float = 0, sumG: Float = 0, sumB: Float = 0, wSum: Float = 0
                for dy in -1...1 {
                    let ny = sy0 + dy
                    guard ny >= 0 && ny < snapH else { continue }
                    let wY: Float = (dy == 0) ? 2.0 : 1.0
                    let gny = gy + dy
                    for dx in -1...1 {
                        let nx = sx0 + dx
                        guard nx >= 0 && nx < snapW else { continue }
                        let gnx = gx + dx
                        if isStrokeGlobal(gnx, gny) { continue }
                        let spatialW = wY * ((dx == 0) ? 2.0 : 1.0)
                        let nso = (ny * snapW + nx) * 3
                        let nr = Float(snapRGB[nso]), ng = Float(snapRGB[nso + 1]), nb = Float(snapRGB[nso + 2])
                        let nl = 0.2126 * nr + 0.7152 * ng + 0.0722 * nb
                        let dl = nl - l0
                        let wt = spatialW * exp(-(dl * dl) * invTwoSigmaSq)
                        sumR += nr * wt; sumG += ng * wt; sumB += nb * wt; wSum += wt
                    }
                }
                if wSum > 0 {
                    let invW = 1.0 / wSum
                    let go = (gRow + gx) * 3
                    resRGB[go] = UInt8(min(255, max(0, Int((sumR * invW) + 0.5))))
                    resRGB[go + 1] = UInt8(min(255, max(0, Int((sumG * invW) + 0.5))))
                    resRGB[go + 2] = UInt8(min(255, max(0, Int((sumB * invW) + 0.5))))
                }
            }
        }

        // Pass 3: 4-side H.264 Gibbs-ringing rim bridge across non-stroke pill perimeter
        let hBridgeX0 = max(0, pROI.x0 + min(4, cornerR / 2))
        let hBridgeX1 = min(imgW, pROI.x1 - min(4, cornerR / 2))
        if hBridgeX1 > hBridgeX0 {
            if pROI.y0 >= 2 && pROI.y0 + 1 < imgH {
                let yT = pROI.y0 - 2, yA = pROI.y0 - 1, yB = pROI.y0, yInner = pROI.y0 + 1
                for gx in hBridgeX0..<hBridgeX1 {
                    guard !isStrokeGlobal(gx, yT), !isStrokeGlobal(gx, yA),
                          !isStrokeGlobal(gx, yB), !isStrokeGlobal(gx, yInner) else { continue }
                    let oT = (yT * imgW + gx) * 3, oI = (yInner * imgW + gx) * 3
                    let rT = Float(resRGB[oT]), gT = Float(resRGB[oT + 1]), bT = Float(resRGB[oT + 2])
                    let rI = Float(resRGB[oI]), gI = Float(resRGB[oI + 1]), bI = Float(resRGB[oI + 2])
                    let lT = 0.2126 * rT + 0.7152 * gT + 0.0722 * bT
                    let lI = 0.2126 * rI + 0.7152 * gI + 0.0722 * bI
                    guard abs(lT - lI) < 32.0 else { continue }
                    let oA = (yA * imgW + gx) * 3, oB = (yB * imgW + gx) * 3
                    resRGB[oA] = UInt8(min(255, max(0, Int(((2.0 * rT + rI) / 3.0) + 0.5))))
                    resRGB[oA + 1] = UInt8(min(255, max(0, Int(((2.0 * gT + gI) / 3.0) + 0.5))))
                    resRGB[oA + 2] = UInt8(min(255, max(0, Int(((2.0 * bT + bI) / 3.0) + 0.5))))
                    resRGB[oB] = UInt8(min(255, max(0, Int(((rT + 2.0 * rI) / 3.0) + 0.5))))
                    resRGB[oB + 1] = UInt8(min(255, max(0, Int(((gT + 2.0 * gI) / 3.0) + 0.5))))
                    resRGB[oB + 2] = UInt8(min(255, max(0, Int(((bT + 2.0 * bI) / 3.0) + 0.5))))
                }
            }
            if pROI.y1 >= 2 && pROI.y1 + 1 < imgH {
                let yI = pROI.y1 - 2, yA = pROI.y1 - 1, yB = pROI.y1, yOut = pROI.y1 + 1
                for gx in hBridgeX0..<hBridgeX1 {
                    guard !isStrokeGlobal(gx, yI), !isStrokeGlobal(gx, yA),
                          !isStrokeGlobal(gx, yB), !isStrokeGlobal(gx, yOut) else { continue }
                    let oI = (yI * imgW + gx) * 3, oOut = (yOut * imgW + gx) * 3
                    let rI = Float(resRGB[oI]), gI = Float(resRGB[oI + 1]), bI = Float(resRGB[oI + 2])
                    let rOut = Float(resRGB[oOut]), gOut = Float(resRGB[oOut + 1]), bOut = Float(resRGB[oOut + 2])
                    let lI = 0.2126 * rI + 0.7152 * gI + 0.0722 * bI
                    let lOut = 0.2126 * rOut + 0.7152 * gOut + 0.0722 * bOut
                    guard abs(lI - lOut) < 32.0 else { continue }
                    let oA = (yA * imgW + gx) * 3, oB = (yB * imgW + gx) * 3
                    resRGB[oA] = UInt8(min(255, max(0, Int(((2.0 * rI + rOut) / 3.0) + 0.5))))
                    resRGB[oA + 1] = UInt8(min(255, max(0, Int(((2.0 * gI + gOut) / 3.0) + 0.5))))
                    resRGB[oA + 2] = UInt8(min(255, max(0, Int(((2.0 * bI + bOut) / 3.0) + 0.5))))
                    resRGB[oB] = UInt8(min(255, max(0, Int(((rI + 2.0 * rOut) / 3.0) + 0.5))))
                    resRGB[oB + 1] = UInt8(min(255, max(0, Int(((gI + 2.0 * gOut) / 3.0) + 0.5))))
                    resRGB[oB + 2] = UInt8(min(255, max(0, Int(((bI + 2.0 * bOut) / 3.0) + 0.5))))
                }
            }
        }
        let vBridgeY0 = max(0, pROI.y0 + min(4, cornerR / 2))
        let vBridgeY1 = min(imgH, pROI.y1 - min(4, cornerR / 2))
        if vBridgeY1 > vBridgeY0 {
            if pROI.x0 >= 2 && pROI.x0 + 1 < imgW {
                let xL = pROI.x0 - 2, xA = pROI.x0 - 1, xB = pROI.x0, xI = pROI.x0 + 1
                for gy in vBridgeY0..<vBridgeY1 {
                    guard !isStrokeGlobal(xL, gy), !isStrokeGlobal(xA, gy),
                          !isStrokeGlobal(xB, gy), !isStrokeGlobal(xI, gy) else { continue }
                    let row = gy * imgW
                    let oL = (row + xL) * 3, oI = (row + xI) * 3
                    let rL = Float(resRGB[oL]), gL = Float(resRGB[oL + 1]), bL = Float(resRGB[oL + 2])
                    let rI = Float(resRGB[oI]), gI = Float(resRGB[oI + 1]), bI = Float(resRGB[oI + 2])
                    let lL = 0.2126 * rL + 0.7152 * gL + 0.0722 * bL
                    let lI = 0.2126 * rI + 0.7152 * gI + 0.0722 * bI
                    guard abs(lL - lI) < 32.0 else { continue }
                    let oA = (row + xA) * 3, oB = (row + xB) * 3
                    resRGB[oA] = UInt8(min(255, max(0, Int(((2.0 * rL + rI) / 3.0) + 0.5))))
                    resRGB[oA + 1] = UInt8(min(255, max(0, Int(((2.0 * gL + gI) / 3.0) + 0.5))))
                    resRGB[oA + 2] = UInt8(min(255, max(0, Int(((2.0 * bL + bI) / 3.0) + 0.5))))
                    resRGB[oB] = UInt8(min(255, max(0, Int(((rL + 2.0 * rI) / 3.0) + 0.5))))
                    resRGB[oB + 1] = UInt8(min(255, max(0, Int(((gL + 2.0 * gI) / 3.0) + 0.5))))
                    resRGB[oB + 2] = UInt8(min(255, max(0, Int(((bL + 2.0 * bI) / 3.0) + 0.5))))
                }
            }
            if pROI.x1 >= 2 && pROI.x1 + 1 < imgW {
                let xI = pROI.x1 - 2, xA = pROI.x1 - 1, xB = pROI.x1, xR = pROI.x1 + 1
                for gy in vBridgeY0..<vBridgeY1 {
                    guard !isStrokeGlobal(xI, gy), !isStrokeGlobal(xA, gy),
                          !isStrokeGlobal(xB, gy), !isStrokeGlobal(xR, gy) else { continue }
                    let row = gy * imgW
                    let oI = (row + xI) * 3, oR = (row + xR) * 3
                    let rI = Float(resRGB[oI]), gI = Float(resRGB[oI + 1]), bI = Float(resRGB[oI + 2])
                    let rR = Float(resRGB[oR]), gR = Float(resRGB[oR + 1]), bR = Float(resRGB[oR + 2])
                    let lI = 0.2126 * rI + 0.7152 * gI + 0.0722 * bI
                    let lR = 0.2126 * rR + 0.7152 * gR + 0.0722 * bR
                    guard abs(lI - lR) < 32.0 else { continue }
                    let oA = (row + xA) * 3, oB = (row + xB) * 3
                    resRGB[oA] = UInt8(min(255, max(0, Int(((2.0 * rI + rR) / 3.0) + 0.5))))
                    resRGB[oA + 1] = UInt8(min(255, max(0, Int(((2.0 * gI + gR) / 3.0) + 0.5))))
                    resRGB[oA + 2] = UInt8(min(255, max(0, Int(((2.0 * bI + bR) / 3.0) + 0.5))))
                    resRGB[oB] = UInt8(min(255, max(0, Int(((rI + 2.0 * rR) / 3.0) + 0.5))))
                    resRGB[oB + 1] = UInt8(min(255, max(0, Int(((gI + 2.0 * gR) / 3.0) + 0.5))))
                    resRGB[oB + 2] = UInt8(min(255, max(0, Int(((bI + 2.0 * bR) / 3.0) + 0.5))))
                }
            }
        }
    }

    /// Segments only actual subtitle glyph strokes + anti-aliased rims/outlines inside a de-scrimmed pill,
    /// leaving 85%+ of real skin/chin/clothing pixels unmasked so 1:1 MI-GAN only infills text strokes.
    static func extractPillGlyphStrokes(
        origRGB: [UInt8],
        deScrimmedRGB: [UInt8],
        imgW: Int,
        imgH: Int,
        pill: BottomYCbCrPill,
        rawLine: ROI
    ) -> (strokesInWorkROI: [Bool], fallbackFullPill: Bool) {
        let wROI = pill.workROI
        let pROI = pill.pillROI
        let ww = wROI.w, wh = wROI.h
        let emptyOut = [Bool](repeating: false, count: max(0, ww * wh))
        guard pill.tY >= 0.25, ww > 0 && wh > 0, pROI.w > 0 && pROI.h > 0,
              origRGB.count == imgW * imgH * 3,
              deScrimmedRGB.count == imgW * imgH * 3 else {
            return (emptyOut, true)
        }

        let sx0 = max(wROI.x0, max(pROI.x0, rawLine.x0 - 8))
        let sx1 = min(wROI.x1, min(pROI.x1, rawLine.x1 + 8))
        let sy0 = max(wROI.y0, max(pROI.y0, rawLine.y0 - 6))
        let sy1 = min(wROI.y1, min(pROI.y1, rawLine.y1 + 6))
        guard sx1 > sx0 && sy1 > sy0 else {
            return (emptyOut, true)
        }

        let defaultBg = min(Float(105.0), pill.tY * Float(145.0))
        var rawColBg = [Float](repeating: defaultBg, count: ww)
        let pY0 = max(0, pROI.y0), pY1 = min(imgH, pROI.y1)
        var colSamples: [Float] = []
        colSamples.reserveCapacity(max(8, pY1 - pY0))
        let maxBgLuma = min(Float(175.0), max(Float(145.0), pill.tY * Float(210.0)))
        for gx in max(wROI.x0, pROI.x0)..<min(wROI.x1, pROI.x1) {
            let wx = gx - wROI.x0
            colSamples.removeAll(keepingCapacity: true)
            for gy in pY0..<pY1 {
                let go = (gy * imgW + gx) * 3
                let l = 0.2126 * Float(origRGB[go]) + 0.7152 * Float(origRGB[go + 1]) + 0.0722 * Float(origRGB[go + 2])
                if l <= maxBgLuma { colSamples.append(l) }
            }
            if colSamples.count >= 4 {
                colSamples.sort()
                rawColBg[wx] = colSamples[(colSamples.count * 30) / 100]
            }
        }
        var smoothBg = rawColBg
        for wx in 0..<ww {
            var vals: [Float] = []
            vals.reserveCapacity(9)
            for dx in -4...4 {
                let nx = min(ww - 1, max(0, wx + dx))
                vals.append(rawColBg[nx])
            }
            vals.sort()
            smoothBg[wx] = vals[vals.count / 2]
        }

        var grayPatch = [Float](repeating: 0, count: ww * wh)
        for wy in 0..<wh {
            let gy = wROI.y0 + wy
            guard gy >= 0 && gy < imgH else { continue }
            let gRow = gy * imgW
            let wRow = wy * ww
            for wx in 0..<ww {
                let gx = wROI.x0 + wx
                guard gx >= 0 && gx < imgW else { continue }
                let go = (gRow + gx) * 3
                grayPatch[wRow + wx] = 0.2126 * Float(origRGB[go]) + 0.7152 * Float(origRGB[go + 1]) + 0.0722 * Float(origRGB[go + 2])
            }
        }
        let grad = sobelMagnitude(grayPatch, w: ww, h: wh)

        var brightCand = [Bool](repeating: false, count: ww * wh)
        var pureWhite = [Bool](repeating: false, count: ww * wh)
        var coreSeed = [Bool](repeating: false, count: ww * wh)
        let keepMatch = pill.keepHoleMask.count == ww * wh

        for gy in sy0..<sy1 {
            let wy = gy - wROI.y0
            let wRow = wy * ww
            let gRow = gy * imgW
            for gx in sx0..<sx1 {
                let wx = gx - wROI.x0
                let wp = wRow + wx
                let go = (gRow + gx) * 3
                let or = Float(origRGB[go]), og = Float(origRGB[go + 1]), ob = Float(origRGB[go + 2])
                let origL = grayPatch[wp]
                let origC = max(or, max(og, ob)) - min(or, min(og, ob))
                let deL = 0.2126 * Float(deScrimmedRGB[go]) + 0.7152 * Float(deScrimmedRGB[go + 1]) + 0.0722 * Float(deScrimmedRGB[go + 2])
                let bgL = smoothBg[wx]

                let pw = origL >= 210.0 && origC < 45.0
                pureWhite[wp] = pw
                let isBright = (origL >= max(bgL + 36.0, 122.0)) ||
                    (origL >= bgL + 24.0 && origC >= 44.0 && origL >= 98.0) ||
                    (deL >= 242.0 && origL >= bgL + 22.0)
                brightCand[wp] = isBright

                let keepStroke = keepMatch && pill.keepHoleMask[wp] && (origL >= bgL + 16.0 || grad[wp] >= 24.0 || origC >= 36.0)
                if pw || keepStroke || (isBright && grad[wp] >= 24.0) {
                    coreSeed[wp] = true
                }
            }
        }

        // Morphological opening strips broad smooth bright skin blobs while keeping glyph stroke intersections.
        let thickBright = dilateBox(erodeBox(brightCand, w: ww, h: wh, k: 13), w: ww, h: wh, k: 13)
        for gy in sy0..<sy1 {
            let wy = gy - wROI.y0
            let wRow = wy * ww
            for gx in sx0..<sx1 {
                let wp = wRow + (gx - wROI.x0)
                if brightCand[wp] && !thickBright[wp] {
                    coreSeed[wp] = true
                }
            }
        }

        // Collect adjacent outline / anti-aliasing pixels within k = 5 of core strokes.
        let nearCore = dilateBox(coreSeed, w: ww, h: wh, k: 5)
        var rawStrokes = [Bool](repeating: false, count: ww * wh)
        for gy in sy0..<sy1 {
            let wy = gy - wROI.y0
            let wRow = wy * ww
            for gx in sx0..<sx1 {
                let wx = gx - wROI.x0
                let wp = wRow + wx
                let origL = grayPatch[wp]
                let bgL = smoothBg[wx]
                if coreSeed[wp] || (nearCore[wp] && (origL >= bgL + 20.0 || grad[wp] >= 24.0 || origL <= bgL - 12.0)) {
                    rawStrokes[wp] = true
                }
            }
        }

        let cc = connectedComponents(mask: rawStrokes, w: ww, h: wh)
        var filtered = [Bool](repeating: false, count: ww * wh)
        for p in 0..<(ww * wh) {
            let lb = Int(cc.labels[p])
            if lb > 0 && cc.stats[lb].area >= 6 {
                filtered[p] = true
            }
        }

        var dilated = dilateBox(filtered, w: ww, h: wh, k: 7)
        var strokeCount = 0
        for wy in 0..<wh {
            let gy = wROI.y0 + wy
            let wRow = wy * ww
            let validY = (gy >= sy0 && gy < sy1)
            for wx in 0..<ww {
                let gx = wROI.x0 + wx
                let wp = wRow + wx
                if validY && gx >= sx0 && gx < sx1 && dilated[wp] {
                    strokeCount += 1
                } else {
                    dilated[wp] = false
                }
            }
        }

        let pillArea = max(1, pROI.w * pROI.h)
        if strokeCount == 0 || Double(strokeCount) > 0.72 * Double(pillArea) {
            return (emptyOut, true)
        }
        return (dilated, false)
    }
}


import Foundation
import CoreGraphics
import CoreVideo
import simd

/// Output of pixel-contrast oriented-rectangle locking on a vacuum head sitting on the floor plane.
public struct ContrastDetectionOutput: Sendable, Equatable {
    public let orientedRect: PolygonMath.OrientedRect2D
    /// Locked foreground color signature `[Y, Cb, Cr]` normalized `0...255`.
    public let foregroundYCbCr: [Float]
    /// Surrounding floor background color `[Y, Cb, Cr]` normalized `0...255`.
    public let backgroundYCbCr: [Float]
    /// Fraction of pixels inside the inner box classified as the vacuum head (`0...1`).
    public let maskFillRatio: Float
    /// Overall lock confidence (`0...1`) based on contrast separation, compactness, and pixel count.
    public let confidence: Float
    /// Raw normalized image-space (`0...1`, top-left origin) centroid of the detected foreground blob.
    public let imageCentroidRaw: FloorPoint
}

/// Fast pure-Swift pixel-contrast detector that locks tightly onto a vacuum head's physical
/// rectangle shape and computes its exact world-space rotation angle (`yaw`) by ray-projecting
/// the segmented mask onto the locked `y = floorY` ground plane.
public enum ContrastHeadDetector {
    /// Converts a raw `CVPixelBuffer` (`420v` / `420f` bi-planar YCbCr) region around `rawRect`
    /// into a tight oriented floor-plane rectangle.
    public static func detect(
        colorBuffer: CVPixelBuffer,
        rawRect: CGRect,
        cameraTransform: simd_float4x4,
        intrinsics: simd_float3x3,
        imageResolution: CGSize,
        floorY: Float,
        referenceHeadYCbCr: [Float]? = nil,
        sensitivity: Float = 0.5,
        gridResolution: Int = 96
    ) -> ContrastDetectionOutput? {
        CVPixelBufferLockBaseAddress(colorBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(colorBuffer, .readOnly) }

        guard CVPixelBufferIsPlanar(colorBuffer), CVPixelBufferGetPlaneCount(colorBuffer) >= 2,
              let yBase = CVPixelBufferGetBaseAddressOfPlane(colorBuffer, 0),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(colorBuffer, 1) else {
            return nil
        }

        let yW = CVPixelBufferGetWidthOfPlane(colorBuffer, 0)
        let yH = CVPixelBufferGetHeightOfPlane(colorBuffer, 0)
        let yRowBytes = CVPixelBufferGetBytesPerRowOfPlane(colorBuffer, 0)
        let uvW = CVPixelBufferGetWidthOfPlane(colorBuffer, 1)
        let uvH = CVPixelBufferGetHeightOfPlane(colorBuffer, 1)
        let uvRowBytes = CVPixelBufferGetBytesPerRowOfPlane(colorBuffer, 1)
        guard yW > 16, yH > 16, uvW > 8, uvH > 8 else { return nil }

        // Expand slightly around the user/tracker box to create a clean floor border ring.
        let padX = rawRect.width * 0.14
        let padY = rawRect.height * 0.14
        let roi = CGRect(
            x: max(0, rawRect.minX - padX),
            y: max(0, rawRect.minY - padY),
            width: min(1.0 - max(0, rawRect.minX - padX), rawRect.width + padX * 2),
            height: min(1.0 - max(0, rawRect.minY - padY), rawRect.height + padY * 2)
        )
        guard roi.width > 0.02, roi.height > 0.02 else { return nil }

        let gw = max(32, min(112, gridResolution))
        let gh = max(32, min(112, gridResolution))
        var yPatch = [Float](repeating: 0, count: gw * gh)
        var cbPatch = [Float](repeating: 0, count: gw * gh)
        var crPatch = [Float](repeating: 0, count: gw * gh)

        for gy in 0..<gh {
            let vNorm = Float(roi.minY + (CGFloat(gy) + 0.5) / CGFloat(gh) * roi.height)
            let pyY = min(yH - 1, max(0, Int(vNorm * Float(yH))))
            let pyC = min(uvH - 1, max(0, Int(vNorm * Float(uvH))))
            let yRow = yBase.advanced(by: pyY * yRowBytes).assumingMemoryBound(to: UInt8.self)
            let uvRow = uvBase.advanced(by: pyC * uvRowBytes).assumingMemoryBound(to: UInt8.self)
            let rowOff = gy * gw

            for gx in 0..<gw {
                let uNorm = Float(roi.minX + (CGFloat(gx) + 0.5) / CGFloat(gw) * roi.width)
                let pxY = min(yW - 1, max(0, Int(uNorm * Float(yW))))
                let pxC = min(uvW - 1, max(0, Int(uNorm * Float(uvW))))
                yPatch[rowOff + gx] = Float(yRow[pxY])
                cbPatch[rowOff + gx] = Float(uvRow[pxC * 2])
                crPatch[rowOff + gx] = Float(uvRow[pxC * 2 + 1])
            }
        }

        return detectFromPatch(
            yPatch: yPatch,
            cbPatch: cbPatch,
            crPatch: crPatch,
            width: gw,
            height: gh,
            roiNormalized: roi,
            cameraTransform: cameraTransform,
            intrinsics: intrinsics,
            imageResolution: imageResolution,
            floorY: floorY,
            referenceHeadYCbCr: referenceHeadYCbCr,
            sensitivity: sensitivity
        )
    }

    /// Pure patch processor (directly unit-testable without `CVPixelBuffer`!).
    public static func detectFromPatch(
        yPatch: [Float],
        cbPatch: [Float],
        crPatch: [Float],
        width gw: Int,
        height gh: Int,
        roiNormalized roi: CGRect,
        cameraTransform: simd_float4x4,
        intrinsics: simd_float3x3,
        imageResolution: CGSize,
        floorY: Float,
        referenceHeadYCbCr: [Float]? = nil,
        sensitivity: Float = 0.5
    ) -> ContrastDetectionOutput? {
        let count = gw * gh
        guard yPatch.count == count, cbPatch.count == count, crPatch.count == count else { return nil }

        // 1. Robust border-ring median floor color `[Y_bg, Cb_bg, Cr_bg]` (outer 10% rim around box).
        let rim = max(2, min(gw, gh) / 10)
        var bgYs: [Float] = []
        var bgCbs: [Float] = []
        var bgCrs: [Float] = []
        bgYs.reserveCapacity(count / 3)
        bgCbs.reserveCapacity(count / 3)
        bgCrs.reserveCapacity(count / 3)

        for y in 0..<gh {
            let onYBorder = y < rim || y >= gh - rim
            let row = y * gw
            for x in 0..<gw {
                if onYBorder || x < rim || x >= gw - rim {
                    bgYs.append(yPatch[row + x])
                    bgCbs.append(cbPatch[row + x])
                    bgCrs.append(crPatch[row + x])
                }
            }
        }
        guard bgYs.count >= 20 else { return nil }
        let bgY = median(bgYs)
        let bgCb = median(bgCbs)
        let bgCr = median(bgCrs)

        // Floor noise MAD (handles wood grain / carpet weave cleanly!).
        var borderDists: [Float] = []
        borderDists.reserveCapacity(bgYs.count)
        for i in 0..<bgYs.count {
            borderDists.append(colorDistance(bgYs[i], bgCbs[i], bgCrs[i], bgY, bgCb, bgCr))
        }
        let bgMAD = max(3.5, median(borderDists))

        // 2. Contrast map relative to surrounding floor (plus bonus when locked reference head color matches!).
        var contrast = [Float](repeating: 0, count: count)
        var innerDists: [Float] = []
        innerDists.reserveCapacity(count)

        let refY = referenceHeadYCbCr?.count == 3 ? referenceHeadYCbCr![0] : nil
        let refCb = referenceHeadYCbCr?.count == 3 ? referenceHeadYCbCr![1] : nil
        let refCr = referenceHeadYCbCr?.count == 3 ? referenceHeadYCbCr![2] : nil

        for y in 0..<gh {
            let row = y * gw
            for x in 0..<gw {
                let idx = row + x
                let py = yPatch[idx], pcb = cbPatch[idx], pcr = crPatch[idx]
                let bgDist = colorDistance(py, pcb, pcr, bgY, bgCb, bgCr)
                var score = bgDist
                if let refY, let refCb, let refCr {
                    let fgDist = colorDistance(py, pcb, pcr, refY, refCb, refCr)
                    // Boost pixels closer to the locked vacuum head color than to the floor; penalize stray clutter.
                    if bgDist > fgDist * 0.85 {
                        score = bgDist * 1.25 - fgDist * 0.45
                    } else {
                        score = bgDist * 0.35
                    }
                }
                contrast[idx] = max(0, score)
                if x >= rim && x < gw - rim && y >= rim && y < gh - rim {
                    innerDists.append(contrast[idx])
                }
            }
        }

        // 3. Adaptive Otsu threshold scaled by user sensitivity (0 = strict, 1 = loose).
        let otsu = computeOtsuThreshold(innerDists, maxVal: 220)
        let sensScale: Float = 1.30 - max(0, min(1, sensitivity)) * 0.65 // 0.65 ... 1.30
        let floorNoiseGate = max(14.0, bgMAD * (3.2 - sensitivity * 1.2))
        let threshold = max(floorNoiseGate, min(110.0, otsu * sensScale))

        var mask = [UInt8](repeating: 0, count: count)
        for i in 0..<count where contrast[i] >= threshold {
            mask[i] = 1
        }

        // 4. Morphological Open (kills floor-grain specks & thin wand stalks sticking out behind the nozzle!)
        //    + Close (fills specular glare pinholes on glossy plastic hoods).
        //    Only apply radius-2 opening if it keeps at least 40% of the foreground (protects thin crevice tools!).
        let opened1 = dilate(erode(mask, w: gw, h: gh, radius: 1), w: gw, h: gh, radius: 1)
        let opened2 = dilate(erode(mask, w: gw, h: gh, radius: 2), w: gw, h: gh, radius: 2)
        let c1 = opened1.reduce(0) { $0 + Int($1) }
        let c2 = opened2.reduce(0) { $0 + Int($1) }
        let openedClean = (c1 > 0 && Float(c2) >= Float(c1) * 0.45) ? opened2 : opened1
        let closed = erode(dilate(openedClean, w: gw, h: gh, radius: 2), w: gw, h: gh, radius: 2)

        // 5. Pick the best connected component anchored near the center of the user's drawn box!
        guard let comp = selectBestCenterComponent(closed, w: gw, h: gh, rim: rim) else {
            return nil
        }

        // Compute foreground reference YCbCr color (median of core interior pixels).
        var fgYs: [Float] = []
        var fgCbs: [Float] = []
        var fgCrs: [Float] = []
        fgYs.reserveCapacity(comp.indices.count)
        for idx in comp.indices {
            fgYs.append(yPatch[idx])
            fgCbs.append(cbPatch[idx])
            fgCrs.append(crPatch[idx])
        }
        let fgY = median(fgYs)
        let fgCb = median(fgCbs)
        let fgCr = median(fgCrs)
        let sep = colorDistance(fgY, fgCb, fgCr, bgY, bgCb, bgCr)
        guard sep >= max(12.0, bgMAD * 1.8) else { return nil }

        // Optional thin-stalk suppression: erode 1 px more only for estimating the core rectangle if blob is huge,
        // otherwise keep crisp boundary pixels and project onto `y = floorY`.
        var compMask = [UInt8](repeating: 0, count: count)
        var sumUX: Float = 0
        var sumUY: Float = 0
        for idx in comp.indices {
            compMask[idx] = 1
            let py = idx / gw
            let px = idx - py * gw
            sumUX += Float(px)
            sumUY += Float(py)
        }
        let meanPX = sumUX / Float(comp.indices.count)
        let meanPY = sumUY / Float(comp.indices.count)
        let imgCentroidRaw = FloorPoint(
            Float(roi.minX + CGFloat((meanPX + 0.5) / Float(gw)) * roi.width),
            Float(roi.minY + CGFloat((meanPY + 0.5) / Float(gh)) * roi.height)
        )

        // 6. Ray-project foreground pixels (using boundary + stride interior) onto `y = floorY` ground plane!
        let imgW = Float(max(1.0, imageResolution.width))
        let imgH = Float(max(1.0, imageResolution.height))
        let fx = intrinsics.columns.0.x
        let fy = intrinsics.columns.1.y
        let cx = intrinsics.columns.2.x
        let cy = intrinsics.columns.2.y
        guard fx > 1, fy > 1 else { return nil }

        let camOrigin = SIMD3<Float>(cameraTransform.columns.3.x, cameraTransform.columns.3.y, cameraTransform.columns.3.z)
        var worldPts: [FloorPoint] = []
        worldPts.reserveCapacity(min(1200, comp.indices.count))

        let strideStep = comp.indices.count > 1200 ? 2 : 1
        for k in Swift.stride(from: 0, to: comp.indices.count, by: strideStep) {
            let idx = comp.indices[k]
            let gy = idx / gw
            let gx = idx - gy * gw
            let uNorm = Float(roi.minX + CGFloat((Float(gx) + 0.5) / Float(gw)) * roi.width)
            let vNorm = Float(roi.minY + CGFloat((Float(gy) + 0.5) / Float(gh)) * roi.height)

            let rayCam = SIMD3<Float>(
                (uNorm * imgW - cx) / fx,
                -((vNorm * imgH - cy) / fy),
                -1.0
            )
            let worldDir = SIMD3<Float>(
                cameraTransform.columns.0.x * rayCam.x + cameraTransform.columns.1.x * rayCam.y + cameraTransform.columns.2.x * rayCam.z,
                cameraTransform.columns.0.y * rayCam.x + cameraTransform.columns.1.y * rayCam.y + cameraTransform.columns.2.y * rayCam.z,
                cameraTransform.columns.0.z * rayCam.x + cameraTransform.columns.1.z * rayCam.y + cameraTransform.columns.2.z * rayCam.z
            )
            if let hit = BoxGeometryProjector.intersectFloor(origin: camOrigin, direction: worldDir, floorY: floorY, minDistance: 0.12, maxDistance: 5.5) {
                worldPts.append(hit)
            }
        }
        guard worldPts.count >= 20 else { return nil }

        // 7. Trim stray thin outliers (e.g. a wand tube protruding behind the nozzle!) using PCA quantiles
        //    so rotating calipers snaps tightly onto the chunky rectangular head itself.
        let corePts = trimThinOutliers(worldPts)
        guard let rect = PolygonMath.minAreaOrientedRect(corePts) else { return nil }
        guard rect.width >= 0.03, rect.width <= 0.85, rect.depth >= 0.02, rect.depth <= 0.50 else { return nil }

        let innerArea = max(1, (gw - 2 * rim) * (gh - 2 * rim))
        let fillRatio = Float(comp.indices.count) / Float(innerArea)
        // Rectangularity check: true vacuum head fills a solid chunk of its min-area oriented rectangle!
        let hullArea = abs(PolygonMath.signedArea(PolygonMath.convexHull(corePts)))
        let rectangularity = max(0, min(1, hullArea / max(1e-5, rect.area)))
        let contrastConf = max(0, min(1, sep / 65.0))
        let conf = max(0.15, min(1.0, 0.50 * contrastConf + 0.35 * rectangularity + 0.15 * min(1, fillRatio * 2.5)))

        return ContrastDetectionOutput(
            orientedRect: rect,
            foregroundYCbCr: [fgY, fgCb, fgCr],
            backgroundYCbCr: [bgY, bgCb, bgCr],
            maskFillRatio: min(1, fillRatio),
            confidence: conf,
            imageCentroidRaw: imgCentroidRaw
        )
    }

    // MARK: - Helpers

    @inline(__always)
    private static func colorDistance(_ y1: Float, _ cb1: Float, _ cr1: Float, _ y2: Float, _ cb2: Float, _ cr2: Float) -> Float {
        let dy = y1 - y2
        let dcb = (cb1 - cb2) * 2.0
        let dcr = (cr1 - cr2) * 2.0
        return sqrt(dy * dy + dcb * dcb + dcr * dcr)
    }

    private static func median(_ values: [Float]) -> Float {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 0 ? (sorted[mid - 1] + sorted[mid]) * 0.5 : sorted[mid]
    }

    private static func computeOtsuThreshold(_ values: [Float], maxVal: Float) -> Float {
        guard !values.isEmpty else { return 30 }
        let bins = 64
        var hist = [Int](repeating: 0, count: bins)
        let scale = Float(bins - 1) / max(1, maxVal)
        for v in values {
            let b = max(0, min(bins - 1, Int(v * scale)))
            hist[b] += 1
        }
        let total = Double(values.count)
        var sumTotal: Double = 0
        for i in 0..<bins { sumTotal += Double(i * hist[i]) }

        var sumB: Double = 0
        var wB: Double = 0
        var bestVar: Double = -1
        var bestBin = 12
        for i in 0..<bins {
            wB += Double(hist[i])
            if wB == 0 { continue }
            let wF = total - wB
            if wF == 0 { break }
            sumB += Double(i * hist[i])
            let mB = sumB / wB
            let mF = (sumTotal - sumB) / wF
            let between = wB * wF * (mB - mF) * (mB - mF)
            if between > bestVar {
                bestVar = between
                bestBin = i
            }
        }
        return Float(bestBin) / scale
    }

    private static func dilate(_ input: [UInt8], w: Int, h: Int, radius r: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            let y0 = max(0, y - r), y1 = min(h - 1, y + r)
            for x in 0..<w {
                let x0 = max(0, x - r), x1 = min(w - 1, x + r)
                var hit: UInt8 = 0
                outer: for ny in y0...y1 {
                    let row = ny * w
                    for nx in x0...x1 where input[row + nx] != 0 {
                        hit = 1
                        break outer
                    }
                }
                out[y * w + x] = hit
            }
        }
        return out
    }

    private static func erode(_ input: [UInt8], w: Int, h: Int, radius r: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: w * h)
        for y in 0..<h {
            let y0 = max(0, y - r), y1 = min(h - 1, y + r)
            for x in 0..<w {
                if input[y * w + x] == 0 { continue }
                let x0 = max(0, x - r), x1 = min(w - 1, x + r)
                var keep: UInt8 = 1
                outer: for ny in y0...y1 {
                    let row = ny * w
                    for nx in x0...x1 where input[row + nx] == 0 {
                        keep = 0
                        break outer
                    }
                }
                out[y * w + x] = keep
            }
        }
        return out
    }

    private static func selectBestCenterComponent(_ mask: [UInt8], w: Int, h: Int, rim: Int) -> (indices: [Int], score: Float)? {
        var visited = [UInt8](repeating: 0, count: w * h)
        let cx = Float(w) * 0.5
        let cy = Float(h) * 0.5
        let diag = hypot(Float(w), Float(h))
        var best: (indices: [Int], score: Float)?
        let neighbors = [(-1, 0), (1, 0), (0, -1), (0, 1)]

        for sy in rim..<(h - rim) {
            for sx in rim..<(w - rim) {
                let sIdx = sy * w + sx
                if mask[sIdx] == 0 || visited[sIdx] != 0 { continue }
                var queue: [Int] = [sIdx]
                visited[sIdx] = 1
                var indices: [Int] = []
                var sumX: Float = 0, sumY: Float = 0
                var borderTouches = 0

                while let cur = queue.popLast() {
                    indices.append(cur)
                    let y = cur / w
                    let x = cur - y * w
                    sumX += Float(x)
                    sumY += Float(y)
                    if x == 0 || x == w - 1 || y == 0 || y == h - 1 {
                        borderTouches += 1
                    }
                    for (ox, oy) in neighbors {
                        let nx = x + ox, ny = y + oy
                        if nx < 0 || nx >= w || ny < 0 || ny >= h { continue }
                        let nIdx = ny * w + nx
                        if mask[nIdx] != 0 && visited[nIdx] == 0 {
                            visited[nIdx] = 1
                            queue.append(nIdx)
                        }
                    }
                }

                guard indices.count >= 24 else { continue }
                let mx = sumX / Float(indices.count)
                let my = sumY / Float(indices.count)
                let distNorm = hypot(mx - cx, my - cy) / max(1, diag * 0.5)
                // Prefer large compact blobs near the center of the user's drawn box; penalize giant background leaks hitting the outer frame!
                let borderPenalty: Float = borderTouches > (w + h) / 6 ? 0.35 : 1.0
                let centerBonus = exp(-(distNorm * distNorm) / (2 * 0.35 * 0.35))
                let score = Float(indices.count) * centerBonus * borderPenalty
                if best == nil || score > best!.score {
                    best = (indices, score)
                }
            }
        }
        return best
    }

    /// Trims the sparse extreme 3% tails along PCA axes (drops thin wand/elbow tails protruding from the rectangular head).
    private static func trimThinOutliers(_ points: [FloorPoint]) -> [FloorPoint] {
        guard points.count >= 40, let pca = PolygonMath.computePCA(points) else { return points }
        let c = pca.center
        let ux = cos(pca.majorAxisAngle), uz = sin(pca.majorAxisAngle)
        let vx = -uz, vz = ux

        var uVals: [Float] = []
        var vVals: [Float] = []
        uVals.reserveCapacity(points.count)
        vVals.reserveCapacity(points.count)
        for p in points {
            let dx = p.x - c.x, dz = p.z - c.z
            uVals.append(dx * ux + dz * uz)
            vVals.append(dx * vx + dz * vz)
        }
        let sortedU = uVals.sorted()
        let sortedV = vVals.sorted()
        let lo = Int(Float(points.count - 1) * 0.015)
        let hi = Int(Float(points.count - 1) * 0.985)
        let uMin = sortedU[lo], uMax = sortedU[hi]
        let vMin = sortedV[lo], vMax = sortedV[hi]

        var trimmed: [FloorPoint] = []
        trimmed.reserveCapacity(points.count)
        for i in 0..<points.count {
            if uVals[i] >= uMin && uVals[i] <= uMax && vVals[i] >= vMin && vVals[i] <= vMax {
                trimmed.append(points[i])
            }
        }
        return trimmed.count >= 12 ? trimmed : points
    }
}

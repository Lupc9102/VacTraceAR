import Foundation
import CoreVideo
import simd

/// Pure kinematics helper for a swivel-neck vacuum head (like a ball-joint brush nozzle).
public enum SwivelKinematics {
    /// Updates head yaw from travel direction + optional wrist twist.
    /// - When `swivelResponsiveness` is near `0`, head stays rigid to `wandYaw`.
    /// - When near `1`, head naturally aligns perpendicular to the direction of travel (with trailing swivel lag!).
    public static func updateYaw(
        currentYaw: Float,
        prevCenter: FloorPoint?,
        newCenter: FloorPoint,
        wandYaw: Float,
        swivelResponsiveness: Float
    ) -> Float {
        let resp = max(0, min(1, swivelResponsiveness))
        guard let prev = prevCenter else {
            return wandYaw
        }
        let dx = newCenter.x - prev.x
        let dz = newCenter.z - prev.z
        let dist = hypot(dx, dz)
        guard dist > 0.008 else {
            return PolygonMath.lerpAngle(from: currentYaw, to: wandYaw, t: max(0.05, 1.0 - resp) * 0.2)
        }
        // Motion vector corresponds to head local +Z (`(-sin yaw, cos yaw)`).
        // Solving `-sin(yaw) = ux, cos(yaw) = uz` gives `yaw = atan2(-ux, uz)`.
        let travelYaw = atan2(-dx / dist, dz / dist)
        // Align mod π so pulling backward keeps the brush bar facing the same way instead of flipping 180°.
        let alignedTravelYaw = PolygonMath.alignUndirectedAxis(travelYaw, near: currentYaw)
        let targetYaw = PolygonMath.lerpAngle(from: wandYaw, to: alignedTravelYaw, t: resp)
        let blend = min(1.0, dist / 0.06) * 0.65 + 0.12
        return PolygonMath.lerpAngle(from: currentYaw, to: targetYaw, t: blend)
    }
}

/// Extracted frame result from the background LiDAR/CV head tracker.
public struct HeadDetectionResult: Sendable {
    public let pose: HeadPose2D
    public let diagnostics: TrackingDiagnostics
}

/// Hybrid vacuum head tracker operating on ARKit camera frames + LiDAR depth maps:
/// - Masks depth points directly to the **locked floor plane** and room boundary.
/// - Extracts elevated ground-hugging clusters (`1.2 cm ... 18 cm` above floor).
/// - Scores candidate clusters by physical head dimensions, photo dominant color match,
///   temporal continuity, and motion.
/// - Computes exact world-space head yaw via **2D PCA** on the cluster points.
public final class LiDARHeadTracker: @unchecked Sendable {
    private var lastPose: HeadPose2D?
    private var velocity = FloorPoint(0, 0)
    private var smoothedYaw: Float?
    private var seedPrior: FloorPoint?
    private var missedFrames: Int = 0
    private var staticBackgroundHistory: [Int: Int] = [:]

    /// Coarse bin size (meters) for connected-component clustering on the floor plane.
    private let binSize: Float = 0.03

    public init() {}

    public func reset() {
        lastPose = nil
        velocity = FloorPoint(0, 0)
        smoothedYaw = nil
        seedPrior = nil
        missedFrames = 0
        staticBackgroundHistory.removeAll()
    }

    /// Manually seeds the tracker near a user-tapped world point on the floor.
    public func seed(at point: FloorPoint) {
        seedPrior = point
        missedFrames = 0
    }

    /// Detects the vacuum head pose from a raw ARFrame depth map + YCbCr camera image.
    /// Runs completely on the AR processing serial queue (zero main-thread stalls).
    public func processFrame(
        depthBuffer: CVPixelBuffer,
        confidenceBuffer: CVPixelBuffer?,
        colorBuffer: CVPixelBuffer,
        cameraTransform: simd_float4x4,
        intrinsics: simd_float3x3,
        imageResolution: CGSize,
        floorY: Float,
        gridBounds: CoverageGrid.BoundsWorld,
        floorMask: [UInt8],
        maskWidth: Int,
        maskHeight: Int,
        maskCellSize: Float,
        footprint: HeadFootprint,
        timestamp: TimeInterval
    ) -> HeadDetectionResult? {
        CVPixelBufferLockBaseAddress(depthBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthBuffer, .readOnly) }

        if let confidenceBuffer {
            CVPixelBufferLockBaseAddress(confidenceBuffer, .readOnly)
        }
        defer {
            if let confidenceBuffer {
                CVPixelBufferUnlockBaseAddress(confidenceBuffer, .readOnly)
            }
        }

        CVPixelBufferLockBaseAddress(colorBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(colorBuffer, .readOnly) }

        let dWidth = CVPixelBufferGetWidth(depthBuffer)
        let dHeight = CVPixelBufferGetHeight(depthBuffer)
        let dRowBytes = CVPixelBufferGetBytesPerRow(depthBuffer)
        guard let dBase = CVPixelBufferGetBaseAddress(depthBuffer), dWidth > 16, dHeight > 16 else {
            return nil
        }

        let cBase = confidenceBuffer.flatMap { CVPixelBufferGetBaseAddress($0) }
        let cRowBytes = confidenceBuffer.map { CVPixelBufferGetBytesPerRow($0) } ?? 0

        let isBiPlanar = CVPixelBufferIsPlanar(colorBuffer) && CVPixelBufferGetPlaneCount(colorBuffer) >= 2
        let yBase = isBiPlanar ? CVPixelBufferGetBaseAddressOfPlane(colorBuffer, 0) : nil
        let yWidth = isBiPlanar ? CVPixelBufferGetWidthOfPlane(colorBuffer, 0) : 0
        let yHeight = isBiPlanar ? CVPixelBufferGetHeightOfPlane(colorBuffer, 0) : 0
        let yRowBytes = isBiPlanar ? CVPixelBufferGetBytesPerRowOfPlane(colorBuffer, 0) : 0
        let uvBase = isBiPlanar ? CVPixelBufferGetBaseAddressOfPlane(colorBuffer, 1) : nil
        let uvWidth = isBiPlanar ? CVPixelBufferGetWidthOfPlane(colorBuffer, 1) : 0
        let uvHeight = isBiPlanar ? CVPixelBufferGetHeightOfPlane(colorBuffer, 1) : 0
        let uvRowBytes = isBiPlanar ? CVPixelBufferGetBytesPerRowOfPlane(colorBuffer, 1) : 0

        let resW = Float(max(1.0, imageResolution.width))
        let resH = Float(max(1.0, imageResolution.height))
        let sx = Float(dWidth) / resW
        let sy = Float(dHeight) / resH
        let fx = intrinsics.columns.0.x * sx
        let fy = intrinsics.columns.1.y * sy
        let cx = intrinsics.columns.2.x * sx
        let cy = intrinsics.columns.2.y * sy
        guard fx > 1, fy > 1 else { return nil }

        // Build coarse 2D floor elevation grid over the locked room bounds (capped for speed).
        let spanX = max(0.5, gridBounds.widthMeters)
        let spanZ = max(0.5, gridBounds.depthMeters)
        let effBin = max(binSize, max(spanX, spanZ) / 260.0)
        let bw = max(1, Int(ceil(spanX / effBin)))
        let bh = max(1, Int(ceil(spanZ / effBin)))
        let invBin = 1.0 / effBin

        struct PointSample {
            let x: Float
            let z: Float
            let h: Float
            let r: Float
            let g: Float
            let b: Float
        }

        // Sparse map: binIndex -> list of samples.
        var bins: [Int: [PointSample]] = [:]
        bins.reserveCapacity(256)

        // Subsample every 2 pixels in depth map (`128x96`) — still gives ~1 cm point spacing at 1.2 m distance!
        let strideStep = 2
        let minH: Float = 0.014
        let maxH: Float = 0.18

        for dy in Swift.stride(from: 0, to: dHeight, by: strideStep) {
            let depthRow = dBase.advanced(by: dy * dRowBytes).assumingMemoryBound(to: Float32.self)
            let confRow = cBase?.advanced(by: dy * cRowBytes).assumingMemoryBound(to: UInt8.self)
            let vNorm = Float(dy) / Float(dHeight)

            for dx in Swift.stride(from: 0, to: dWidth, by: strideStep) {
                if let confRow, confRow[dx] < 1 { continue } // Require medium/high LiDAR confidence
                let depth = depthRow[dx]
                if !depth.isFinite || depth < 0.20 || depth > 3.6 { continue }

                // ARKit camera coordinates: +X right, +Y up, -Z forward.
                let xCam = (Float(dx) - cx) * depth / fx
                let yCam = -((Float(dy) - cy) * depth / fy)
                let zCam = -depth
                let world = cameraTransform * SIMD4<Float>(xCam, yCam, zCam, 1.0)

                let heightAboveFloor = world.y - floorY
                if heightAboveFloor < minH || heightAboveFloor > maxH { continue }

                // Inside locked room floor bounds?
                if world.x < gridBounds.minX || world.x > gridBounds.maxX ||
                    world.z < gridBounds.minZ || world.z > gridBounds.maxZ {
                    continue
                }

                // Inside actual scanned floor mask (ignores sofas, beds, counters, walls)?
                let mgx = Int(floor((world.x - gridBounds.minX) / maskCellSize))
                let mgz = Int(floor((world.z - gridBounds.minZ) / maskCellSize))
                guard mgx >= 0, mgx < maskWidth, mgz >= 0, mgz < maskHeight else { continue }
                if floorMask[mgz * maskWidth + mgx] == 0 { continue }

                // Sample RGB from camera frame (420v / 420f bi-planar YCbCr).
                var sr: Float = 0.5
                var sg: Float = 0.5
                var sb: Float = 0.5
                if let yBase, let uvBase {
                    let uNorm = Float(dx) / Float(dWidth)
                    let pxY = min(yWidth - 1, max(0, Int(uNorm * Float(yWidth))))
                    let pyY = min(yHeight - 1, max(0, Int(vNorm * Float(yHeight))))
                    let pxC = min(uvWidth - 1, max(0, Int(uNorm * Float(uvWidth))))
                    let pyC = min(uvHeight - 1, max(0, Int(vNorm * Float(uvHeight))))

                    let luma = Float(yBase.advanced(by: pyY * yRowBytes + pxY).assumingMemoryBound(to: UInt8.self).pointee) / 255.0
                    let uvPtr = uvBase.advanced(by: pyC * uvRowBytes + pxC * 2).assumingMemoryBound(to: UInt8.self)
                    let cb = Float(uvPtr[0]) / 255.0 - 0.5
                    let cr = Float(uvPtr[1]) / 255.0 - 0.5

                    sr = max(0, min(1, luma + 1.402 * cr))
                    sg = max(0, min(1, luma - 0.344136 * cb - 0.714136 * cr))
                    sb = max(0, min(1, luma + 1.772 * cb))
                }

                let bx = Int(floor((world.x - gridBounds.minX) * invBin))
                let bz = Int(floor((world.z - gridBounds.minZ) * invBin))
                guard bx >= 0, bx < bw, bz >= 0, bz < bh else { continue }
                let key = bz * bw + bx
                bins[key, default: []].append(PointSample(x: world.x, z: world.z, h: heightAboveFloor, r: sr, g: sg, b: sb))
            }
        }

        guard !bins.isEmpty else {
            return handleMissedFrame()
        }

        // Connected-component clustering across 8-connected occupied bins.
        var visited = Set<Int>()
        visited.reserveCapacity(bins.count)

        let predictedCenter: FloorPoint? = {
            if let seed = seedPrior { return seed }
            if let prev = lastPose {
                let dt = Float(max(0, min(0.25, timestamp - prev.timestamp)))
                return FloorPoint(prev.center.x + velocity.x * dt, prev.center.z + velocity.z * dt)
            }
            return nil
        }()

        let targetW = footprint.widthMeters
        let targetD = footprint.depthMeters
        let targetColor = footprint.dominantColorRGB

        struct CandidateCluster {
            let pca: PolygonMath.PCAResult
            let meanHeight: Float
            let meanRGB: [Float]
            let score: Float
            let pointCount: Int
            let binKeys: [Int]
        }

        var best: CandidateCluster?
        let neighborOffsets = [(-1, -1), (0, -1), (1, -1), (-1, 0), (1, 0), (-1, 1), (0, 1), (1, 1)]

        for startKey in bins.keys where !visited.contains(startKey) {
            var queue: [Int] = [startKey]
            visited.insert(startKey)
            var componentKeys: [Int] = []
            var points2D: [FloorPoint] = []
            var sumH: Float = 0
            var sumR: Float = 0
            var sumG: Float = 0
            var sumB: Float = 0
            var totalPts: Int = 0

            while let key = queue.popLast() {
                componentKeys.append(key)
                if let list = bins[key] {
                    for s in list {
                        points2D.append(FloorPoint(s.x, s.z))
                        sumH += s.h
                        sumR += s.r
                        sumG += s.g
                        sumB += s.b
                    }
                    totalPts += list.count
                }
                let bz = key / bw
                let bx = key - bz * bw
                for (ox, oz) in neighborOffsets {
                    let nx = bx + ox
                    let nz = bz + oz
                    if nx < 0 || nx >= bw || nz < 0 || nz >= bh { continue }
                    let nKey = nz * bw + nx
                    if bins[nKey] != nil && !visited.contains(nKey) {
                        visited.insert(nKey)
                        queue.append(nKey)
                    }
                }
            }

            // Ignore tiny LiDAR noise flecks or giant walls/sofas.
            if totalPts < 8 || componentKeys.count > 260 { continue }
            guard let pca = PolygonMath.computePCA(points2D) else { continue }

            // Soft physical size gate (accounts for swivel elbow / slight wand overlap / LiDAR smoothing).
            if pca.majorExtent < targetW * 0.40 || pca.majorExtent > targetW * 2.10 { continue }
            if pca.minorExtent < targetD * 0.30 || pca.minorExtent > max(targetD * 2.8, targetW * 1.15) { continue }

            let invN = 1.0 / Float(totalPts)
            let meanH = sumH * invN
            let meanRGB: [Float] = [sumR * invN, sumG * invN, sumB * invN]

            // 1. Dimension score (0...1)
            let wErr = (pca.majorExtent - targetW) / max(0.08, targetW * 0.45)
            let dErr = (pca.minorExtent - targetD) / max(0.06, targetD * 0.70)
            let sizeScore = exp(-0.5 * (wErr * wErr + 0.55 * dErr * dErr))

            // 2. Color similarity score against the uploaded vacuum head photo (0...1)
            let colorScore: Float
            if let ref = targetColor, ref.count == 3 {
                let dr = meanRGB[0] - ref[0]
                let dg = meanRGB[1] - ref[1]
                let db = meanRGB[2] - ref[2]
                let dist = sqrt(dr * dr + dg * dg + db * db)
                colorScore = max(0.05, exp(-(dist * dist) / (2 * 0.34 * 0.34)))
            } else {
                colorScore = 0.65
            }

            // 3. Temporal continuity / user tap seed score (0...1)
            let continuityScore: Float
            if let prior = predictedCenter {
                let dist = pca.center.distance(to: prior)
                let sigma: Float = seedPrior != nil ? 0.22 : (missedFrames > 5 ? 0.55 : 0.32)
                continuityScore = exp(-(dist * dist) / (2 * sigma * sigma))
            } else {
                continuityScore = 0.55
            }

            // 4. Mild penalty for completely static clutter sitting untouched in the same bin for many frames.
            var staticHits = 0
            for k in componentKeys {
                if (staticBackgroundHistory[k] ?? 0) > 45 {
                    staticHits += 1
                }
            }
            let staticFrac = Float(staticHits) / Float(max(1, componentKeys.count))
            let motionBonus: Float = (predictedCenter != nil && staticFrac > 0.85) ? 0.72 : 1.0

            let totalScore = (0.42 * sizeScore + 0.26 * colorScore + 0.32 * continuityScore) * motionBonus
            if best == nil || totalScore > best!.score {
                best = CandidateCluster(
                    pca: pca,
                    meanHeight: meanH,
                    meanRGB: meanRGB,
                    score: totalScore,
                    pointCount: totalPts,
                    binKeys: componentKeys
                )
            }
        }

        // Slowly increment persistence counters for static clutter rejection.
        if staticBackgroundHistory.count > 1200 {
            staticBackgroundHistory.removeAll()
        }
        for key in bins.keys {
            staticBackgroundHistory[key, default: 0] = min(200, (staticBackgroundHistory[key] ?? 0) + 1)
        }

        guard let win = best, win.score >= 0.30 else {
            return handleMissedFrame()
        }

        // Clear static counter on the actively tracked vacuum head!
        for k in win.binKeys {
            staticBackgroundHistory[k] = 0
        }

        // Smooth position & resolve 180° PCA axis ambiguity smoothly.
        let prev = lastPose
        let smoothedCenter: FloorPoint
        if let prev, seedPrior == nil, missedFrames <= 6 {
            let dist = prev.center.distance(to: win.pca.center)
            // Adaptive EMA: snappy during fast sweeps, rock-steady when stationary.
            let alpha: Float = min(0.72, max(0.28, dist / 0.14))
            smoothedCenter = FloorPoint.lerp(prev.center, win.pca.center, t: alpha)
            let dt = Float(max(0.016, min(0.25, timestamp - prev.timestamp)))
            velocity = FloorPoint(
                velocity.x * 0.5 + ((smoothedCenter.x - prev.center.x) / dt) * 0.5,
                velocity.z * 0.5 + ((smoothedCenter.z - prev.center.z) / dt) * 0.5
            )
        } else {
            smoothedCenter = win.pca.center
            velocity = FloorPoint(0, 0)
        }

        // Orientation smoothing: rely strongly on PCA when the cluster is elongated, hold/dampen when near-isotropic.
        let rawAxis = win.pca.majorAxisAngle
        let alignedAxis: Float
        if let prevYaw = smoothedYaw {
            let aligned = PolygonMath.alignUndirectedAxis(rawAxis, near: prevYaw)
            let elongationTrust = max(0.12, min(0.82, (win.pca.elongationRatio - 1.15) / 1.4))
            alignedAxis = PolygonMath.lerpAngle(from: prevYaw, to: aligned, t: elongationTrust)
        } else {
            alignedAxis = rawAxis
        }

        smoothedYaw = alignedAxis
        seedPrior = nil
        missedFrames = 0

        // Lift heuristic: if median height floats cleanly > 8.5 cm above floor, mark as lifted.
        let headTopExpected = min(0.11, max(0.04, targetD * 0.65))
        let estimatedBottomElevation = max(0, win.meanHeight - headTopExpected)
        let isLifted = estimatedBottomElevation > 0.085

        let pose = HeadPose2D(
            center: smoothedCenter,
            yawRadians: alignedAxis,
            elevationMeters: estimatedBottomElevation,
            confidence: min(1.0, win.score * 1.25),
            timestamp: timestamp
        )
        lastPose = pose

        let deg = Int(round((alignedAxis * 180.0 / .pi).truncatingRemainder(dividingBy: 180)))
        let diag = TrackingDiagnostics(
            statusText: isLifted ? "Head lifted — paused" : "Locked · \(Int(round(win.pca.majorExtent * 100)))×\(Int(round(win.pca.minorExtent * 100))) cm · \(deg)°",
            isLocked: true,
            isLifted: isLifted,
            confidence: pose.confidence,
            detectedMajorCm: win.pca.majorExtent * 100,
            detectedMinorCm: win.pca.minorExtent * 100,
            yawDegrees: alignedAxis * 180.0 / .pi
        )
        return HeadDetectionResult(pose: pose, diagnostics: diag)
    }

    private func handleMissedFrame() -> HeadDetectionResult? {
        missedFrames += 1
        if missedFrames > 12 {
            velocity = FloorPoint(0, 0)
        }
        return nil
    }
}

import Foundation
import CoreGraphics
import CoreVideo
@preconcurrency import Vision
import simd

/// Pure kinematics helper for a swivel-neck vacuum head (like a ball-joint brush nozzle).
public enum SwivelKinematics {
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
        let travelYaw = atan2(-dx / dist, dz / dist)
        let alignedTravelYaw = PolygonMath.alignUndirectedAxis(travelYaw, near: currentYaw)
        let targetYaw = PolygonMath.lerpAngle(from: wandYaw, to: alignedTravelYaw, t: resp)
        let blend = min(1.0, dist / 0.06) * 0.65 + 0.12
        return PolygonMath.lerpAngle(from: currentYaw, to: targetYaw, t: blend)
    }
}

/// Pure ground-plane geometry math converting a user-drawn screen box (whose 4 corners are raycast
/// onto `y = floorY`) into exact real-world vacuum head dimensions, center, and yaw.
public enum BoxGeometryProjector {
    /// Intersects a 3D world ray `(origin, direction)` with the horizontal plane `y = floorY`.
    public static func intersectFloor(
        origin: SIMD3<Float>,
        direction: SIMD3<Float>,
        floorY: Float,
        minDistance: Float = 0.15,
        maxDistance: Float = 6.0
    ) -> FloorPoint? {
        guard direction.y < -0.04 else { return nil }
        let t = (floorY - origin.y) / direction.y
        guard t.isFinite, t >= minDistance, t <= maxDistance else { return nil }
        let hit = origin + direction * t
        return FloorPoint(hit.x, hit.z)
    }

    /// Computes exact `(center, widthMeters, depthMeters, yawRadians)` from the 4 floor-projected
    /// corners `[topLeft, topRight, bottomRight, bottomLeft]` of a screen-drawn rectangle.
    /// Automatically assigns the longer physical span to `widthMeters` (wide brush edge along local `X`).
    public static func measureFootprint(
        topLeft: FloorPoint,
        topRight: FloorPoint,
        bottomRight: FloorPoint,
        bottomLeft: FloorPoint
    ) -> (center: FloorPoint, widthMeters: Float, depthMeters: Float, yawRadians: Float)? {
        let center = FloorPoint(
            (topLeft.x + topRight.x + bottomRight.x + bottomLeft.x) * 0.25,
            (topLeft.z + topRight.z + bottomRight.z + bottomLeft.z) * 0.25
        )
        let horizVec = FloorPoint(
            ((topRight.x - topLeft.x) + (bottomRight.x - bottomLeft.x)) * 0.5,
            ((topRight.z - topLeft.z) + (bottomRight.z - bottomLeft.z)) * 0.5
        )
        let vertVec = FloorPoint(
            ((bottomLeft.x - topLeft.x) + (bottomRight.x - topRight.x)) * 0.5,
            ((bottomLeft.z - topLeft.z) + (bottomRight.z - topRight.z)) * 0.5
        )

        let horizLen = horizVec.length()
        let vertLen = vertVec.length()
        guard horizLen > 0.02, vertLen > 0.02, horizLen < 1.5, vertLen < 1.5 else { return nil }

        // Keep wide brush edge along local X (`widthMeters >= depthMeters`).
        if horizLen >= vertLen {
            let yaw = atan2(horizVec.z, horizVec.x)
            return (
                center: center,
                widthMeters: max(0.03, min(0.80, horizLen)),
                depthMeters: max(0.025, min(0.45, vertLen)),
                yawRadians: PolygonMath.normalizeAngle(yaw)
            )
        } else {
            let yaw = atan2(vertVec.z, vertVec.x)
            return (
                center: center,
                widthMeters: max(0.03, min(0.80, vertLen)),
                depthMeters: max(0.025, min(0.45, horizLen)),
                yawRadians: PolygonMath.normalizeAngle(yaw)
            )
        }
    }

    /// Converts a normalized rect from `sourceTransform` into an axis-aligned bounding box by mapping all 4 corners
    /// (safe under 90° portrait/landscape rotations and aspect-fill cropping).
    public static func mapNormalizedRect(_ rect: CGRect, using transform: CGAffineTransform) -> CGRect {
        let corners = [
            CGPoint(x: rect.minX, y: rect.minY).applying(transform),
            CGPoint(x: rect.maxX, y: rect.minY).applying(transform),
            CGPoint(x: rect.maxX, y: rect.maxY).applying(transform),
            CGPoint(x: rect.minX, y: rect.maxY).applying(transform)
        ]
        let xs = corners.map(\.x)
        let ys = corners.map(\.y)
        guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else {
            return rect
        }
        return CGRect(
            x: max(0, min(1, minX)),
            y: max(0, min(1, minY)),
            width: max(0.01, min(1, maxX) - max(0, minX)),
            height: max(0.01, min(1, maxY) - max(0, minY))
        )
    }

    /// Converts raw top-left normalized image rect to Vision bottom-left normalized rect (`orientation: .up`).
    public static func rawTopLeftToVisionBottomLeft(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: 1.0 - rect.maxY, width: rect.width, height: rect.height)
    }

    /// Converts Vision bottom-left normalized rect back to raw top-left normalized image rect.
    public static func visionBottomLeftToRawTopLeft(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: 1.0 - rect.maxY, width: rect.width, height: rect.height)
    }
}

/// Extracted frame result from the background tracker.
public struct HeadDetectionResult: Sendable {
    public let pose: HeadPose2D
    public let diagnostics: TrackingDiagnostics
    /// Tracked bounding box in normalized **raw image** top-left coords (mapped to screen in UI).
    public let trackedRawImageRect: CGRect?
}

/// Hybrid vacuum-head tracker driven directly by the box the user draws on screen:
/// 1. Tracks that exact screen region across frames with Apple Vision `VNTrackObjectRequest` (`.accurate`).
/// 2. Projects the tracked box center onto the locked `y = floorY` plane via camera intrinsics.
/// 3. Computes exact world-space rotation (yaw) via **LiDAR floor-elevation 2D PCA strictly inside
///    the tracked box** (so it cannot jump to clutter across the room!), falling back gracefully
///    to travel-perpendicular swivel kinematics when motion-blurred or partially occluded.
public final class BoxObjectTracker: @unchecked Sendable {
    private var sequenceHandler = VNSequenceRequestHandler()
    private var trackingRequest: VNTrackObjectRequest?
    private var lastPose: HeadPose2D?
    private var smoothedYaw: Float?
    private var consecutiveLowConf: Int = 0

    public init() {}

    public func reset() {
        sequenceHandler = VNSequenceRequestHandler()
        trackingRequest = nil
        lastPose = nil
        smoothedYaw = nil
        consecutiveLowConf = 0
    }

    /// Seeds tracking with a Vision bottom-left normalized rect in raw `capturedImage` coordinates (`orientation: .up`).
    public func seed(visionRect: CGRect, initialPose: HeadPose2D) {
        sequenceHandler = VNSequenceRequestHandler()
        let obs = VNDetectedObjectObservation(boundingBox: visionRect)
        let req = VNTrackObjectRequest(detectedObjectObservation: obs)
        req.trackingLevel = .accurate
        trackingRequest = req
        lastPose = initialPose
        smoothedYaw = initialPose.yawRadians
        consecutiveLowConf = 0
    }

    public func processFrame(
        colorBuffer: CVPixelBuffer,
        depthBuffer: CVPixelBuffer?,
        confidenceBuffer: CVPixelBuffer?,
        cameraTransform: simd_float4x4,
        intrinsics: simd_float3x3,
        imageResolution: CGSize,
        floorY: Float,
        footprint: HeadFootprint,
        timestamp: TimeInterval
    ) -> HeadDetectionResult? {
        guard let request = trackingRequest else { return nil }

        // 1. Run Apple Vision visual object tracking on the raw camera image (`orientation: .up`).
        do {
            try sequenceHandler.perform([request], on: colorBuffer, orientation: .up)
        } catch {
            consecutiveLowConf += 1
            return nil
        }

        guard let result = request.results?.first as? VNDetectedObjectObservation else {
            consecutiveLowConf += 1
            return nil
        }

        // Feed the updated observation into the next frame request.
        request.inputObservation = result

        let visionConf = Float(result.confidence)
        if visionConf < 0.25 {
            consecutiveLowConf += 1
            if consecutiveLowConf > 15 {
                trackingRequest = nil
            }
            return nil
        }
        consecutiveLowConf = 0

        let rawRect = BoxGeometryProjector.visionBottomLeftToRawTopLeft(result.boundingBox)

        // 2. Ray-project the tracked box center directly onto the locked horizontal floor plane `y = floorY`.
        let imgW = Float(max(1.0, imageResolution.width))
        let imgH = Float(max(1.0, imageResolution.height))
        let cx = intrinsics.columns.2.x
        let cy = intrinsics.columns.2.y
        let fx = intrinsics.columns.0.x
        let fy = intrinsics.columns.1.y
        guard fx > 1, fy > 1 else { return nil }

        let centerPxX = Float(rawRect.midX) * imgW
        let centerPxY = Float(rawRect.midY) * imgH

        let rayCam = SIMD3<Float>(
            (centerPxX - cx) / fx,
            -((centerPxY - cy) / fy),
            -1.0
        )
        let origin = SIMD3<Float>(cameraTransform.columns.3.x, cameraTransform.columns.3.y, cameraTransform.columns.3.z)
        let worldDir = SIMD3<Float>(
            cameraTransform.columns.0.x * rayCam.x + cameraTransform.columns.1.x * rayCam.y + cameraTransform.columns.2.x * rayCam.z,
            cameraTransform.columns.0.y * rayCam.x + cameraTransform.columns.1.y * rayCam.y + cameraTransform.columns.2.y * rayCam.z,
            cameraTransform.columns.0.z * rayCam.x + cameraTransform.columns.1.z * rayCam.y + cameraTransform.columns.2.z * rayCam.z
        )

        guard let rawCenter = BoxGeometryProjector.intersectFloor(origin: origin, direction: worldDir, floorY: floorY, minDistance: 0.12, maxDistance: 5.0) else {
            return nil
        }

        // Light adaptive EMA smoothing to eliminate sub-pixel tremor while keeping fast pushes snappy.
        let smoothedCenter: FloorPoint
        if let prev = lastPose {
            let moveDist = prev.center.distance(to: rawCenter)
            let alpha = min(0.80, max(0.30, moveDist / 0.12))
            smoothedCenter = FloorPoint.lerp(prev.center, rawCenter, t: alpha)
        } else {
            smoothedCenter = rawCenter
        }

        // 3. Determine exact head rotation (yaw) using LiDAR depth points strictly INSIDE the tracked box.
        var yawSource = "Box"
        var finalYaw = smoothedYaw ?? 0
        var detectedMajCm = footprint.widthMeters * 100
        var detectedMinCm = footprint.depthMeters * 100

        if let depthBuffer,
           let pca = extractBoxPCA(
               depthBuffer: depthBuffer,
               confidenceBuffer: confidenceBuffer,
               rawBox: rawRect,
               cameraTransform: cameraTransform,
               intrinsics: intrinsics,
               imageResolution: imageResolution,
               floorY: floorY,
               expectedRadius: max(footprint.widthMeters, footprint.depthMeters) * 0.85
           ) {
            detectedMajCm = pca.majorExtent * 100
            detectedMinCm = pca.minorExtent * 100
            if pca.elongationRatio > 1.25 {
                let aligned = PolygonMath.alignUndirectedAxis(pca.majorAxisAngle, near: finalYaw)
                let trust = max(0.18, min(0.75, (pca.elongationRatio - 1.15) / 1.4))
                finalYaw = PolygonMath.lerpAngle(from: finalYaw, to: aligned, t: trust)
                yawSource = "Box+LiDAR"
            } else {
                // Near-square top-down silhouette: fall back smoothly to travel direction.
                finalYaw = SwivelKinematics.updateYaw(
                    currentYaw: finalYaw,
                    prevCenter: lastPose?.center,
                    newCenter: smoothedCenter,
                    wandYaw: finalYaw,
                    swivelResponsiveness: 0.75
                )
            }
        } else {
            // Non-LiDAR or blurred frame: swivel kinematics keeps angle realistic along travel!
            finalYaw = SwivelKinematics.updateYaw(
                currentYaw: finalYaw,
                prevCenter: lastPose?.center,
                newCenter: smoothedCenter,
                wandYaw: finalYaw,
                swivelResponsiveness: 0.80
            )
        }

        smoothedYaw = finalYaw
        let pose = HeadPose2D(
            center: smoothedCenter,
            yawRadians: finalYaw,
            elevationMeters: 0,
            confidence: visionConf,
            timestamp: timestamp
        )
        lastPose = pose

        let deg = Int(round((finalYaw * 180.0 / .pi).truncatingRemainder(dividingBy: 180)))
        let diag = TrackingDiagnostics(
            statusText: "\(yawSource) · \(Int(round(visionConf * 100)))% · \(deg)°",
            isLocked: true,
            isLifted: false,
            confidence: visionConf,
            detectedMajorCm: detectedMajCm,
            detectedMinorCm: detectedMinCm,
            yawDegrees: finalYaw * 180.0 / .pi
        )
        return HeadDetectionResult(pose: pose, diagnostics: diag, trackedRawImageRect: rawRect)
    }

    private func extractBoxPCA(
        depthBuffer: CVPixelBuffer,
        confidenceBuffer: CVPixelBuffer?,
        rawBox: CGRect,
        cameraTransform: simd_float4x4,
        intrinsics: simd_float3x3,
        imageResolution: CGSize,
        floorY: Float,
        expectedRadius: Float
    ) -> PolygonMath.PCAResult? {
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

        let dW = CVPixelBufferGetWidth(depthBuffer)
        let dH = CVPixelBufferGetHeight(depthBuffer)
        let dRowBytes = CVPixelBufferGetBytesPerRow(depthBuffer)
        guard let dBase = CVPixelBufferGetBaseAddress(depthBuffer), dW > 8, dH > 8 else { return nil }

        let cBase = confidenceBuffer.flatMap { CVPixelBufferGetBaseAddress($0) }
        let cRowBytes = confidenceBuffer.map { CVPixelBufferGetBytesPerRow($0) } ?? 0

        let resW = Float(max(1.0, imageResolution.width))
        let resH = Float(max(1.0, imageResolution.height))
        let sx = Float(dW) / resW
        let sy = Float(dH) / resH
        let fx = intrinsics.columns.0.x * sx
        let fy = intrinsics.columns.1.y * sy
        let cx = intrinsics.columns.2.x * sx
        let cy = intrinsics.columns.2.y * sy
        guard fx > 1, fy > 1 else { return nil }

        // Expand slightly around the tracked screen box so tilted corners remain included.
        let padX = rawBox.width * 0.15
        let padY = rawBox.height * 0.15
        let x0 = max(0, Int(floor((rawBox.minX - padX) * CGFloat(dW))))
        let x1 = min(dW - 1, Int(ceil((rawBox.maxX + padX) * CGFloat(dW))))
        let y0 = max(0, Int(floor((rawBox.minY - padY) * CGFloat(dH))))
        let y1 = min(dH - 1, Int(ceil((rawBox.maxY + padY) * CGFloat(dH))))
        guard x1 > x0, y1 > y0 else { return nil }

        var pts: [FloorPoint] = []
        pts.reserveCapacity(128)

        for dy in y0...y1 {
            let depthRow = dBase.advanced(by: dy * dRowBytes).assumingMemoryBound(to: Float32.self)
            let confRow = cBase?.advanced(by: dy * cRowBytes).assumingMemoryBound(to: UInt8.self)
            for dx in x0...x1 {
                if let confRow, confRow[dx] < 1 { continue }
                let depth = depthRow[dx]
                if !depth.isFinite || depth < 0.18 || depth > 3.5 { continue }

                let xCam = (Float(dx) - cx) * depth / fx
                let yCam = -((Float(dy) - cy) * depth / fy)
                let zCam = -depth
                let world = cameraTransform * SIMD4<Float>(xCam, yCam, zCam, 1.0)
                let h = world.y - floorY
                if h >= 0.012 && h <= 0.18 {
                    pts.append(FloorPoint(world.x, world.z))
                }
            }
        }

        guard pts.count >= 6 else { return nil }
        let roughCenter = PolygonMath.centroid(pts)
        // Reject any wand/wall outlier far from the core cluster.
        let inliers = pts.filter { $0.distance(to: roughCenter) <= expectedRadius }
        guard inliers.count >= 6 else { return nil }
        return PolygonMath.computePCA(inliers)
    }
}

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
    /// Tracked search box in normalized **raw image** top-left coords.
    public let trackedRawImageRect: CGRect?
    /// Exact 4 world-space floor corners of the pixel-contrast oriented rectangle (for perspective-exact HUD quad).
    public let worldQuadCorners: [FloorPoint]?
}

/// Hybrid vacuum-head tracker driven directly by the box the user draws on screen:
/// 1. Keeps the coarse search window riding smoothly with `VNTrackObjectRequest` (`.accurate`).
/// 2. Re-locks tightly onto the vacuum head's **exact pixel-contrast rectangle** inside that window
///    every frame using `ContrastHeadDetector` + the locked foreground YCbCr color signature.
/// 3. Computes exact world-space position AND **rotation (yaw)** via rotating-calipers on the
///    ground-plane-projected contrast mask (falling back to swivel kinematics on heavy motion blur).
public final class BoxObjectTracker: @unchecked Sendable {
    private var sequenceHandler = VNSequenceRequestHandler()
    private var trackingRequest: VNTrackObjectRequest?
    private var lastPose: HeadPose2D?
    private var smoothedYaw: Float?
    private var referenceHeadYCbCr: [Float]?
    private var consecutiveLowConf: Int = 0

    public init() {}

    public func reset() {
        sequenceHandler = VNSequenceRequestHandler()
        trackingRequest = nil
        lastPose = nil
        smoothedYaw = nil
        referenceHeadYCbCr = nil
        consecutiveLowConf = 0
    }

    /// Seeds tracking with a Vision bottom-left normalized rect in raw `capturedImage` coordinates (`orientation: .up`),
    /// initial floor pose, and optional locked YCbCr head color signature from the contrast snap.
    public func seed(visionRect: CGRect, initialPose: HeadPose2D, referenceHeadYCbCr: [Float]? = nil) {
        sequenceHandler = VNSequenceRequestHandler()
        let obs = VNDetectedObjectObservation(boundingBox: visionRect)
        let req = VNTrackObjectRequest(detectedObjectObservation: obs)
        req.trackingLevel = .accurate
        trackingRequest = req
        lastPose = initialPose
        smoothedYaw = initialPose.yawRadians
        self.referenceHeadYCbCr = referenceHeadYCbCr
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
        contrastSensitivity: Float = 0.5,
        timestamp: TimeInterval
    ) -> HeadDetectionResult? {
        guard let request = trackingRequest else { return nil }

        // 1. Run Apple Vision visual tracking to follow fast translation across frames.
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

        request.inputObservation = result

        let visionConf = Float(result.confidence)
        if visionConf < 0.20 {
            consecutiveLowConf += 1
            if consecutiveLowConf > 15 {
                trackingRequest = nil
            }
            return nil
        }
        consecutiveLowConf = 0

        let rawRect = BoxGeometryProjector.visionBottomLeftToRawTopLeft(result.boundingBox)

        // 2. Primary lock: snap tightly onto the vacuum head's rotated rectangle by **pixel contrast** inside the search box!
        if let contrastHit = ContrastHeadDetector.detect(
            colorBuffer: colorBuffer,
            rawRect: rawRect,
            cameraTransform: cameraTransform,
            intrinsics: intrinsics,
            imageResolution: imageResolution,
            floorY: floorY,
            referenceHeadYCbCr: referenceHeadYCbCr,
            sensitivity: contrastSensitivity,
            gridResolution: 84
        ) {
            let rect = contrastHit.orientedRect
            let smoothedCenter: FloorPoint
            if let prev = lastPose {
                let moveDist = prev.center.distance(to: rect.center)
                let alpha = min(0.82, max(0.32, moveDist / 0.12))
                smoothedCenter = FloorPoint.lerp(prev.center, rect.center, t: alpha)
            } else {
                smoothedCenter = rect.center
            }

            // Smooth undirected angle (prevents 180° flips while staying snappy on 90°/45° turns!).
            let rawYaw = rect.yawRadians
            let finalYaw: Float
            if let prevYaw = smoothedYaw {
                let aligned = PolygonMath.alignUndirectedAxis(rawYaw, near: prevYaw)
                let aspectRatio = max(1.0, rect.width / max(0.02, rect.depth))
                let trust = max(0.28, min(0.85, (aspectRatio - 1.15) / 1.35))
                finalYaw = PolygonMath.lerpAngle(from: prevYaw, to: aligned, t: trust)
            } else {
                finalYaw = rawYaw
            }

            // Slowly adapt reference head color for lighting changes across rooms.
            if let old = referenceHeadYCbCr, old.count == 3, contrastHit.confidence > 0.65 {
                referenceHeadYCbCr = [
                    old[0] * 0.94 + contrastHit.foregroundYCbCr[0] * 0.06,
                    old[1] * 0.94 + contrastHit.foregroundYCbCr[1] * 0.06,
                    old[2] * 0.94 + contrastHit.foregroundYCbCr[2] * 0.06
                ]
            }

            smoothedYaw = finalYaw
            let pose = HeadPose2D(
                center: smoothedCenter,
                yawRadians: finalYaw,
                elevationMeters: 0,
                confidence: contrastHit.confidence,
                timestamp: timestamp
            )
            lastPose = pose

            // Reconstruct clean 4 corners using the smoothed pose + locked footprint dimensions so HUD never jitters!
            let displayCorners = pose.worldPolygon(for: HeadFootprint(
                widthMeters: footprint.widthMeters,
                depthMeters: footprint.depthMeters,
                suctionWidthRatio: 1.0,
                suctionDepthRatio: 1.0,
                shapeKind: .rectangle
            ))

            let deg = Int(round((finalYaw * 180.0 / .pi).truncatingRemainder(dividingBy: 180)))
            let diag = TrackingDiagnostics(
                statusText: "Contrast · \(Int(round(contrastHit.confidence * 100)))% · \(deg)°",
                isLocked: true,
                isLifted: false,
                confidence: contrastHit.confidence,
                detectedMajorCm: rect.width * 100,
                detectedMinorCm: rect.depth * 100,
                yawDegrees: finalYaw * 180.0 / .pi
            )
            return HeadDetectionResult(
                pose: pose,
                diagnostics: diag,
                trackedRawImageRect: rawRect,
                worldQuadCorners: displayCorners
            )
        }

        // 3. Motion-blur / low-contrast fallback: project Vision box center onto `floorY` + swivel kinematics.
        let imgW = Float(max(1.0, imageResolution.width))
        let imgH = Float(max(1.0, imageResolution.height))
        let cx = intrinsics.columns.2.x
        let cy = intrinsics.columns.2.y
        let fx = intrinsics.columns.0.x
        let fy = intrinsics.columns.1.y
        guard fx > 1, fy > 1 else { return nil }

        let centerPxX = Float(rawRect.midX) * imgW
        let centerPxY = Float(rawRect.midY) * imgH
        let rayCam = SIMD3<Float>((centerPxX - cx) / fx, -((centerPxY - cy) / fy), -1.0)
        let origin = SIMD3<Float>(cameraTransform.columns.3.x, cameraTransform.columns.3.y, cameraTransform.columns.3.z)
        let worldDir = SIMD3<Float>(
            cameraTransform.columns.0.x * rayCam.x + cameraTransform.columns.1.x * rayCam.y + cameraTransform.columns.2.x * rayCam.z,
            cameraTransform.columns.0.y * rayCam.x + cameraTransform.columns.1.y * rayCam.y + cameraTransform.columns.2.y * rayCam.z,
            cameraTransform.columns.0.z * rayCam.x + cameraTransform.columns.1.z * rayCam.y + cameraTransform.columns.2.z * rayCam.z
        )
        guard let rawCenter = BoxGeometryProjector.intersectFloor(origin: origin, direction: worldDir, floorY: floorY, minDistance: 0.12, maxDistance: 5.0) else {
            return nil
        }

        let smoothedCenter = lastPose.map { FloorPoint.lerp($0.center, rawCenter, t: 0.45) } ?? rawCenter
        let finalYaw = SwivelKinematics.updateYaw(
            currentYaw: smoothedYaw ?? 0,
            prevCenter: lastPose?.center,
            newCenter: smoothedCenter,
            wandYaw: smoothedYaw ?? 0,
            swivelResponsiveness: 0.80
        )
        smoothedYaw = finalYaw
        let pose = HeadPose2D(center: smoothedCenter, yawRadians: finalYaw, elevationMeters: 0, confidence: visionConf * 0.7, timestamp: timestamp)
        lastPose = pose

        let displayCorners = pose.worldPolygon(for: HeadFootprint(
            widthMeters: footprint.widthMeters,
            depthMeters: footprint.depthMeters,
            suctionWidthRatio: 1.0,
            suctionDepthRatio: 1.0,
            shapeKind: .rectangle
        ))
        let deg = Int(round((finalYaw * 180.0 / .pi).truncatingRemainder(dividingBy: 180)))
        let diag = TrackingDiagnostics(
            statusText: "Follow · \(Int(round(visionConf * 100)))% · \(deg)°",
            isLocked: true,
            isLifted: false,
            confidence: pose.confidence,
            detectedMajorCm: footprint.widthMeters * 100,
            detectedMinorCm: footprint.depthMeters * 100,
            yawDegrees: finalYaw * 180.0 / .pi
        )
        return HeadDetectionResult(pose: pose, diagnostics: diag, trackedRawImageRect: rawRect, worldQuadCorners: displayCorners)
    }
}

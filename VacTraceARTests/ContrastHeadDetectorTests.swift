import Foundation
import Testing
import simd
import CoreGraphics
@testable import VacTraceAR

struct ContrastHeadDetectorTests {
    /// Camera looking straight down (`-Y`) from 1.0 m above `floorY = 0.0`, mapping world `(x, z)` cleanly.
    private func overheadCamera() -> (transform: simd_float4x4, intrinsics: simd_float3x3, resolution: CGSize) {
        // Camera space: +X right, +Y up, -Z forward.
        // Rotating -90° around X puts camera forward (-Z) pointing straight down (-Y)!
        // col0 = (1, 0, 0), col1 = (0, 0, -1), col2 = (0, 1, 0), col3 = (0, 1.0, 0)
        let transform = simd_float4x4(
            SIMD4<Float>(1, 0, 0, 0),
            SIMD4<Float>(0, 0, -1, 0),
            SIMD4<Float>(0, 1, 0, 0),
            SIMD4<Float>(0, 1.0, 0, 1)
        )
        let res = CGSize(width: 1000, height: 1000)
        let intrinsics = simd_float3x3(
            SIMD3<Float>(1000, 0, 0),
            SIMD3<Float>(0, 1000, 0),
            SIMD3<Float>(500, 500, 1)
        )
        return (transform, intrinsics, res)
    }

    /// Renders a synthetic YCbCr patch of an oriented rectangular vacuum head on a textured floor.
    private func renderSyntheticPatch(
        gw: Int = 96,
        gh: Int = 96,
        roi: CGRect,
        headCenter: FloorPoint,
        headWidth: Float,
        headDepth: Float,
        headYaw: Float,
        bgYCbCr: (Float, Float, Float),
        fgYCbCr: (Float, Float, Float),
        addNoise: Bool = true,
        addWandStalk: Bool = false
    ) -> (y: [Float], cb: [Float], cr: [Float]) {
        let count = gw * gh
        var y = [Float](repeating: bgYCbCr.0, count: count)
        var cb = [Float](repeating: bgYCbCr.1, count: count)
        var cr = [Float](repeating: bgYCbCr.2, count: count)
        let c = cos(-headYaw), s = sin(-headYaw)
        let hw = headWidth * 0.5, hd = headDepth * 0.5

        for gy in 0..<gh {
            let vNorm = Float(roi.minY + (CGFloat(gy) + 0.5) / CGFloat(gh) * roi.height)
            // With overhead camera above, image `y` maps along world `+Z`.
            let wz = vNorm - 0.5
            for gx in 0..<gw {
                let uNorm = Float(roi.minX + (CGFloat(gx) + 0.5) / CGFloat(gw) * roi.width)
                let wx = uNorm - 0.5
                let idx = gy * gw + gx

                let dx = wx - headCenter.x
                let dz = wz - headCenter.z
                let lx = dx * c - dz * s
                let lz = dx * s + dz * c

                let inHead = abs(lx) <= hw && abs(lz) <= hd
                let inStalk = addWandStalk && abs(lx) <= 0.012 && lz > hd && lz < hd + 0.14
                if inHead || inStalk {
                    y[idx] = fgYCbCr.0
                    cb[idx] = fgYCbCr.1
                    cr[idx] = fgYCbCr.2
                } else if addNoise {
                    // Subtle repeating floor grain ±4 luma
                    let grain = Float(((gx * 17 + gy * 31) % 9) - 4)
                    y[idx] = max(0, min(255, bgYCbCr.0 + grain))
                }
            }
        }
        return (y, cb, cr)
    }

    @Test func detectsRotatedDarkHeadOnLightFloorAndRecoversYaw() {
        let cam = overheadCamera()
        let roi = CGRect(x: 0.20, y: 0.20, width: 0.60, height: 0.60)
        let targetYaw: Float = 32 * .pi / 180
        let patch = renderSyntheticPatch(
            roi: roi,
            headCenter: FloorPoint(0.01, -0.01),
            headWidth: 0.30,
            headDepth: 0.10,
            headYaw: targetYaw,
            bgYCbCr: (210, 128, 128),
            fgYCbCr: (36, 128, 128),
            addNoise: true,
            addWandStalk: true
        )

        let hit = ContrastHeadDetector.detectFromPatch(
            yPatch: patch.y, cbPatch: patch.cb, crPatch: patch.cr,
            width: 96, height: 96, roiNormalized: roi,
            cameraTransform: cam.transform, intrinsics: cam.intrinsics,
            imageResolution: cam.resolution, floorY: 0.0, sensitivity: 0.5
        )
        #expect(hit != nil)
        guard let hit else { return }

        let alignedYaw = PolygonMath.alignUndirectedAxis(hit.orientedRect.yawRadians, near: targetYaw)
        let errDeg = abs(alignedYaw - targetYaw) * 180 / .pi
        #expect(errDeg < 5.0)
        #expect(hit.orientedRect.width > 0.24 && hit.orientedRect.width < 0.36)
        #expect(hit.orientedRect.depth > 0.07 && hit.orientedRect.depth < 0.16)
        #expect(hit.confidence > 0.6)
    }

    @Test func detects90DegreeSidewaysHead() {
        let cam = overheadCamera()
        let roi = CGRect(x: 0.20, y: 0.20, width: 0.60, height: 0.60)
        let targetYaw: Float = .pi * 0.5
        let patch = renderSyntheticPatch(
            roi: roi,
            headCenter: FloorPoint(0, 0),
            headWidth: 0.28,
            headDepth: 0.09,
            headYaw: targetYaw,
            bgYCbCr: (195, 128, 128),
            fgYCbCr: (40, 128, 128)
        )

        let hit = ContrastHeadDetector.detectFromPatch(
            yPatch: patch.y, cbPatch: patch.cb, crPatch: patch.cr,
            width: 96, height: 96, roiNormalized: roi,
            cameraTransform: cam.transform, intrinsics: cam.intrinsics,
            imageResolution: cam.resolution, floorY: 0.0
        )
        #expect(hit != nil)
        guard let hit else { return }
        let aligned = PolygonMath.alignUndirectedAxis(hit.orientedRect.yawRadians, near: targetYaw)
        #expect(abs(aligned - targetYaw) * 180 / .pi < 4.0)
    }

    @Test func detectsEqualLuminanceColorContrastHead() {
        let cam = overheadCamera()
        let roi = CGRect(x: 0.20, y: 0.20, width: 0.60, height: 0.60)
        // Same brightness Y=135, distinct red/blue chroma!
        let targetYaw: Float = -22 * .pi / 180
        let patch = renderSyntheticPatch(
            roi: roi,
            headCenter: FloorPoint(0, 0),
            headWidth: 0.28,
            headDepth: 0.10,
            headYaw: targetYaw,
            bgYCbCr: (135, 128, 128),
            fgYCbCr: (135, 95, 185)
        )

        let hit = ContrastHeadDetector.detectFromPatch(
            yPatch: patch.y, cbPatch: patch.cb, crPatch: patch.cr,
            width: 96, height: 96, roiNormalized: roi,
            cameraTransform: cam.transform, intrinsics: cam.intrinsics,
            imageResolution: cam.resolution, floorY: 0.0
        )
        #expect(hit != nil)
        guard let hit else { return }
        let aligned = PolygonMath.alignUndirectedAxis(hit.orientedRect.yawRadians, near: targetYaw)
        #expect(abs(aligned - targetYaw) * 180 / .pi < 5.0)
    }

    @Test func detectsLightHeadOnDarkCarpet() {
        let cam = overheadCamera()
        let roi = CGRect(x: 0.20, y: 0.20, width: 0.60, height: 0.60)
        let targetYaw: Float = 15 * .pi / 180
        let patch = renderSyntheticPatch(
            roi: roi,
            headCenter: FloorPoint(0, 0),
            headWidth: 0.28,
            headDepth: 0.10,
            headYaw: targetYaw,
            bgYCbCr: (35, 128, 128),
            fgYCbCr: (220, 128, 128)
        )

        let hit = ContrastHeadDetector.detectFromPatch(
            yPatch: patch.y, cbPatch: patch.cb, crPatch: patch.cr,
            width: 96, height: 96, roiNormalized: roi,
            cameraTransform: cam.transform, intrinsics: cam.intrinsics,
            imageResolution: cam.resolution, floorY: 0.0
        )
        #expect(hit != nil)
        guard let hit else { return }
        let aligned = PolygonMath.alignUndirectedAxis(hit.orientedRect.yawRadians, near: targetYaw)
        #expect(abs(aligned - targetYaw) * 180 / .pi < 4.0)
    }
}

import Foundation
import Testing
@testable import VacTraceAR

struct PolygonMathTests {
    @Test func angleNormalizationAndShortestDelta() {
        let a = PolygonMath.normalizeAngle(3 * .pi)
        #expect(abs(abs(a) - .pi) < 1e-4)

        let delta = PolygonMath.shortestAngleDelta(from: 170 * .pi / 180, to: -170 * .pi / 180)
        #expect(abs(delta - (20 * .pi / 180)) < 1e-4)
    }

    @Test func undirectedAxisAlignmentPrevents180Flip() {
        let ref: Float = 0.2
        let flipped: Float = 0.2 + .pi
        let aligned = PolygonMath.alignUndirectedAxis(flipped, near: ref)
        #expect(abs(aligned - ref) < 1e-4)

        let negFlipped: Float = 0.2 - .pi
        let aligned2 = PolygonMath.alignUndirectedAxis(negFlipped, near: ref)
        #expect(abs(aligned2 - ref) < 1e-4)
    }

    @Test func pcaRecoversExactMajorAxisAngle() {
        // Generate an elongated rectangle (30 cm × 10 cm) rotated by +37°
        let targetDeg: Float = 37
        let theta = targetDeg * .pi / 180
        let c = cos(theta)
        let s = sin(theta)
        var pts: [FloorPoint] = []
        for ix in -7...7 {
            for iz in -2...2 {
                let lx = Float(ix) * 0.02
                let lz = Float(iz) * 0.02
                pts.append(FloorPoint(1.2 + lx * c - lz * s, -0.5 + lx * s + lz * c))
            }
        }
        let pca = PolygonMath.computePCA(pts)
        #expect(pca != nil)
        guard let pca else { return }

        let aligned = PolygonMath.alignUndirectedAxis(pca.majorAxisAngle, near: theta)
        let errDeg = abs(aligned - theta) * 180 / .pi
        #expect(errDeg < 2.5)
        #expect(pca.majorExtent > 0.24 && pca.majorExtent < 0.34)
        #expect(pca.minorExtent > 0.06 && pca.minorExtent < 0.13)
        #expect(pca.elongationRatio > 2.0)
    }

    @Test func convexHullAndPointInPolygon() {
        let pts = [
            FloorPoint(0, 0), FloorPoint(1, 0), FloorPoint(1, 1), FloorPoint(0, 1),
            FloorPoint(0.5, 0.5), FloorPoint(0.3, 0.2)
        ]
        let hull = PolygonMath.convexHull(pts)
        #expect(hull.count == 4)
        #expect(abs(abs(PolygonMath.signedArea(hull)) - 1.0) < 1e-4)
        #expect(PolygonMath.contains(point: FloorPoint(0.5, 0.5), in: hull))
        #expect(!PolygonMath.contains(point: FloorPoint(1.2, 0.5), in: hull))
    }

    @Test func canonicalizeSilhouetteNormalizesWidestAxisToX() {
        // Tall rectangle (width 10, height 30) rotated vertically should normalize to 3:1 with widest along X.
        let rect = [
            FloorPoint(0, 0), FloorPoint(10, 0), FloorPoint(10, 30), FloorPoint(0, 30)
        ]
        let res = PolygonMath.canonicalizeSilhouette(rect)
        #expect(res != nil)
        guard let res else { return }
        #expect(abs(res.aspectWidthOverDepth - 3.0) < 0.05)
        let xs = res.points.map(\.x)
        let zs = res.points.map(\.z)
        #expect(abs((xs.max()! - xs.min()!) - 1.0) < 0.05)
        #expect(abs((zs.max()! - zs.min()!) - 1.0) < 0.05)
    }
}

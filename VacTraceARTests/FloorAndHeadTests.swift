import Foundation
import Testing
import simd
@testable import VacTraceAR

struct FloorAndHeadTests {
    @Test func floorScannerRejectsElevatedTableAndLocksTrueFloor() {
        let scanner = FloorScannerModel(tileSize: 0.05)

        // Main floor at y = -1.20 m (2m × 2m)
        var floorVerts: [SIMD3<Float>] = []
        for ix in 0..<40 {
            for iz in 0..<40 {
                floorVerts.append(SIMD3<Float>(Float(ix) * 0.05, -1.20, Float(iz) * 0.05))
            }
        }
        // Table surface above at y = -0.45 m (smaller patch)
        var tableVerts: [SIMD3<Float>] = []
        for ix in 10..<22 {
            for iz in 10..<22 {
                tableVerts.append(SIMD3<Float>(Float(ix) * 0.05, -0.45, Float(iz) * 0.05))
            }
        }
        scanner.ingestFloorMeshVertices(floorVerts + tableVerts)

        let locked = scanner.bakeLockedFloor(cellSize: 0.04)
        #expect(locked != nil)
        guard let locked else { return }
        #expect(abs(locked.floorY - (-1.20)) < 0.06)
        #expect(locked.usedLiDARMesh)
        #expect(locked.estimatedAreaM2 > 3.2 && locked.estimatedAreaM2 < 4.9)
    }

    @Test func floorScannerSupportsPlaneOnlyNonLiDARFallback() {
        let scanner = FloorScannerModel()
        let plane = FloorPlaneSample(
            id: UUID(),
            centerY: -1.0,
            areaM2: 6.0,
            worldBoundary: [
                FloorPoint(0, 0), FloorPoint(3, 0), FloorPoint(3, 2), FloorPoint(0, 2)
            ]
        )
        scanner.upsertPlane(plane)

        let locked = scanner.bakeLockedFloor(cellSize: 0.04)
        #expect(locked != nil)
        guard let locked else { return }
        #expect(!locked.usedLiDARMesh)
        #expect(abs(locked.estimatedAreaM2 - 6.0) < 0.8)
    }

    @Test func swivelKinematicsFollowsTravelWithoutFlippingOnPullBack() {
        let startYaw: Float = 0.0
        // Move forward along +Z -> yaw stays near 0
        let y1 = SwivelKinematics.updateYaw(
            currentYaw: startYaw,
            prevCenter: FloorPoint(0, 0),
            newCenter: FloorPoint(0, 0.25),
            wandYaw: 0,
            swivelResponsiveness: 1.0
        )
        #expect(abs(y1) < 0.1)

        // Pull straight back along -Z -> aligns mod π so nozzle does NOT flip 180°
        let y2 = SwivelKinematics.updateYaw(
            currentYaw: y1,
            prevCenter: FloorPoint(0, 0.25),
            newCenter: FloorPoint(0, 0.0),
            wandYaw: 0,
            swivelResponsiveness: 1.0
        )
        #expect(abs(y2) < 0.1)
    }

    @Test func presetsProduceValidPositiveFootprintAreas() {
        for preset in HeadPreset.all {
            let fp = HeadFootprint(
                name: preset.name,
                widthMeters: preset.widthCm / 100.0,
                depthMeters: preset.depthCm / 100.0,
                suctionWidthRatio: preset.suctionWidthRatio,
                shapeKind: preset.shape
            )
            #expect(fp.footprintAreaSquareMeters > 0.002)
            #expect(fp.effectivePolygon.count >= 4)
            #expect(fp.maxRadiusMeters > 0.04)
        }
    }
}

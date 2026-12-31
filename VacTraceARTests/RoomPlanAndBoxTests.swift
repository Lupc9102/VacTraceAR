import Foundation
import Testing
import simd
import CoreGraphics
@testable import VacTraceAR

struct RoomPlanAndBoxTests {
    @Test func bedCutoutRemovesFloorInsideBedAndBlocksSweeps() {
        let floor = RoomFloorBoundary(
            polygon: [
                FloorPoint(-2, -2), FloorPoint(2, -2),
                FloorPoint(2, 2), FloorPoint(-2, 2)
            ],
            floorY: -1.10
        )
        // Rotated bed box resting on floor (-1.10 m)
        let bedTransform = simd_float4x4(
            SIMD4<Float>(1, 0, 0, 0),
            SIMD4<Float>(0, 1, 0, 0),
            SIMD4<Float>(0, 0, 1, 0),
            SIMD4<Float>(0.5, -0.80, -0.5, 1) // center y = -0.80, height = 0.60 => bottomY = -1.10
        )
        let proj = RoomPlanFloorBuilder.projectBoxToFloor(dimensions: SIMD3<Float>(1.6, 0.6, 2.0), transform: bedTransform)
        let bed = RoomObstacleFootprint(label: "Bed", polygon: proj.polygon, bottomY: proj.bottomY, topY: proj.topY)

        guard let locked = RoomPlanFloorBuilder.bake(floors: [floor], obstacles: [bed], cellSize: 0.04) else {
            Issue.record("Expected valid locked floor")
            return
        }

        let grid = locked.grid
        // Inside the bed footprint MUST be 0 (cut out — NOT painted blue, NOT swept through!)
        #expect(grid.cellValue(at: FloorPoint(0.5, -0.5)) == 0)
        // Outside the bed MUST be uncovered floor (1)
        #expect(grid.cellValue(at: FloorPoint(-1.2, 0.5)) == 1)

        // Sweep directly across the bed center — bed interior MUST stay 0!
        let head = HeadFootprint(widthMeters: 0.28, depthMeters: 0.10, suctionWidthRatio: 1.0, shapeKind: .rectangle)
        for i in 0...20 {
            let x = Float(-1.5) + Float(i) * 0.15
            grid.applyPose(HeadPose2D(center: FloorPoint(x, -0.5), yawRadians: 0, timestamp: Double(i) * 0.05), footprint: head)
        }
        #expect(grid.cellValue(at: FloorPoint(0.5, -0.5)) == 0)
        #expect(grid.cellValue(at: FloorPoint(-1.0, -0.5)) >= 2)
    }

    @Test func wallMountedTVIsNotCutOutFromFloor() {
        let floor = RoomFloorBoundary(
            polygon: [FloorPoint(-2, -2), FloorPoint(2, -2), FloorPoint(2, 2), FloorPoint(-2, 2)],
            floorY: -1.10
        )
        // TV hanging at y = 0.0 (bottomY = -0.35 -> 0.75 m above floor!)
        let tv = RoomObstacleFootprint(
            label: "TV",
            polygon: [FloorPoint(-0.5, -1.9), FloorPoint(0.5, -1.9), FloorPoint(0.5, -1.7), FloorPoint(-0.5, -1.7)],
            bottomY: -0.35,
            topY: 0.35
        )
        let locked = RoomPlanFloorBuilder.bake(floors: [floor], obstacles: [tv], cellSize: 0.04)
        #expect(locked?.grid.cellValue(at: FloorPoint(0, -1.8)) == 1)
    }

    @Test func diningTableToggleIncludesOrExcludesTable() {
        let floor = RoomFloorBoundary(
            polygon: [FloorPoint(-2, -2), FloorPoint(2, -2), FloorPoint(2, 2), FloorPoint(-2, 2)],
            floorY: 0
        )
        let table = RoomObstacleFootprint(
            label: "Table",
            polygon: [FloorPoint(-0.5, -0.5), FloorPoint(0.5, -0.5), FloorPoint(0.5, 0.5), FloorPoint(-0.5, 0.5)],
            bottomY: 0,
            topY: 0.75,
            isMovableDining: true
        )
        let included = RoomPlanFloorBuilder.bake(floors: [floor], obstacles: [table], excludeMovableTablesAndChairs: false, cellSize: 0.04)
        let excluded = RoomPlanFloorBuilder.bake(floors: [floor], obstacles: [table], excludeMovableTablesAndChairs: true, cellSize: 0.04)

        #expect(included?.grid.cellValue(at: FloorPoint(0, 0)) == 1)
        #expect(excluded?.grid.cellValue(at: FloorPoint(0, 0)) == 0)
    }

    @Test func renderRGBASatisfiesPremultipliedAlphaAndTranslucentBlue() {
        let grid = CoverageGrid.rectangular(minX: -0.5, minZ: -0.5, widthMeters: 1.0, depthMeters: 1.0, cellSize: 0.05)
        let head = HeadFootprint(widthMeters: 0.28, depthMeters: 0.10, suctionWidthRatio: 1.0, shapeKind: .rectangle)
        grid.applyPose(HeadPose2D(center: FloorPoint(0, 0), yawRadians: 0, timestamp: 0), footprint: head)

        for theme in CoverageTheme.allCases {
            let rgba = grid.renderRGBA(theme: theme, showSubtleGrid: true)
            for i in stride(from: 0, to: rgba.count, by: 4) {
                let r = rgba[i], g = rgba[i + 1], b = rgba[i + 2], a = rgba[i + 3]
                // Strict premultiplied alpha invariant — prevents RealityKit opaque color blowout!
                #expect(r <= a && g <= a && b <= a)
            }
        }

        // Check translucent blue uncovered pixel & completely clear vacuumed pixel in default `.blueToClear`
        let clearRGBA = grid.renderRGBA(theme: .blueToClear, showSubtleGrid: false)
        let cornerAlpha = clearRGBA[(2 * grid.width + 2) * 4 + 3]
        #expect(cornerAlpha >= 45 && cornerAlpha <= 95)

        let centerAlpha = clearRGBA[((grid.height / 2) * grid.width + (grid.width / 2)) * 4 + 3]
        #expect(centerAlpha == 0)
    }

    @Test func boxGeometryProjectorRecoversRotatedRealWorldSize() {
        let theta: Float = 35 * .pi / 180
        let c = cos(theta), s = sin(theta)
        let hw: Float = 0.145 // 29 cm wide
        let hd: Float = 0.055 // 11 cm deep
        let center = FloorPoint(0.4, -0.8)

        func corner(_ lx: Float, _ lz: Float) -> FloorPoint {
            FloorPoint(center.x + lx * c - lz * s, center.z + lx * s + lz * c)
        }
        let m = BoxGeometryProjector.measureFootprint(
            topLeft: corner(-hw, -hd),
            topRight: corner(hw, -hd),
            bottomRight: corner(hw, hd),
            bottomLeft: corner(-hw, hd)
        )
        #expect(m != nil)
        guard let m else { return }
        #expect(abs(m.widthMeters - 0.29) < 0.005)
        #expect(abs(m.depthMeters - 0.11) < 0.005)
        #expect(m.center.distance(to: center) < 0.005)
        let errDeg = abs(PolygonMath.shortestAngleDelta(from: m.yawRadians, to: theta)) * 180 / .pi
        #expect(errDeg < 1.0)
    }

    @Test func displayTransformRoundTripPreservesNormalizedCoords() {
        let raw = CGRect(x: 0.2, y: 0.3, width: 0.25, height: 0.15)
        let vision = BoxGeometryProjector.rawTopLeftToVisionBottomLeft(raw)
        let roundTrip = BoxGeometryProjector.visionBottomLeftToRawTopLeft(vision)
        #expect(abs(roundTrip.minX - raw.minX) < 1e-5)
        #expect(abs(roundTrip.minY - raw.minY) < 1e-5)
        #expect(abs(roundTrip.width - raw.width) < 1e-5)
        #expect(abs(roundTrip.height - raw.height) < 1e-5)
    }

    @Test func floorRigidTransformRoundTripAndAlignedPainting() {
        // Rotate floor plan 45° around (0,0) and shift (+0.6, -0.4), zero scaling!
        let tx = FloorRigidTransform(
            pivot: FloorPoint(0, 0),
            offsetX: 0.6,
            offsetZ: -0.4,
            yawRadians: .pi * 0.25,
            floorY: -1.1
        )
        let localPt = FloorPoint(0.5, -0.2)
        let worldPt = tx.floorToWorld(localPt)
        let back = tx.worldToFloor(worldPt)
        #expect(back.distance(to: localPt) < 1e-4)

        // Check rigid distance preservation (NO resizing!)
        let a = FloorPoint(-0.8, 0.3)
        let b = FloorPoint(0.9, -0.5)
        #expect(abs(tx.floorToWorld(a).distance(to: tx.floorToWorld(b)) - a.distance(to: b)) < 1e-4)

        // Bed sitting at local (0.5, -0.5) inside the aligned room stays clean even when swept in world coords!
        let floor = RoomFloorBoundary(polygon: [FloorPoint(-2, -2), FloorPoint(2, -2), FloorPoint(2, 2), FloorPoint(-2, 2)], floorY: -1.1)
        let bed = RoomObstacleFootprint(label: "Bed", polygon: [FloorPoint(0.1, -0.9), FloorPoint(0.9, -0.9), FloorPoint(0.9, -0.1), FloorPoint(0.1, -0.1)], bottomY: -1.1, topY: -0.5)
        guard let locked = RoomPlanFloorBuilder.bake(floors: [floor], obstacles: [bed], cellSize: 0.04) else {
            Issue.record("Expected valid locked floor")
            return
        }
        let head = HeadFootprint(widthMeters: 0.28, depthMeters: 0.10, suctionWidthRatio: 1.0, shapeKind: .rectangle)
        let worldOnBed = HeadPose2D(center: tx.floorToWorld(FloorPoint(0.5, -0.5)), yawRadians: tx.yawRadians)
        locked.grid.applyPose(tx.worldToFloor(worldOnBed), footprint: head)
        #expect(locked.grid.cellValue(at: FloorPoint(0.5, -0.5)) == 0)

        let worldOnOpen = HeadPose2D(center: tx.floorToWorld(FloorPoint(-0.8, 0.6)), yawRadians: tx.yawRadians)
        locked.grid.applyPose(tx.worldToFloor(worldOnOpen), footprint: head)
        #expect(locked.grid.cellValue(at: FloorPoint(-0.8, 0.6)) >= 2)
    }
}

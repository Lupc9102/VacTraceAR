import Foundation
import Testing
@testable import VacTraceAR

struct CoverageGridTests {
    private let rectHead = HeadFootprint(
        name: "Test Rect",
        widthMeters: 0.28,
        depthMeters: 0.10,
        suctionWidthRatio: 1.0,
        suctionDepthRatio: 1.0,
        shapeKind: .rectangle
    )

    /// Feeds realistic AR-rate poses along a line segment (e.g. ~5–10 cm per frame).
    private func sweepLine(
        grid: CoverageGrid,
        from start: FloorPoint,
        to end: FloorPoint,
        yaw: Float,
        footprint: HeadFootprint,
        steps: Int = 20,
        startTime: TimeInterval = 0,
        dt: TimeInterval = 0.05
    ) {
        for i in 0...steps {
            let t = Float(i) / Float(steps)
            let p = FloorPoint.lerp(start, end, t: t)
            grid.applyPose(
                HeadPose2D(center: p, yawRadians: yaw, timestamp: startTime + Double(i) * dt),
                footprint: footprint
            )
        }
    }

    @Test func straightForwardSweepClearsFullWidth() {
        let grid = CoverageGrid.rectangular(minX: -1, minZ: -1, widthMeters: 2, depthMeters: 2, cellSize: 0.02)
        sweepLine(grid: grid, from: FloorPoint(0, -0.5), to: FloorPoint(0, 0.5), yaw: 0, footprint: rectHead)

        let stats = grid.stats(elapsedSeconds: 1)
        // Exact analytical swept area: 0.28 × (1.00 + 0.10) = 0.308 m²
        #expect(abs(stats.coveredAreaM2 - 0.308) < 0.025)
    }

    @Test func rotated90DegreesClearsThinSlice() {
        let grid = CoverageGrid.rectangular(minX: -1, minZ: -1, widthMeters: 2, depthMeters: 2, cellSize: 0.02)
        sweepLine(grid: grid, from: FloorPoint(0, -0.5), to: FloorPoint(0, 0.5), yaw: .pi * 0.5, footprint: rectHead)

        let stats = grid.stats(elapsedSeconds: 1)
        // Sideways thin slice analytical area: 0.10 × (1.00 + 0.28) = 0.128 m²
        #expect(abs(stats.coveredAreaM2 - 0.128) < 0.022)
        // Points 9 cm laterally off center MUST remain uncovered (blue = 1)
        #expect(grid.cellValue(at: FloorPoint(0.09, 0.0)) == 1)
        #expect(grid.cellValue(at: FloorPoint(0.0, 0.0)) == 2)
    }

    @Test func diagonal45SweepMatchesAnalyticalProjectedWidth() {
        let grid = CoverageGrid.rectangular(minX: -1, minZ: -1, widthMeters: 2, depthMeters: 2, cellSize: 0.01)
        let yaw = Float.pi * 0.25
        sweepLine(grid: grid, from: FloorPoint(0, -0.5), to: FloorPoint(0, 0.5), yaw: yaw, footprint: rectHead)

        let stats = grid.stats(elapsedSeconds: 1)
        // Analytical perpendicular width along X = W*cos(45°) + D*sin(45°) = 0.2687 m.
        // Plus exact end-cap area = W*D = 0.028 m² => total swept = 0.2687 * 1.0 + 0.028 = 0.2967 m².
        #expect(abs(stats.coveredAreaM2 - 0.2967) < 0.020)
    }

    @Test func rotatingInPlaceSweepsCornerArc() {
        let grid = CoverageGrid.rectangular(minX: -1, minZ: -1, widthMeters: 2, depthMeters: 2, cellSize: 0.01)
        grid.applyPose(HeadPose2D(center: FloorPoint(0, 0), yawRadians: 0, timestamp: 0), footprint: rectHead)
        grid.applyPose(HeadPose2D(center: FloorPoint(0, 0), yawRadians: .pi * 0.5, timestamp: 0.5), footprint: rectHead)

        let stats = grid.stats(elapsedSeconds: 0.5)
        // Sweeping a 0.28 × 0.10 rectangle through 90° covers substantially more than the resting 0.028 m² area.
        #expect(stats.coveredAreaM2 > 0.055)
        // Inside the swept 0.14 m arc along the 45° diagonal MUST be cleaned (cell center ~0.095, 0.095 -> r = 0.134 m).
        #expect(grid.cellValue(at: FloorPoint(0.09, 0.09)) >= 2)
        // Well outside the farthest corner radius (0.1487 m) MUST stay uncovered.
        #expect(grid.cellValue(at: FloorPoint(0.12, 0.12)) == 1)
    }

    @Test func jumpBreakPreventsFalseStreakAcrossRoom() {
        let grid = CoverageGrid.rectangular(minX: -2, minZ: -2, widthMeters: 4, depthMeters: 4, cellSize: 0.02)
        grid.applyPose(HeadPose2D(center: FloorPoint(-1.0, 0), yawRadians: 0, timestamp: 0), footprint: rectHead)
        grid.applyPose(HeadPose2D(center: FloorPoint(1.0, 0), yawRadians: 0, timestamp: 0.1), footprint: rectHead)

        // Middle of the room MUST remain uncovered (jump = 2.0 m > maxContinuousJumpMeters).
        #expect(grid.cellValue(at: FloorPoint(0, 0)) == 1)
        #expect(grid.cellValue(at: FloorPoint(-1.0, 0)) == 2)
        #expect(grid.cellValue(at: FloorPoint(1.0, 0)) == 2)
    }

    @Test func liftedHeadDoesNotPaintFloor() {
        let grid = CoverageGrid.rectangular(minX: -1, minZ: -1, widthMeters: 2, depthMeters: 2, cellSize: 0.02)
        let changed = grid.applyPose(
            HeadPose2D(center: FloorPoint(0, 0), yawRadians: 0, elevationMeters: 0.15, timestamp: 0),
            footprint: rectHead
        )
        #expect(!changed)
        #expect(grid.coveredCells == 0)
    }

    @Test func multiPassDebounceAndReversal() {
        let grid = CoverageGrid.rectangular(minX: -1, minZ: -1, widthMeters: 2, depthMeters: 2, cellSize: 0.02)
        // Hover in place across 3 frames -> stays 1 pass!
        grid.applyPose(HeadPose2D(center: FloorPoint(0, -0.4), yawRadians: 0, timestamp: 0.0), footprint: rectHead)
        grid.applyPose(HeadPose2D(center: FloorPoint(0, -0.4), yawRadians: 0, timestamp: 0.1), footprint: rectHead)
        grid.applyPose(HeadPose2D(center: FloorPoint(0, -0.4), yawRadians: 0, timestamp: 0.2), footprint: rectHead)
        #expect(grid.multiPassCells == 0)

        // Push forward, then pull back over the same strip -> registers Pass 2!
        sweepLine(grid: grid, from: FloorPoint(0, -0.4), to: FloorPoint(0, 0.4), yaw: 0, footprint: rectHead, steps: 10, startTime: 0.3, dt: 0.05)
        sweepLine(grid: grid, from: FloorPoint(0, 0.4), to: FloorPoint(0, -0.4), yaw: 0, footprint: rectHead, steps: 10, startTime: 0.85, dt: 0.05)
        #expect(grid.multiPassCells > 200)
        #expect(grid.cellValue(at: FloorPoint(0, 0)) >= 3)
    }

    @Test func polygonFloorMaskNeverExceeds100Percent() {
        let lShape = [
            FloorPoint(0, 0), FloorPoint(2, 0), FloorPoint(2, 1),
            FloorPoint(1, 1), FloorPoint(1, 2), FloorPoint(0, 2)
        ]
        let grid = CoverageGrid.fromPolygon(lShape, paddingMeters: 0.1, cellSize: 0.04)
        #expect(grid.cellValue(at: FloorPoint(1.5, 1.5)) == 0) // Cutout corner outside floor
        let giantHead = HeadFootprint(name: "Giant", widthMeters: 0.80, depthMeters: 0.45, suctionWidthRatio: 1.0, shapeKind: .rectangle)
        for x in stride(from: Float(0), through: Float(2.0), by: Float(0.35)) {
            grid.breakStroke()
            sweepLine(grid: grid, from: FloorPoint(x, 0), to: FloorPoint(x, 2), yaw: 0, footprint: giantHead, steps: 12)
        }
        let stats = grid.stats(elapsedSeconds: 5)
        #expect(stats.coverageFraction >= 0.99 && stats.coverageFraction <= 1.0)
        #expect(grid.cellValue(at: FloorPoint(1.5, 1.5)) == 0)
    }

    @Test func concaveSilhouettePreservesNotch() {
        // C-shaped / notched footprint silhouette normalized in [-0.5, 0.5]
        let cShape = [
            FloorPoint(-0.5, -0.5), FloorPoint(0.5, -0.5),
            FloorPoint(0.5, -0.2), FloorPoint(-0.1, -0.2),
            FloorPoint(-0.1, 0.2), FloorPoint(0.5, 0.2),
            FloorPoint(0.5, 0.5), FloorPoint(-0.5, 0.5)
        ]
        let concaveHead = HeadFootprint(
            name: "Notched",
            widthMeters: 0.40,
            depthMeters: 0.40,
            suctionWidthRatio: 1.0,
            suctionDepthRatio: 1.0,
            shapeKind: .photoSilhouette,
            normalizedSilhouette: cShape
        )
        let grid = CoverageGrid.rectangular(minX: -1, minZ: -1, widthMeters: 2, depthMeters: 2, cellSize: 0.02)
        grid.applyPose(HeadPose2D(center: FloorPoint(0, 0), yawRadians: 0, timestamp: 0), footprint: concaveHead)

        // Left spine (`x = -0.12, z = 0`) MUST be cleaned; inner notch (`x = +0.12, z = 0`) MUST remain uncovered!
        #expect(grid.cellValue(at: FloorPoint(-0.12, 0)) == 2)
        #expect(grid.cellValue(at: FloorPoint(0.12, 0)) == 1)
    }

    @Test func rgbaOutputTransitionsBlueToGreen() {
        let grid = CoverageGrid.rectangular(minX: -0.5, minZ: -0.5, widthMeters: 1.0, depthMeters: 1.0, cellSize: 0.05)
        let before = grid.renderRGBA(theme: .blueToGreen, showSubtleGrid: false)
        // Center texel should be blue-dominant (`b > g`)
        let midIdx = ((grid.height / 2) * grid.width + (grid.width / 2)) * 4
        #expect(before[midIdx + 2] > before[midIdx + 1])

        grid.applyPose(HeadPose2D(center: FloorPoint(0, 0), yawRadians: 0, timestamp: 0), footprint: rectHead)
        let after = grid.renderRGBA(theme: .blueToGreen, showSubtleGrid: false)
        // Center texel should now be green-dominant (`g > b`)
        #expect(after[midIdx + 1] > after[midIdx + 2])
    }
}

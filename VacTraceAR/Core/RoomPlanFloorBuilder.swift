import Foundation
import simd

/// Clean architectural floor boundary extracted from Apple RoomPlan (or synthetic test data).
public struct RoomFloorBoundary: Sendable, Equatable {
    public let polygon: [FloorPoint]
    public let floorY: Float

    public init(polygon: [FloorPoint], floorY: Float) {
        self.polygon = polygon
        self.floorY = floorY
    }
}

/// Clean furniture / architectural obstacle footprint to cut out of the floor plan (e.g., bed, sofa, wardrobe).
public struct RoomObstacleFootprint: Sendable, Equatable {
    public let id: UUID
    public let label: String
    public let polygon: [FloorPoint]
    public let bottomY: Float
    public let topY: Float
    public let isMovableDining: Bool

    public init(
        id: UUID = UUID(),
        label: String,
        polygon: [FloorPoint],
        bottomY: Float,
        topY: Float,
        isMovableDining: Bool = false
    ) {
        self.id = id
        self.label = label
        self.polygon = polygon
        self.bottomY = bottomY
        self.topY = topY
        self.isMovableDining = isMovableDining
    }
}

/// Pure geometry baker converting RoomPlan architectural floor polygons + 3D object bounding boxes
/// into a crisp straight-edged `CoverageGrid` with beds, sofas, and cabinets cleanly cut out.
public enum RoomPlanFloorBuilder {
    /// Maximum height above `floorY` for an object's base to still count as floor-blocking
    /// (skips wall-mounted TVs, upper kitchen cabinets, mirrors, etc.).
    public static let maxFloorStandingBaseOffset: Float = 0.45

    /// Projects a 3D oriented bounding box (`dimensions` centered at `transform`) onto the horizontal floor plane
    /// and returns its 2D convex hull polygon plus vertical `(bottomY, topY)` range.
    public static func projectBoxToFloor(
        dimensions: SIMD3<Float>,
        transform: simd_float4x4
    ) -> (polygon: [FloorPoint], bottomY: Float, topY: Float) {
        let hx = dimensions.x * 0.5
        let hy = dimensions.y * 0.5
        let hz = dimensions.z * 0.5

        var floorPoints: [FloorPoint] = []
        floorPoints.reserveCapacity(8)
        var minY = Float.greatestFiniteMagnitude
        var maxY = -Float.greatestFiniteMagnitude

        for sx in [Float(-1), Float(1)] {
            for sy in [Float(-1), Float(1)] {
                for sz in [Float(-1), Float(1)] {
                    let local = SIMD4<Float>(sx * hx, sy * hy, sz * hz, 1.0)
                    let world = transform * local
                    floorPoints.append(FloorPoint(world.x, world.z))
                    minY = min(minY, world.y)
                    maxY = max(maxY, world.y)
                }
            }
        }
        return (PolygonMath.convexHull(floorPoints), minY, maxY)
    }

    /// Bakes architectural floor polygon(s) minus floor-standing obstacles into a `CoverageGrid`.
    public static func bake(
        floors: [RoomFloorBoundary],
        obstacles: [RoomObstacleFootprint],
        excludeMovableTablesAndChairs: Bool = false,
        cellSize: Float = 0.02,
        obstaclePaddingMeters: Float = 0.02
    ) -> LockedFloorData? {
        let validFloors = floors.filter { $0.polygon.count >= 3 }
        guard !validFloors.isEmpty else { return nil }

        // Choose dominant floor Y (median across floor surfaces weighted by polygon area).
        let floorY = validFloors
            .max(by: { abs(PolygonMath.signedArea($0.polygon)) < abs(PolygonMath.signedArea($1.polygon)) })!
            .floorY

        var minX = Float.greatestFiniteMagnitude
        var maxX = -Float.greatestFiniteMagnitude
        var minZ = Float.greatestFiniteMagnitude
        var maxZ = -Float.greatestFiniteMagnitude
        for f in validFloors {
            for p in f.polygon {
                minX = min(minX, p.x)
                maxX = max(maxX, p.x)
                minZ = min(minZ, p.z)
                maxZ = max(maxZ, p.z)
            }
        }

        let pad: Float = 0.08
        minX -= pad
        minZ -= pad
        maxX += pad
        maxZ += pad

        let spanX = max(0.5, maxX - minX)
        let spanZ = max(0.5, maxZ - minZ)
        var finalCell = max(0.015, cellSize)
        let maxDim = 480
        if spanX / finalCell > Float(maxDim) || spanZ / finalCell > Float(maxDim) {
            finalCell = max(spanX, spanZ) / Float(maxDim)
        }

        let w = max(1, Int(ceil(spanX / finalCell)))
        let h = max(1, Int(ceil(spanZ / finalCell)))
        var mask = [UInt8](repeating: 0, count: w * h)

        // 1. Fill clean straight-edged RoomPlan floor polygon(s).
        for f in validFloors where abs(f.floorY - floorY) <= 0.25 {
            rasterizeMaskPolygon(
                f.polygon,
                value: 1,
                originX: minX,
                originZ: minZ,
                width: w,
                height: h,
                cellSize: finalCell,
                into: &mask
            )
        }

        // 2. Subtract every floor-standing obstacle (beds, sofas, wardrobes, cabinets, etc.).
        for obs in obstacles {
            guard obs.polygon.count >= 3 else { continue }
            // Skip floating / wall-mounted objects (TVs, upper cabinets, hanging frames).
            if obs.bottomY > floorY + maxFloorStandingBaseOffset { continue }
            if obs.isMovableDining && !excludeMovableTablesAndChairs { continue }

            let paddedPoly = obstaclePaddingMeters > 0
                ? expandPolygonOutward(obs.polygon, by: obstaclePaddingMeters)
                : obs.polygon
            rasterizeMaskPolygon(
                paddedPoly,
                value: 0,
                originX: minX,
                originZ: minZ,
                width: w,
                height: h,
                cellSize: finalCell,
                into: &mask
            )
        }

        let floorCells = mask.reduce(0) { $0 + Int($1) }
        guard floorCells > 10 else { return nil }

        let area = Double(floorCells) * Double(finalCell * finalCell)
        let grid = CoverageGrid(
            originX: minX,
            originZ: minZ,
            width: w,
            height: h,
            cellSize: finalCell,
            floorMask: mask
        )
        return LockedFloorData(
            floorY: floorY,
            grid: grid,
            estimatedAreaM2: area,
            usedLiDARMesh: true
        )
    }

    private static func expandPolygonOutward(_ poly: [FloorPoint], by amount: Float) -> [FloorPoint] {
        let c = PolygonMath.centroid(poly)
        return poly.map { p in
            let dx = p.x - c.x
            let dz = p.z - c.z
            let len = hypot(dx, dz)
            guard len > 1e-5 else { return p }
            return FloorPoint(p.x + (dx / len) * amount, p.z + (dz / len) * amount)
        }
    }

    private static func rasterizeMaskPolygon(
        _ poly: [FloorPoint],
        value: UInt8,
        originX: Float,
        originZ: Float,
        width: Int,
        height: Int,
        cellSize: Float,
        into mask: inout [UInt8]
    ) {
        let count = poly.count
        guard count >= 3 else { return }
        var pMinZ = Float.greatestFiniteMagnitude
        var pMaxZ = -Float.greatestFiniteMagnitude
        for p in poly {
            pMinZ = min(pMinZ, p.z)
            pMaxZ = max(pMaxZ, p.z)
        }
        let invCell = 1.0 / cellSize
        let gzMin = max(0, Int(floor((pMinZ - originZ) * invCell)))
        let gzMax = min(height - 1, Int(floor((pMaxZ - originZ) * invCell)))
        guard gzMin <= gzMax else { return }

        var xs: [Float] = []
        xs.reserveCapacity(count)
        for gz in gzMin...gzMax {
            let wz = originZ + (Float(gz) + 0.5) * cellSize
            xs.removeAll(keepingCapacity: true)
            var j = count - 1
            for i in 0..<count {
                let pi = poly[i]
                let pj = poly[j]
                if (pi.z > wz) != (pj.z > wz) {
                    xs.append((pj.x - pi.x) * (wz - pi.z) / (pj.z - pi.z) + pi.x)
                }
                j = i
            }
            if xs.count < 2 { continue }
            xs.sort()
            let row = gz * width
            var k = 0
            while k + 1 < xs.count {
                let gx0 = max(0, Int(ceil((xs[k] - originX) * invCell - 0.5)))
                let gx1 = min(width - 1, Int(floor((xs[k + 1] - originX) * invCell - 0.5)))
                if gx0 <= gx1 {
                    for gx in gx0...gx1 {
                        mask[row + gx] = value
                    }
                }
                k += 2
            }
        }
    }
}

#if canImport(RoomPlan)
@preconcurrency import RoomPlan

public extension RoomPlanFloorBuilder {
    /// Extracts clean floor boundaries and obstacle footprints from Apple's beautified `CapturedRoom`.
    static func extract(from room: CapturedRoom) -> (floors: [RoomFloorBoundary], obstacles: [RoomObstacleFootprint]) {
        var floors: [RoomFloorBoundary] = []

        // iOS 17+: RoomPlan natively provides exact straight-edged floor surface polygons!
        for surface in room.floors {
            let worldPts = surface.polygonCorners.map { local -> FloorPoint in
                let wp = surface.transform * SIMD4<Float>(local.x, local.y, local.z, 1.0)
                return FloorPoint(wp.x, wp.z)
            }
            let worldCenter = surface.transform * SIMD4<Float>(0, 0, 0, 1.0)
            if worldPts.count >= 3 {
                floors.append(RoomFloorBoundary(polygon: worldPts, floorY: worldCenter.y))
            } else {
                // Fallback rectangle if polygonCorners was empty.
                let proj = projectBoxToFloor(dimensions: surface.dimensions, transform: surface.transform)
                floors.append(RoomFloorBoundary(polygon: proj.polygon, floorY: worldCenter.y))
            }
        }

        // Fallback when `room.floors` is empty: derive room outline + floorY from wall bottom edges.
        if floors.isEmpty, !room.walls.isEmpty {
            var wallBasePts: [FloorPoint] = []
            var yValues: [Float] = []
            for wall in room.walls {
                let proj = projectBoxToFloor(dimensions: wall.dimensions, transform: wall.transform)
                wallBasePts.append(contentsOf: proj.polygon)
                yValues.append(proj.bottomY)
            }
            if wallBasePts.count >= 3 {
                yValues.sort()
                let floorY = yValues[yValues.count / 2]
                floors.append(RoomFloorBoundary(polygon: PolygonMath.convexHull(wallBasePts), floorY: floorY))
            }
        }

        // Extract every floor-standing obstacle (bed, sofa, wardrobe/storage, appliances, bathroom fixtures, stairs).
        var obstacles: [RoomObstacleFootprint] = []
        for obj in room.objects {
            let proj = projectBoxToFloor(dimensions: obj.dimensions, transform: obj.transform)
            let isMovable: Bool
            let label: String
            switch obj.category {
            case .bed:
                label = "Bed"; isMovable = false
            case .sofa:
                label = "Sofa"; isMovable = false
            case .storage:
                label = "Cabinet"; isMovable = false
            case .refrigerator:
                label = "Fridge"; isMovable = false
            case .stove:
                label = "Stove"; isMovable = false
            case .oven:
                label = "Oven"; isMovable = false
            case .dishwasher:
                label = "Dishwasher"; isMovable = false
            case .washerDryer:
                label = "Washer"; isMovable = false
            case .bathtub:
                label = "Bathtub"; isMovable = false
            case .toilet:
                label = "Toilet"; isMovable = false
            case .sink:
                label = "Sink"; isMovable = false
            case .fireplace:
                label = "Fireplace"; isMovable = false
            case .stairs:
                label = "Stairs"; isMovable = false
            case .table:
                label = "Table"; isMovable = true
            case .chair:
                label = "Chair"; isMovable = true
            case .television:
                label = "TV"; isMovable = false
            @unknown default:
                label = "Object"; isMovable = false
            }

            obstacles.append(RoomObstacleFootprint(
                id: obj.identifier,
                label: label,
                polygon: proj.polygon,
                bottomY: proj.bottomY,
                topY: proj.topY,
                isMovableDining: isMovable
            ))
        }

        return (floors, obstacles)
    }
}
#endif

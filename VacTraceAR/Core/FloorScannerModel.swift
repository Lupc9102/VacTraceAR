import Foundation
import simd

/// Compact 2D tile coordinate for sparse floor accumulation during scanning.
public struct FloorTileKey: Hashable, Sendable {
    public let tx: Int32
    public let tz: Int32

    public init(_ tx: Int32, _ tz: Int32) {
        self.tx = tx
        self.tz = tz
    }
}

/// Snapshot of a horizontal floor plane from ARKit (`ARPlaneAnchor`) for non-LiDAR fallback or fusion.
public struct FloorPlaneSample: Sendable, Equatable {
    public let id: UUID
    public let centerY: Float
    public let areaM2: Float
    public let worldBoundary: [FloorPoint]

    public init(id: UUID, centerY: Float, areaM2: Float, worldBoundary: [FloorPoint]) {
        self.id = id
        self.centerY = centerY
        self.areaM2 = areaM2
        self.worldBoundary = worldBoundary
    }
}

/// Output of locking the scanned room floor.
public struct LockedFloorData: Sendable {
    public let floorY: Float
    public let grid: CoverageGrid
    public let estimatedAreaM2: Double
    public let usedLiDARMesh: Bool
}

/// Accumulates LiDAR floor mesh vertices and/or ARKit horizontal planes during Step 1,
/// determines the dominant floor height `floorY`, closes tiny noise pinholes, and bakes a
/// clean `CoverageGrid` mask hugged tightly around walls, sofas, beds, and doorways.
public final class FloorScannerModel: @unchecked Sendable {
    public let tileSize: Float

    /// Per-anchor floor height samples (bucketed in 4 cm vertical bins so tables/beds don't pollute floor Y).
    private let lock = NSLock()
    private var heightHistogram: [Int32: Int] = [:]
    /// Tiles keyed by `(anchorKey, tx, tz)` or global `(tx, tz)` stored with their quantized Y bucket (4 cm).
    private var tileHeights: [FloorTileKey: Int32] = [:]
    private var tileVotes: [FloorTileKey: Int] = [:]
    private var planes: [UUID: FloorPlaneSample] = [:]
    private var hasLiDARFloorSamples: Bool = false

    /// Maximum tile extent from world origin to guard memory if an anchor glitches.
    private let maxRadiusMeters: Float = 15.0

    public init(tileSize: Float = 0.04) {
        self.tileSize = max(0.02, tileSize)
    }

    public func reset() {
        lock.lock()
        heightHistogram.removeAll()
        tileHeights.removeAll()
        tileVotes.removeAll()
        planes.removeAll()
        hasLiDARFloorSamples = false
        lock.unlock()
    }

    /// Adds world-space floor vertices extracted from LiDAR `ARMeshAnchor` triangles classified as `.floor`.
    public func ingestFloorMeshVertices(_ points: [SIMD3<Float>]) {
        guard !points.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        hasLiDARFloorSamples = true

        let invTile = 1.0 / tileSize
        for p in points {
            guard p.x.isFinite, p.y.isFinite, p.z.isFinite else { continue }
            guard abs(p.x) < maxRadiusMeters, abs(p.z) < maxRadiusMeters else { continue }

            let yBin = Int32(floor(p.y / 0.04))
            heightHistogram[yBin, default: 0] += 1

            let key = FloorTileKey(
                Int32(floor(p.x * invTile)),
                Int32(floor(p.z * invTile))
            )
            // Track the lowest persistent elevation per tile so elevated furniture doesn't overwrite floor.
            if let existing = tileHeights[key] {
                if yBin < existing {
                    tileHeights[key] = yBin
                    tileVotes[key] = 1
                } else if yBin == existing {
                    tileVotes[key, default: 0] += 1
                }
            } else {
                tileHeights[key] = yBin
                tileVotes[key] = 1
            }
        }
    }

    /// Updates or inserts a horizontal plane anchor (used on non-LiDAR devices and to fill smooth glossy floors).
    public func upsertPlane(_ plane: FloorPlaneSample) {
        lock.lock()
        defer { lock.unlock() }
        planes[plane.id] = plane
        let yBin = Int32(floor(plane.centerY / 0.04))
        // Weight planes proportionally to area (~1 vote per 0.05 m²).
        let weight = max(1, Int(plane.areaM2 * 20))
        heightHistogram[yBin, default: 0] += weight
    }

    public func removePlane(id: UUID) {
        lock.lock()
        planes.removeValue(forKey: id)
        lock.unlock()
    }

    /// Finds the dominant floor height `floorY`:
    /// picks the lowest cluster that has substantial support (≥ 35% of the largest bin, or the peak bin if single-level),
    /// rejecting beds, desks, and coffee tables above the floor.
    public func estimatedFloorY() -> Float? {
        lock.lock()
        defer { lock.unlock() }
        return computeDominantFloorY()
    }

    private func computeDominantFloorY() -> Float? {
        guard !heightHistogram.isEmpty else { return nil }
        let peakCount = heightHistogram.values.max() ?? 0
        guard peakCount > 0 else { return nil }

        // Group neighboring 4 cm bins into smoothed counts to avoid splitting across bin boundaries.
        var smoothed: [Int32: Int] = [:]
        for (bin, count) in heightHistogram {
            smoothed[bin, default: 0] += count
            smoothed[bin - 1, default: 0] += count / 2
            smoothed[bin + 1, default: 0] += count / 2
        }
        let maxSmoothed = smoothed.values.max() ?? 0
        let threshold = max(3, Int(Double(maxSmoothed) * 0.35))
        let qualifyingBins = smoothed.filter { $0.value >= threshold }.map(\.key).sorted()
        guard let lowestFloorBin = qualifyingBins.first else {
            return Float(heightHistogram.max(by: { $0.value < $1.value })!.key) * 0.04 + 0.02
        }
        // Compute weighted average around `lowestFloorBin ± 2` bins (±8 cm) for sub-cm accuracy.
        var sumY: Double = 0
        var sumW: Double = 0
        for b in (lowestFloorBin - 2)...(lowestFloorBin + 2) {
            if let c = heightHistogram[b], c > 0 {
                let y = Double(b) * 0.04 + 0.02
                sumY += y * Double(c)
                sumW += Double(c)
            }
        }
        return sumW > 0 ? Float(sumY / sumW) : (Float(lowestFloorBin) * 0.04 + 0.02)
    }

    public func currentEstimate() -> (floorY: Float?, areaM2: Double, usedLiDAR: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard let floorY = computeDominantFloorY() else {
            return (nil, 0, hasLiDARFloorSamples)
        }
        let floorBin = Int32(floor(floorY / 0.04))
        let tileCount = tileHeights.filter { abs($0.value - floorBin) <= 3 }.count
        let meshArea = Double(tileCount) * Double(tileSize * tileSize)
        let planeArea = planes.values
            .filter { abs($0.centerY - floorY) <= 0.14 }
            .reduce(0.0) { $0 + Double($1.areaM2) }
        return (floorY, max(meshArea, planeArea), hasLiDARFloorSamples && tileCount > 0)
    }

    /// Bakes the accumulated scan into a crisp 2 cm `CoverageGrid` locked to the dominant floor plane.
    public func bakeLockedFloor(cellSize: Float = 0.02, planeToleranceMeters: Float = 0.14) -> LockedFloorData? {
        lock.lock()
        defer { lock.unlock() }

        guard let floorY = computeDominantFloorY() else { return nil }
        let floorBin = Int32(floor(floorY / 0.04))
        let toleranceBins = Int32(ceil(planeToleranceMeters / 0.04))

        // Collect all valid LiDAR floor tiles near `floorY`.
        var validTiles: [FloorTileKey] = []
        validTiles.reserveCapacity(tileHeights.count)
        for (key, yBin) in tileHeights where abs(yBin - floorBin) <= toleranceBins {
            validTiles.append(key)
        }

        // Collect matching horizontal plane polygons (for glossy floors or non-LiDAR iPhones).
        let matchingPlanes = planes.values.filter { abs($0.centerY - floorY) <= planeToleranceMeters && $0.worldBoundary.count >= 3 }

        guard !validTiles.isEmpty || !matchingPlanes.isEmpty else { return nil }

        var minX = Float.greatestFiniteMagnitude
        var maxX = -Float.greatestFiniteMagnitude
        var minZ = Float.greatestFiniteMagnitude
        var maxZ = -Float.greatestFiniteMagnitude

        for t in validTiles {
            let x0 = Float(t.tx) * tileSize
            let z0 = Float(t.tz) * tileSize
            minX = min(minX, x0)
            maxX = max(maxX, x0 + tileSize)
            minZ = min(minZ, z0)
            maxZ = max(maxZ, z0 + tileSize)
        }
        for pl in matchingPlanes {
            for pt in pl.worldBoundary {
                minX = min(minX, pt.x)
                maxX = max(maxX, pt.x)
                minZ = min(minZ, pt.z)
                maxZ = max(maxZ, pt.z)
            }
        }

        // Pad 10 cm around room edges and guard max grid resolution for fast GPU texture upload.
        let pad: Float = 0.10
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

        // Stamp LiDAR floor tiles.
        let invCell = 1.0 / finalCell
        for t in validTiles {
            let x0 = Float(t.tx) * tileSize
            let z0 = Float(t.tz) * tileSize
            let gx0 = max(0, Int(floor((x0 - minX) * invCell)))
            let gx1 = min(w - 1, Int(floor((x0 + tileSize - minX) * invCell)))
            let gz0 = max(0, Int(floor((z0 - minZ) * invCell)))
            let gz1 = min(h - 1, Int(floor((z0 + tileSize - minZ) * invCell)))
            guard gx0 <= gx1, gz0 <= gz1 else { continue }
            for gz in gz0...gz1 {
                let row = gz * w
                for gx in gx0...gx1 {
                    mask[row + gx] = 1
                }
            }
        }

        // Stamp horizontal plane polygons (bridges reflective tile gaps & supports non-LiDAR iPhones).
        for pl in matchingPlanes {
            stampPolygon(pl.worldBoundary, originX: minX, originZ: minZ, width: w, height: h, cellSize: finalCell, into: &mask)
        }

        // Morphological closing (dilate 2 cells, erode 2 cells) to fill small mesh seams & table-leg noise.
        let closed = morphologicalClose(mask, width: w, height: h, radius: 2)
        let finalArea = Double(closed.reduce(0) { $0 + Int($1) }) * Double(finalCell * finalCell)
        guard finalArea > 0.05 else { return nil }

        let grid = CoverageGrid(
            originX: minX,
            originZ: minZ,
            width: w,
            height: h,
            cellSize: finalCell,
            floorMask: closed
        )
        return LockedFloorData(
            floorY: floorY,
            grid: grid,
            estimatedAreaM2: finalArea,
            usedLiDARMesh: hasLiDARFloorSamples && !validTiles.isEmpty
        )
    }

    private func stampPolygon(
        _ poly: [FloorPoint],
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
                        mask[row + gx] = 1
                    }
                }
                k += 2
            }
        }
    }

    private func morphologicalClose(_ input: [UInt8], width: Int, height: Int, radius: Int) -> [UInt8] {
        var dilated = [UInt8](repeating: 0, count: width * height)
        for gz in 0..<height {
            let z0 = max(0, gz - radius)
            let z1 = min(height - 1, gz + radius)
            for gx in 0..<width {
                let x0 = max(0, gx - radius)
                let x1 = min(width - 1, gx + radius)
                var hit: UInt8 = 0
                outer: for nz in z0...z1 {
                    let row = nz * width
                    for nx in x0...x1 where input[row + nx] != 0 {
                        hit = 1
                        break outer
                    }
                }
                dilated[gz * width + gx] = hit
            }
        }

        var eroded = [UInt8](repeating: 0, count: width * height)
        for gz in 0..<height {
            let z0 = max(0, gz - radius)
            let z1 = min(height - 1, gz + radius)
            for gx in 0..<width {
                if dilated[gz * width + gx] == 0 { continue }
                let x0 = max(0, gx - radius)
                let x1 = min(width - 1, gx + radius)
                var keep: UInt8 = 1
                outer: for nz in z0...z1 {
                    let row = nz * width
                    for nx in x0...x1 where dilated[row + nx] == 0 {
                        keep = 0
                        break outer
                    }
                }
                eroded[gz * width + gx] = keep
            }
        }
        return eroded
    }
}

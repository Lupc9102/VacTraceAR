import Foundation
import CoreGraphics

/// High-resolution 2D floor coverage map using exact continuous swept-polygon rasterization.
///
/// Cell values:
/// - `0`: outside the scanned floor (transparent, excluded from area/coverage math)
/// - `1`: scanned floor, not yet vacuumed (translucent blue)
/// - `2`: vacuumed once
/// - `3`: vacuumed twice
/// - `4`: vacuumed 3+ times
public final class CoverageGrid: @unchecked Sendable {
    public let originX: Float
    public let originZ: Float
    public let width: Int
    public let height: Int
    public let cellSize: Float

    /// Raw coverage cell buffer (`width * height`), row-major (`gz * width + gx`).
    public private(set) var cells: [UInt8]
    /// Precomputed floor perimeter edge flag (`1` for outer 2-cell border of floor).
    private var borderMask: [UInt8]
    /// Per-cell stroke ID to prevent hovering in place from inflating multi-pass counts.
    private var strokeStamps: [UInt16]
    /// Reusable RGBA pixel output buffer (`width * height * 4`).
    private var rgbaBuffer: [UInt8]

    public private(set) var totalFloorCells: Int = 0
    public private(set) var coveredCells: Int = 0
    public private(set) var multiPassCells: Int = 0
    public private(set) var travelDistanceMeters: Double = 0
    public private(set) var isDirty: Bool = true
    public private(set) var revision: Int = 0

    private var lastPose: HeadPose2D?
    private var lastSweepDir: FloorPoint?
    private var distanceSinceStrokeSplit: Float = 0
    private var currentStrokeID: UInt16 = 1

    /// Maximum single-step jump before treating the move as a lift/teleport (avoids false streaks).
    public var maxContinuousJumpMeters: Float = 0.65
    /// Maximum height above floor where the head still counts as cleaning.
    public var maxActiveElevationMeters: Float = 0.085
    /// Minimum travel before re-entry onto the same cell counts as a second pass.
    public var minMultiPassDistanceMeters: Float = 0.25

    public struct BoundsWorld: Sendable, Equatable {
        public let minX: Float
        public let maxX: Float
        public let minZ: Float
        public let maxZ: Float
        public var widthMeters: Float { maxX - minX }
        public var depthMeters: Float { maxZ - minZ }
        public var centerX: Float { (minX + maxX) * 0.5 }
        public var centerZ: Float { (minZ + maxZ) * 0.5 }
    }

    public var worldBounds: BoundsWorld {
        BoundsWorld(
            minX: originX,
            maxX: originX + Float(width) * cellSize,
            minZ: originZ,
            maxZ: originZ + Float(height) * cellSize
        )
    }

    public init(
        originX: Float,
        originZ: Float,
        width: Int,
        height: Int,
        cellSize: Float = 0.02,
        floorMask: [UInt8]
    ) {
        let clampedW = max(1, width)
        let clampedH = max(1, height)
        let count = clampedW * clampedH
        precondition(floorMask.count == count, "floorMask must match width * height")

        self.originX = originX
        self.originZ = originZ
        self.width = clampedW
        self.height = clampedH
        self.cellSize = max(0.005, cellSize)

        var initial = [UInt8](repeating: 0, count: count)
        var total = 0
        for i in 0..<count where floorMask[i] != 0 {
            initial[i] = 1
            total += 1
        }
        self.cells = initial
        self.totalFloorCells = total
        self.borderMask = CoverageGrid.computeBorderMask(cells: initial, width: clampedW, height: clampedH)
        self.strokeStamps = [UInt16](repeating: 0, count: count)
        self.rgbaBuffer = [UInt8](repeating: 0, count: count * 4)
    }

    /// Convenience initializer for a rectangular room (used for quick demos & unit tests).
    public static func rectangular(
        minX: Float,
        minZ: Float,
        widthMeters: Float,
        depthMeters: Float,
        cellSize: Float = 0.02
    ) -> CoverageGrid {
        let w = max(1, Int(ceil(widthMeters / cellSize)))
        let h = max(1, Int(ceil(depthMeters / cellSize)))
        let mask = [UInt8](repeating: 1, count: w * h)
        return CoverageGrid(originX: minX, originZ: minZ, width: w, height: h, cellSize: cellSize, floorMask: mask)
    }

    /// Convenience initializer masking the grid to an arbitrary 2D floor polygon.
    public static func fromPolygon(
        _ polygon: [FloorPoint],
        paddingMeters: Float = 0.12,
        cellSize: Float = 0.02
    ) -> CoverageGrid {
        guard polygon.count >= 3 else {
            return .rectangular(minX: -1, minZ: -1, widthMeters: 2, depthMeters: 2, cellSize: cellSize)
        }
        var minX = Float.greatestFiniteMagnitude
        var maxX = -Float.greatestFiniteMagnitude
        var minZ = Float.greatestFiniteMagnitude
        var maxZ = -Float.greatestFiniteMagnitude
        for p in polygon {
            minX = min(minX, p.x)
            maxX = max(maxX, p.x)
            minZ = min(minZ, p.z)
            maxZ = max(maxZ, p.z)
        }
        minX -= paddingMeters
        minZ -= paddingMeters
        maxX += paddingMeters
        maxZ += paddingMeters

        let w = max(1, Int(ceil((maxX - minX) / cellSize)))
        let h = max(1, Int(ceil((maxZ - minZ) / cellSize)))
        var mask = [UInt8](repeating: 0, count: w * h)
        for gz in 0..<h {
            let wz = minZ + (Float(gz) + 0.5) * cellSize
            for gx in 0..<w {
                let wx = minX + (Float(gx) + 0.5) * cellSize
                if PolygonMath.contains(point: FloorPoint(wx, wz), in: polygon) {
                    mask[gz * w + gx] = 1
                }
            }
        }
        return CoverageGrid(originX: minX, originZ: minZ, width: w, height: h, cellSize: cellSize, floorMask: mask)
    }

    private static func computeBorderMask(cells: [UInt8], width: Int, height: Int) -> [UInt8] {
        var border = [UInt8](repeating: 0, count: width * height)
        for gz in 0..<height {
            for gx in 0..<width {
                let idx = gz * width + gx
                if cells[idx] == 0 { continue }
                var edge = false
                if gx == 0 || gz == 0 || gx == width - 1 || gz == height - 1 {
                    edge = true
                } else if cells[idx - 1] == 0 || cells[idx + 1] == 0 ||
                            cells[idx - width] == 0 || cells[idx + width] == 0 {
                    edge = true
                }
                if edge {
                    border[idx] = 1
                }
            }
        }
        return border
    }

    /// Breaks the active stroke (e.g. when user pauses or lifts the vacuum off the floor).
    public func breakStroke() {
        lastPose = nil
        lastSweepDir = nil
        distanceSinceStrokeSplit = 0
        advanceStrokeID()
    }

    private func advanceStrokeID() {
        if currentStrokeID == UInt16.max {
            strokeStamps = [UInt16](repeating: 0, count: width * height)
            currentStrokeID = 1
        } else {
            currentStrokeID &+= 1
        }
    }

    public func resetCoverage() {
        for i in 0..<cells.count where cells[i] > 1 {
            cells[i] = 1
        }
        strokeStamps = [UInt16](repeating: 0, count: width * height)
        currentStrokeID = 1
        coveredCells = 0
        multiPassCells = 0
        travelDistanceMeters = 0
        lastPose = nil
        lastSweepDir = nil
        distanceSinceStrokeSplit = 0
        isDirty = true
        revision += 1
    }

    /// Feeds a new head pose and continuously rasterizes the exact swept footprint polygon.
    /// Handles:
    /// - straight forward wide sweeps
    /// - 90° sideways thin slices
    /// - arbitrary diagonal bands
    /// - in-place / pivot rotations
    /// - concave photo silhouettes
    /// - lift-off / jump stroke breaks
    /// Returns `true` if any floor cells changed state.
    @discardableResult
    public func applyPose(_ pose: HeadPose2D, footprint: HeadFootprint) -> Bool {
        if pose.elevationMeters > maxActiveElevationMeters {
            breakStroke()
            return false
        }

        let localPoly = footprint.effectivePolygon
        guard localPoly.count >= 3 else { return false }

        guard let prev = lastPose else {
            let changed = rasterizePolygon(pose.worldPolygon(for: footprint))
            lastPose = pose
            return changed
        }

        let displacement = prev.center.distance(to: pose.center)
        let angleDelta = abs(PolygonMath.shortestAngleDelta(from: prev.yawRadians, to: pose.yawRadians))
        let dt = pose.timestamp - prev.timestamp

        // Reject sudden tracking jumps / long pauses so we never paint a false streak across the room.
        if displacement > maxContinuousJumpMeters || (prev.timestamp > 0 && pose.timestamp > 0 && dt > 1.0) {
            breakStroke()
            let changed = rasterizePolygon(pose.worldPolygon(for: footprint))
            lastPose = pose
            return changed
        }

        // Detect back-and-forth pass reversal (e.g. forward stroke followed by pull-back stroke).
        if displacement > cellSize * 0.75 {
            let dir = FloorPoint((pose.center.x - prev.center.x) / displacement, (pose.center.z - prev.center.z) / displacement)
            if let oldDir = lastSweepDir {
                let dot = oldDir.x * dir.x + oldDir.z * dir.z
                if dot < -0.35 || distanceSinceStrokeSplit > minMultiPassDistanceMeters {
                    // Split stroke so pulling back over the same strip cleanly registers Pass 2!
                    if dot < -0.35 {
                        advanceStrokeID()
                        distanceSinceStrokeSplit = 0
                        lastSweepDir = dir
                    }
                }
            } else {
                lastSweepDir = dir
            }
            distanceSinceStrokeSplit += displacement
        }

        let maxRadius = footprint.maxRadiusMeters
        var changed = false

        if angleDelta < 0.008 && displacement > 1e-4 {
            // Pure translation: exact 2D convex hull of start+end poses for convex shapes,
            // or fine substepping for arbitrary concave silhouettes.
            if footprint.shapeKind == .photoSilhouette {
                changed = sweepSubstepped(from: prev, to: pose, localPoly: localPoly, maxRadius: maxRadius)
            } else {
                let p0 = prev.worldPolygon(for: footprint)
                let p1 = pose.worldPolygon(for: footprint)
                let hull = PolygonMath.convexHull(p0 + p1)
                changed = rasterizePolygon(hull)
            }
        } else if displacement < 1e-4 && angleDelta < 1e-3 {
            changed = rasterizePolygon(pose.worldPolygon(for: footprint))
        } else {
            // Rotation + translation (diagonal twist, corner pivot, spin-in-place):
            // substep so the outermost corner advances at most 0.5 * cellSize per step.
            changed = sweepSubstepped(from: prev, to: pose, localPoly: localPoly, maxRadius: maxRadius)
        }

        travelDistanceMeters += Double(displacement)
        lastPose = pose
        return changed
    }

    private func sweepSubstepped(
        from prev: HeadPose2D,
        to pose: HeadPose2D,
        localPoly: [FloorPoint],
        maxRadius: Float
    ) -> Bool {
        let transDist = prev.center.distance(to: pose.center)
        let rotDist = abs(PolygonMath.shortestAngleDelta(from: prev.yawRadians, to: pose.yawRadians)) * maxRadius
        let totalCornerTravel = transDist + rotDist
        let stepTarget = cellSize * 0.45
        let steps = min(160, max(1, Int(ceil(totalCornerTravel / stepTarget))))

        var anyChanged = false
        for s in 1...steps {
            let t = Float(s) / Float(steps)
            let midCenter = FloorPoint.lerp(prev.center, pose.center, t: t)
            let midYaw = PolygonMath.lerpAngle(from: prev.yawRadians, to: pose.yawRadians, t: t)
            let c = cos(midYaw)
            let sn = sin(midYaw)
            let worldPoly = localPoly.map { p in
                FloorPoint(
                    midCenter.x + p.x * c - p.z * sn,
                    midCenter.z + p.x * sn + p.z * c
                )
            }
            if rasterizePolygon(worldPoly) {
                anyChanged = true
            }
        }
        return anyChanged
    }

    /// Scanline rasterizes an arbitrary simple polygon (convex OR concave) against the grid.
    @discardableResult
    private func rasterizePolygon(_ worldPoly: [FloorPoint]) -> Bool {
        let count = worldPoly.count
        guard count >= 3 else { return false }

        var minX = Float.greatestFiniteMagnitude
        var maxX = -Float.greatestFiniteMagnitude
        var minZ = Float.greatestFiniteMagnitude
        var maxZ = -Float.greatestFiniteMagnitude
        for p in worldPoly {
            if p.x < minX { minX = p.x }
            if p.x > maxX { maxX = p.x }
            if p.z < minZ { minZ = p.z }
            if p.z > maxZ { maxZ = p.z }
        }

        let invCell = 1.0 / cellSize
        let gxMin = max(0, Int(floor((minX - originX) * invCell)))
        let gxMax = min(width - 1, Int(floor((maxX - originX) * invCell)))
        let gzMin = max(0, Int(floor((minZ - originZ) * invCell)))
        let gzMax = min(height - 1, Int(floor((maxZ - originZ) * invCell)))

        guard gxMin <= gxMax, gzMin <= gzMax else { return false }

        var intersections: [Float] = []
        intersections.reserveCapacity(count)
        var anyChanged = false

        for gz in gzMin...gzMax {
            let wz = originZ + (Float(gz) + 0.5) * cellSize
            intersections.removeAll(keepingCapacity: true)

            var j = count - 1
            for i in 0..<count {
                let pi = worldPoly[i]
                let pj = worldPoly[j]
                if (pi.z > wz) != (pj.z > wz) {
                    let xInt = (pj.x - pi.x) * (wz - pi.z) / (pj.z - pi.z) + pi.x
                    intersections.append(xInt)
                }
                j = i
            }

            if intersections.count < 2 { continue }
            if intersections.count > 2 {
                intersections.sort()
            } else if intersections[0] > intersections[1] {
                intersections.swapAt(0, 1)
            }

            let rowOffset = gz * width
            var k = 0
            while k + 1 < intersections.count {
                let xStart = intersections[k]
                let xEnd = intersections[k + 1]
                let ix0 = max(gxMin, Int(ceil((xStart - originX) * invCell - 0.5)))
                let ix1 = min(gxMax, Int(floor((xEnd - originX) * invCell - 0.5)))
                if ix0 <= ix1 {
                    for gx in ix0...ix1 {
                        let idx = rowOffset + gx
                        let val = cells[idx]
                        if val == 0 { continue } // Outside scanned floor
                        if strokeStamps[idx] == currentStrokeID { continue }
                        strokeStamps[idx] = currentStrokeID

                        if val == 1 {
                            cells[idx] = 2
                            coveredCells += 1
                            anyChanged = true
                        } else if val == 2 {
                            cells[idx] = 3
                            multiPassCells += 1
                            anyChanged = true
                        } else if val == 3 {
                            cells[idx] = 4
                            anyChanged = true
                        }
                    }
                }
                k += 2
            }
        }

        if anyChanged {
            isDirty = true
            revision += 1
        }
        return anyChanged
    }

    /// World-to-normalized UV coordinate `(u, v)` where `v = 0` is `minZ` (top row of `CGImage`).
    public func worldToNormalized(_ point: FloorPoint) -> (u: Float, v: Float) {
        let u = (point.x - originX) / (Float(width) * cellSize)
        let v = (point.z - originZ) / (Float(height) * cellSize)
        return (u, v)
    }

    public func cellValue(at point: FloorPoint) -> UInt8 {
        let gx = Int(floor((point.x - originX) / cellSize))
        let gz = Int(floor((point.z - originZ) / cellSize))
        guard gx >= 0, gx < width, gz >= 0, gz < height else { return 0 }
        return cells[gz * width + gx]
    }

    public func isFloor(at point: FloorPoint) -> Bool {
        cellValue(at: point) != 0
    }

    public func stats(elapsedSeconds: TimeInterval) -> VacuumStats {
        let cellArea = Double(cellSize * cellSize)
        let total = max(0, totalFloorCells)
        let covFrac = total > 0 ? Double(coveredCells) / Double(total) : 0
        let multiFrac = total > 0 ? Double(multiPassCells) / Double(total) : 0
        return VacuumStats(
            totalFloorCells: total,
            coveredCells: coveredCells,
            multiPassCells: multiPassCells,
            totalFloorAreaM2: Double(total) * cellArea,
            coveredAreaM2: Double(coveredCells) * cellArea,
            multiPassAreaM2: Double(multiPassCells) * cellArea,
            coverageFraction: min(1.0, covFrac),
            multiPassFraction: min(1.0, multiFrac),
            elapsedSeconds: elapsedSeconds,
            travelDistanceMeters: travelDistanceMeters
        )
    }

    /// Updates the internal **premultiplied-alpha** RGBA pixel buffer using the chosen color theme.
    /// Premultiplying RGB by `alpha / 255` prevents CoreGraphics/RealityKit from clamping pixels where `RGB > A`
    /// into opaque blown-out colors!
    public func renderRGBA(theme: CoverageTheme, showSubtleGrid: Bool = true) -> [UInt8] {
        let gridInterval = max(1, Int(round(0.50 / cellSize))) // 50 cm subtle architectural grid
        let count = width * height
        if rgbaBuffer.count != count * 4 {
            rgbaBuffer = [UInt8](repeating: 0, count: count * 4)
        }

        for gz in 0..<height {
            let row = gz * width
            let onZLine = showSubtleGrid && (gz % gridInterval == 0)
            for gx in 0..<width {
                let idx = row + gx
                let val = cells[idx]
                let px = idx * 4
                if val == 0 {
                    rgbaBuffer[px] = 0
                    rgbaBuffer[px + 1] = 0
                    rgbaBuffer[px + 2] = 0
                    rgbaBuffer[px + 3] = 0
                    continue
                }
                let isGrid = onZLine || (showSubtleGrid && (gx % gridInterval == 0))
                let isBorder = borderMask[idx] != 0
                let (r, g, b, a) = theme.rgba(cellValue: val, isBorder: isBorder, isGridLine: isGrid)
                if a == 0 {
                    rgbaBuffer[px] = 0
                    rgbaBuffer[px + 1] = 0
                    rgbaBuffer[px + 2] = 0
                    rgbaBuffer[px + 3] = 0
                } else {
                    rgbaBuffer[px] = UInt8((UInt16(r) * UInt16(a) + 127) / 255)
                    rgbaBuffer[px + 1] = UInt8((UInt16(g) * UInt16(a) + 127) / 255)
                    rgbaBuffer[px + 2] = UInt8((UInt16(b) * UInt16(a) + 127) / 255)
                    rgbaBuffer[px + 3] = a
                }
            }
        }
        isDirty = false
        return rgbaBuffer
    }

    /// Builds a `CGImage` ready for RealityKit `TextureResource.replace(withImage:)` and SwiftUI previews.
    public func makeCGImage(theme: CoverageTheme, showSubtleGrid: Bool = true) -> CGImage? {
        let pixels = renderRGBA(theme: theme, showSubtleGrid: showSubtleGrid)
        let bytesPerRow = width * 4
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        let data = Data(pixels)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}

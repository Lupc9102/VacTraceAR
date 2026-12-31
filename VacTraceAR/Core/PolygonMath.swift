import Foundation

/// Pure 2D geometry helpers used by floor scanning, photo contour extraction,
/// LiDAR head orientation PCA, and exact swept-footprint rasterization.
public enum PolygonMath {
    @inline(__always)
    public static func normalizeAngle(_ radians: Float) -> Float {
        var a = radians.truncatingRemainder(dividingBy: 2 * .pi)
        if a > .pi { a -= 2 * .pi }
        if a < -.pi { a += 2 * .pi }
        return a
    }

    @inline(__always)
    public static func shortestAngleDelta(from a: Float, to b: Float) -> Float {
        normalizeAngle(b - a)
    }

    @inline(__always)
    public static func lerpAngle(from a: Float, to b: Float, t: Float) -> Float {
        normalizeAngle(a + shortestAngleDelta(from: a, to: b) * t)
    }

    /// Aligns an undirected axis angle `candidate` (defined mod π) to match `reference` within `±π/2`.
    @inline(__always)
    public static func alignUndirectedAxis(_ candidate: Float, near reference: Float) -> Float {
        let delta = shortestAngleDelta(from: reference, to: candidate)
        if delta > .pi * 0.5 {
            return normalizeAngle(candidate - .pi)
        } else if delta < -.pi * 0.5 {
            return normalizeAngle(candidate + .pi)
        }
        return normalizeAngle(candidate)
    }

    @inline(__always)
    public static func cross(_ o: FloorPoint, _ a: FloorPoint, _ b: FloorPoint) -> Float {
        (a.x - o.x) * (b.z - o.z) - (a.z - o.z) * (b.x - o.x)
    }

    /// Shoelace signed area (positive for CCW in `(x, z)`).
    public static func signedArea(_ polygon: [FloorPoint]) -> Float {
        guard polygon.count >= 3 else { return 0 }
        var sum: Float = 0
        var j = polygon.count - 1
        for i in 0..<polygon.count {
            sum += polygon[j].x * polygon[i].z - polygon[i].x * polygon[j].z
            j = i
        }
        return sum * 0.5
    }

    public static func centroid(_ points: [FloorPoint]) -> FloorPoint {
        guard !points.isEmpty else { return FloorPoint(0, 0) }
        var sx: Float = 0
        var sz: Float = 0
        for p in points {
            sx += p.x
            sz += p.z
        }
        let inv = 1.0 / Float(points.count)
        return FloorPoint(sx * inv, sz * inv)
    }

    /// Andrew's monotone chain 2D convex hull in CCW order.
    public static func convexHull(_ points: [FloorPoint]) -> [FloorPoint] {
        if points.count <= 2 { return points }
        let sorted = points.sorted {
            if $0.x != $1.x { return $0.x < $1.x }
            return $0.z < $1.z
        }
        // Deduplicate exact points
        var unique: [FloorPoint] = []
        unique.reserveCapacity(sorted.count)
        for p in sorted {
            if let last = unique.last, abs(last.x - p.x) < 1e-6 && abs(last.z - p.z) < 1e-6 {
                continue
            }
            unique.append(p)
        }
        if unique.count <= 2 { return unique }

        var lower: [FloorPoint] = []
        lower.reserveCapacity(unique.count)
        for p in unique {
            while lower.count >= 2 && cross(lower[lower.count - 2], lower[lower.count - 1], p) <= 0 {
                lower.removeLast()
            }
            lower.append(p)
        }

        var upper: [FloorPoint] = []
        upper.reserveCapacity(unique.count)
        for p in unique.reversed() {
            while upper.count >= 2 && cross(upper[upper.count - 2], upper[upper.count - 1], p) <= 0 {
                upper.removeLast()
            }
            upper.append(p)
        }

        lower.removeLast()
        upper.removeLast()
        return lower + upper
    }

    /// Even-odd point-in-polygon check supporting both convex and concave simple polygons.
    @inline(__always)
    public static func contains(point: FloorPoint, in polygon: [FloorPoint]) -> Bool {
        let count = polygon.count
        guard count >= 3 else { return false }
        var inside = false
        var j = count - 1
        for i in 0..<count {
            let pi = polygon[i]
            let pj = polygon[j]
            let intersects = ((pi.z > point.z) != (pj.z > point.z))
            if intersects {
                let xIntersect = (pj.x - pi.x) * (point.z - pi.z) / (pj.z - pi.z) + pi.x
                if point.x < xIntersect {
                    inside.toggle()
                }
            }
            j = i
        }
        return inside
    }

    /// Ramer–Douglas–Peucker closed-polygon simplification.
    public static func simplifyClosedPolygon(_ points: [FloorPoint], epsilon: Float) -> [FloorPoint] {
        guard points.count > 4 else { return points }
        // Split at farthest pair
        var splitIndex = points.count / 2
        var maxDist: Float = -1
        for i in 1..<points.count {
            let d = points[0].distance(to: points[i])
            if d > maxDist {
                maxDist = d
                splitIndex = i
            }
        }
        let firstHalf = Array(points[0...splitIndex])
        let secondHalf = Array(points[splitIndex..<points.count]) + [points[0]]
        let s1 = rdpOpen(firstHalf, epsilon: epsilon)
        let s2 = rdpOpen(secondHalf, epsilon: epsilon)
        return Array(s1.dropLast()) + Array(s2.dropLast())
    }

    private static func rdpOpen(_ pts: [FloorPoint], epsilon: Float) -> [FloorPoint] {
        guard pts.count > 2 else { return pts }
        let start = pts[0]
        let end = pts[pts.count - 1]
        var maxD: Float = 0
        var index = 0
        for i in 1..<(pts.count - 1) {
            let d = perpendicularDistance(pts[i], lineStart: start, lineEnd: end)
            if d > maxD {
                maxD = d
                index = i
            }
        }
        if maxD > epsilon {
            let left = rdpOpen(Array(pts[0...index]), epsilon: epsilon)
            let right = rdpOpen(Array(pts[index..<pts.count]), epsilon: epsilon)
            return Array(left.dropLast()) + right
        } else {
            return [start, end]
        }
    }

    @inline(__always)
    public static func perpendicularDistance(_ p: FloorPoint, lineStart a: FloorPoint, lineEnd b: FloorPoint) -> Float {
        let dx = b.x - a.x
        let dz = b.z - a.z
        let lenSq = dx * dx + dz * dz
        if lenSq < 1e-10 {
            return p.distance(to: a)
        }
        return abs(dx * (a.z - p.z) - (a.x - p.x) * dz) / sqrt(lenSq)
    }

    public struct PCAResult: Sendable, Equatable {
        public let center: FloorPoint
        /// Undirected angle (mod π) of the major axis.
        public let majorAxisAngle: Float
        /// Approximate physical extent along major axis (using 96% quantile / span).
        public let majorExtent: Float
        /// Approximate physical extent along minor axis.
        public let minorExtent: Float
        /// Ratio of major eigenvalue to minor eigenvalue (`>= 1`).
        public let elongationRatio: Float
    }

    /// 2D Principal Component Analysis on a set of ground-plane points.
    /// Returns the exact orientation of the vacuum head's wide axis plus physical extents.
    public static func computePCA(_ points: [FloorPoint]) -> PCAResult? {
        guard points.count >= 3 else { return nil }
        let c = centroid(points)

        var cxx: Float = 0
        var cxz: Float = 0
        var czz: Float = 0
        for p in points {
            let dx = p.x - c.x
            let dz = p.z - c.z
            cxx += dx * dx
            cxz += dx * dz
            czz += dz * dz
        }
        let inv = 1.0 / Float(points.count)
        cxx *= inv
        cxz *= inv
        czz *= inv

        let trace = cxx + czz
        let diff = cxx - czz
        let disc = sqrt(max(0, diff * diff + 4 * cxz * cxz))
        let lambda1 = max(1e-8, 0.5 * (trace + disc))
        let lambda2 = max(1e-8, 0.5 * (trace - disc))
        let angle = 0.5 * atan2(2 * cxz, cxx - czz)

        let ux = cos(angle)
        let uz = sin(angle)
        let vx = -uz
        let vz = ux

        var uVals: [Float] = []
        var vVals: [Float] = []
        uVals.reserveCapacity(points.count)
        vVals.reserveCapacity(points.count)
        for p in points {
            let dx = p.x - c.x
            let dz = p.z - c.z
            uVals.append(dx * ux + dz * uz)
            vVals.append(dx * vx + dz * vz)
        }
        uVals.sort()
        vVals.sort()

        let loIdx = max(0, Int(Float(points.count - 1) * 0.02))
        let hiIdx = min(points.count - 1, Int(Float(points.count - 1) * 0.98))
        let majorExtent = max(0, uVals[hiIdx] - uVals[loIdx])
        let minorExtent = max(0, vVals[hiIdx] - vVals[loIdx])

        return PCAResult(
            center: c,
            majorAxisAngle: normalizeAngle(angle),
            majorExtent: majorExtent,
            minorExtent: minorExtent,
            elongationRatio: sqrt(lambda1 / lambda2)
        )
    }

    public struct OrientedRect2D: Sendable, Equatable {
        public let center: FloorPoint
        /// Always the longer physical side (`width >= depth`), aligned along local `+X`.
        public let width: Float
        /// Always the shorter physical side (`depth <= width`), aligned along local `+Z`.
        public let depth: Float
        /// Angle in radians of the wide axis (`width`) relative to world `+X`.
        public let yawRadians: Float
        /// 4 rectangle corners in world `(x, z)` order: `(-hw,-hd), (+hw,-hd), (+hw,+hd), (-hw,+hd)` rotated by `yawRadians`.
        public let corners: [FloorPoint]
        public var area: Float { width * depth }
    }

    /// Computes the exact minimum-area enclosing oriented rectangle (rotating calipers on convex hull).
    /// Always aligns the longer side along `width` (`yawRadians`).
    public static func minAreaOrientedRect(_ points: [FloorPoint]) -> OrientedRect2D? {
        guard points.count >= 3 else { return nil }
        let hull = convexHull(points)
        guard hull.count >= 3 else { return nil }

        var bestArea: Float = .greatestFiniteMagnitude
        var bestAngle: Float = 0
        var bestW: Float = 0
        var bestD: Float = 0
        var bestMinU: Float = 0
        var bestMaxU: Float = 0
        var bestMinV: Float = 0
        var bestMaxV: Float = 0

        for i in 0..<hull.count {
            let a = hull[i]
            let b = hull[(i + 1) % hull.count]
            let angle = atan2(b.z - a.z, b.x - a.x)
            let ca = cos(-angle)
            let sa = sin(-angle)
            var minU: Float = .greatestFiniteMagnitude
            var maxU: Float = -.greatestFiniteMagnitude
            var minV: Float = .greatestFiniteMagnitude
            var maxV: Float = -.greatestFiniteMagnitude
            for p in hull {
                let u = p.x * ca - p.z * sa
                let v = p.x * sa + p.z * ca
                if u < minU { minU = u }
                if u > maxU { maxU = u }
                if v < minV { minV = v }
                if v > maxV { maxV = v }
            }
            let w = maxU - minU
            let d = maxV - minV
            let area = w * d
            if area < bestArea && area > 1e-6 {
                bestArea = area
                bestAngle = angle
                bestW = w
                bestD = d
                bestMinU = minU
                bestMaxU = maxU
                bestMinV = minV
                bestMaxV = maxV
            }
        }

        guard bestW > 1e-4, bestD > 1e-4 else { return nil }

        // Transform center back from rotated frame to world coordinates.
        let midU = (bestMinU + bestMaxU) * 0.5
        let midV = (bestMinV + bestMaxV) * 0.5
        let cw = cos(bestAngle)
        let sw = sin(bestAngle)
        let center = FloorPoint(midU * cw - midV * sw, midU * sw + midV * cw)

        var width = bestW
        var depth = bestD
        var yaw = bestAngle
        if depth > width {
            swap(&width, &depth)
            yaw += .pi * 0.5
        }
        yaw = normalizeAngle(yaw)

        let hw = width * 0.5
        let hd = depth * 0.5
        let cy = cos(yaw)
        let sy = sin(yaw)
        let localCorners = [
            FloorPoint(-hw, -hd),
            FloorPoint(hw, -hd),
            FloorPoint(hw, hd),
            FloorPoint(-hw, hd)
        ]
        let corners = localCorners.map { p in
            FloorPoint(center.x + p.x * cy - p.z * sy, center.z + p.x * sy + p.z * cy)
        }

        return OrientedRect2D(
            center: center,
            width: width,
            depth: depth,
            yawRadians: yaw,
            corners: corners
        )
    }

    /// Computes normalized minimum-area bounding box angle so a top-down silhouette photo
    /// has its widest side aligned along local `X` (`[-0.5, 0.5]`).
    public static func canonicalizeSilhouette(_ contour: [FloorPoint], maxVertices: Int = 32) -> (points: [FloorPoint], aspectWidthOverDepth: Float)? {
        guard contour.count >= 3 else { return nil }
        let hull = convexHull(contour)
        guard hull.count >= 3 else { return nil }

        // Rotating calipers via hull edge angles to find minimum-area enclosing rectangle.
        var bestArea: Float = .greatestFiniteMagnitude
        var bestAngle: Float = 0
        var bestW: Float = 1
        var bestD: Float = 1
        var bestMinU: Float = 0
        var bestMaxU: Float = 0
        var bestMinV: Float = 0
        var bestMaxV: Float = 0

        for i in 0..<hull.count {
            let a = hull[i]
            let b = hull[(i + 1) % hull.count]
            let angle = atan2(b.z - a.z, b.x - a.x)
            let ca = cos(-angle)
            let sa = sin(-angle)
            var minU: Float = .greatestFiniteMagnitude
            var maxU: Float = -.greatestFiniteMagnitude
            var minV: Float = .greatestFiniteMagnitude
            var maxV: Float = -.greatestFiniteMagnitude
            for p in hull {
                let u = p.x * ca - p.z * sa
                let v = p.x * sa + p.z * ca
                if u < minU { minU = u }
                if u > maxU { maxU = u }
                if v < minV { minV = v }
                if v > maxV { maxV = v }
            }
            let w = maxU - minU
            let d = maxV - minV
            let area = w * d
            if area < bestArea && area > 1e-6 {
                bestArea = area
                bestAngle = angle
                bestW = w
                bestD = d
                bestMinU = minU
                bestMaxU = maxU
                bestMinV = minV
                bestMaxV = maxV
            }
        }

        // Rotate so the wider dimension runs along local X
        var rotAngle = -bestAngle
        var finalW = bestW
        var finalD = bestD
        var midU = (bestMinU + bestMaxU) * 0.5
        var midV = (bestMinV + bestMaxV) * 0.5
        let rotateExtra90 = bestD > bestW
        if rotateExtra90 {
            rotAngle += .pi * 0.5
            swap(&finalW, &finalD)
            let oldMidU = midU
            midU = -midV
            midV = oldMidU
        }

        guard finalW > 1e-5, finalD > 1e-5 else { return nil }
        let ca = cos(rotAngle)
        let sa = sin(rotAngle)

        let simplified = simplifyClosedPolygon(contour, epsilon: max(bestW, bestD) * 0.015)
        var out = simplified.map { p -> FloorPoint in
            let u = p.x * ca - p.z * sa
            let v = p.x * sa + p.z * ca
            return FloorPoint(
                (u - midU) / finalW,
                (v - midV) / finalD
            )
        }

        if out.count > maxVertices {
            let step = Float(out.count) / Float(maxVertices)
            out = (0..<maxVertices).map { out[min(out.count - 1, Int(Float($0) * step))] }
        }

        return (points: out, aspectWidthOverDepth: finalW / finalD)
    }
}

import Foundation
import simd

/// 2D point on the horizontal floor plane (`x` = world X, `z` = world Z, in meters).
public struct FloorPoint: Sendable, Equatable, Codable, Hashable {
    public var x: Float
    public var z: Float

    public init(_ x: Float, _ z: Float) {
        self.x = x
        self.z = z
    }

    public init(world: SIMD3<Float>) {
        self.x = world.x
        self.z = world.z
    }

    @inline(__always)
    public func distance(to other: FloorPoint) -> Float {
        hypot(x - other.x, z - other.z)
    }

    @inline(__always)
    public func length() -> Float {
        hypot(x, z)
    }

    @inline(__always)
    public static func + (lhs: FloorPoint, rhs: FloorPoint) -> FloorPoint {
        FloorPoint(lhs.x + rhs.x, lhs.z + rhs.z)
    }

    @inline(__always)
    public static func - (lhs: FloorPoint, rhs: FloorPoint) -> FloorPoint {
        FloorPoint(lhs.x - rhs.x, lhs.z - rhs.z)
    }

    @inline(__always)
    public static func * (lhs: FloorPoint, rhs: Float) -> FloorPoint {
        FloorPoint(lhs.x * rhs, lhs.z * rhs)
    }

    @inline(__always)
    public static func lerp(_ a: FloorPoint, _ b: FloorPoint, t: Float) -> FloorPoint {
        FloorPoint(a.x + (b.x - a.x) * t, a.z + (b.z - a.z) * t)
    }
}

/// 2D pose of the vacuum head on the floor plane.
/// Local `+X` runs along the nozzle's wide brush bar; local `+Z` runs front-to-back (travel direction when pushing straight).
/// Yaw `0` means the brush bar lies along world `+X` and pushes straight along world `±Z`.
public struct HeadPose2D: Sendable, Equatable {
    public var center: FloorPoint
    public var yawRadians: Float
    public var elevationMeters: Float
    public var confidence: Float
    public var timestamp: TimeInterval

    public init(
        center: FloorPoint,
        yawRadians: Float,
        elevationMeters: Float = 0,
        confidence: Float = 1,
        timestamp: TimeInterval = 0
    ) {
        self.center = center
        self.yawRadians = PolygonMath.normalizeAngle(yawRadians)
        self.elevationMeters = elevationMeters
        self.confidence = confidence
        self.timestamp = timestamp
    }

    /// World-space direction along the wide brush bar (local +X).
    public var widthAxis: FloorPoint {
        FloorPoint(cos(yawRadians), sin(yawRadians))
    }

    /// World-space direction perpendicular to the brush bar (local +Z).
    public var forwardAxis: FloorPoint {
        FloorPoint(-sin(yawRadians), cos(yawRadians))
    }

    public func transformLocal(_ p: FloorPoint) -> FloorPoint {
        let c = cos(yawRadians)
        let s = sin(yawRadians)
        return FloorPoint(
            center.x + p.x * c - p.z * s,
            center.z + p.x * s + p.z * c
        )
    }

    public func worldPolygon(for footprint: HeadFootprint) -> [FloorPoint] {
        footprint.effectivePolygon.map { transformLocal($0) }
    }
}

public enum HeadShapeKind: String, CaseIterable, Identifiable, Sendable, Codable {
    case trapezoidNozzle = "trapezoid"
    case rectangle = "rectangle"
    case roundedBar = "rounded"
    case photoSilhouette = "silhouette"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .trapezoidNozzle: return "Swivel"
        case .rectangle: return "Rect"
        case .roundedBar: return "Oval"
        case .photoSilhouette: return "Cutout"
        }
    }

    public var subtitle: String {
        switch self {
        case .trapezoidNozzle: return "Best for 3/4 nozzle photos"
        case .rectangle: return "Classic brush bar footprint"
        case .roundedBar: return "Soft rounded bumper"
        case .photoSilhouette: return "Exact top-down mask contour"
        }
    }
}

public struct HeadPreset: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let widthCm: Float
    public let depthCm: Float
    public let suctionWidthRatio: Float
    public let shape: HeadShapeKind

    public static let all: [HeadPreset] = [
        HeadPreset(id: "standard-swivel", name: "Standard Swivel", widthCm: 28, depthCm: 10.5, suctionWidthRatio: 0.92, shape: .trapezoidNozzle),
        HeadPreset(id: "wide-hardfloor", name: "Wide Hard-Floor", widthCm: 33, depthCm: 8.5, suctionWidthRatio: 0.94, shape: .trapezoidNozzle),
        HeadPreset(id: "motorized-bar", name: "Turbo Brush", widthCm: 26, depthCm: 12, suctionWidthRatio: 0.88, shape: .rectangle),
        HeadPreset(id: "compact-mini", name: "Compact / Stairs", widthCm: 18, depthCm: 8, suctionWidthRatio: 0.90, shape: .roundedBar),
        HeadPreset(id: "crevice-tool", name: "Crevice Tool", widthCm: 4.5, depthCm: 16, suctionWidthRatio: 0.95, shape: .rectangle)
    ]
}

/// Parametric + silhouette representation of a vacuum head footprint in head-local meters.
public struct HeadFootprint: Sendable, Equatable, Codable {
    public var name: String
    public var widthMeters: Float
    public var depthMeters: Float
    /// Fraction of the outer nozzle shell width that actually has suction/brush contact.
    public var suctionWidthRatio: Float
    /// Fraction of depth representing the active cleaning strip (1.0 = full head shell).
    public var suctionDepthRatio: Float
    public var shapeKind: HeadShapeKind
    /// Normalized silhouette polygon in local space `[-0.5, 0.5]` along width (`x`) and depth (`z`).
    public var normalizedSilhouette: [FloorPoint]?
    /// Dominant linear RGB colors extracted from the vacuum head photo (0...1).
    public var dominantColorRGB: [Float]?

    public init(
        name: String = "Standard Swivel",
        widthMeters: Float = 0.28,
        depthMeters: Float = 0.105,
        suctionWidthRatio: Float = 0.92,
        suctionDepthRatio: Float = 1.0,
        shapeKind: HeadShapeKind = .trapezoidNozzle,
        normalizedSilhouette: [FloorPoint]? = nil,
        dominantColorRGB: [Float]? = nil
    ) {
        self.name = name
        self.widthMeters = max(0.025, min(0.80, widthMeters))
        self.depthMeters = max(0.020, min(0.45, depthMeters))
        self.suctionWidthRatio = max(0.40, min(1.0, suctionWidthRatio))
        self.suctionDepthRatio = max(0.30, min(1.0, suctionDepthRatio))
        self.shapeKind = shapeKind
        self.normalizedSilhouette = normalizedSilhouette
        self.dominantColorRGB = dominantColorRGB
    }

    public var effectiveWidthMeters: Float {
        widthMeters * suctionWidthRatio
    }

    public var effectiveDepthMeters: Float {
        depthMeters * suctionDepthRatio
    }

    /// Local-space polygon of the full physical shell (used for AR visual outline).
    public var shellPolygon: [FloorPoint] {
        buildPolygon(width: widthMeters, depth: depthMeters)
    }

    /// Local-space polygon of the active cleaning footprint (used for floor coverage sweeping).
    public var effectivePolygon: [FloorPoint] {
        buildPolygon(width: effectiveWidthMeters, depth: effectiveDepthMeters)
    }

    /// Distance from center `(0, 0)` to the farthest polygon vertex (for rotation substep sizing).
    public var maxRadiusMeters: Float {
        effectivePolygon.reduce(Float(0)) { max($0, $1.length()) }
    }

    public var footprintAreaSquareMeters: Float {
        abs(PolygonMath.signedArea(effectivePolygon))
    }

    private func buildPolygon(width: Float, depth: Float) -> [FloorPoint] {
        if shapeKind == .photoSilhouette, let raw = normalizedSilhouette, raw.count >= 3 {
            return raw.map { FloorPoint($0.x * width, $0.z * depth) }
        }

        let hw = width * 0.5
        let hd = depth * 0.5

        switch shapeKind {
        case .rectangle, .photoSilhouette:
            return [
                FloorPoint(-hw, -hd),
                FloorPoint(hw, -hd),
                FloorPoint(hw, hd),
                FloorPoint(-hw, hd)
            ]

        case .trapezoidNozzle:
            // Modeled after a standard wide swivel hard-floor / carpet nozzle:
            // slightly tapered rear shoulders, beveled front corners, flat leading brush edge.
            let rearInset = hw * 0.10
            let cornerCut = min(hw * 0.08, hd * 0.28)
            return [
                FloorPoint(-hw + cornerCut, -hd),
                FloorPoint(hw - cornerCut, -hd),
                FloorPoint(hw, -hd + cornerCut),
                FloorPoint(hw - rearInset * 0.25, hd * 0.25),
                FloorPoint(hw - rearInset, hd),
                FloorPoint(-hw + rearInset, hd),
                FloorPoint(-hw + rearInset * 0.25, hd * 0.25),
                FloorPoint(-hw, -hd + cornerCut)
            ]

        case .roundedBar:
            let segments = 16
            let r = min(hd, hw * 0.45)
            let innerHW = max(0, hw - r)
            var pts: [FloorPoint] = []
            pts.reserveCapacity(segments)
            let halfSeg = segments / 2
            for i in 0..<halfSeg {
                let a = -Float.pi * 0.5 + Float(i) * (Float.pi / Float(halfSeg - 1))
                pts.append(FloorPoint(innerHW + cos(a) * r, sin(a) * r))
            }
            for i in 0..<halfSeg {
                let a = Float.pi * 0.5 + Float(i) * (Float.pi / Float(halfSeg - 1))
                pts.append(FloorPoint(-innerHW + cos(a) * r, sin(a) * r))
            }
            return pts
        }
    }
}

public enum CoverageTheme: String, CaseIterable, Identifiable, Sendable, Codable {
    case blueToGreen
    case blueToClear
    case blueToHeatmap

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .blueToGreen: return "Blue → Green"
        case .blueToClear: return "Blue → Clear"
        case .blueToHeatmap: return "Heatmap"
        }
    }

    /// Returns straight RGBA `(0...255)` for a grid cell value (premultiplied inside `CoverageGrid.renderRGBA`):
    /// `0` = outside floor / furniture cutout, `1` = uncovered, `2` = 1 pass, `3` = 2 passes, `4+` = 3+ passes.
    public func rgba(cellValue: UInt8, isBorder: Bool, isGridLine: Bool) -> (UInt8, UInt8, UInt8, UInt8) {
        if cellValue == 0 {
            return (0, 0, 0, 0)
        }
        if isBorder {
            if cellValue == 1 {
                return (100, 200, 255, 130)
            } else {
                switch self {
                case .blueToClear:
                    return (90, 235, 170, 55)
                case .blueToGreen, .blueToHeatmap:
                    return (80, 240, 160, 135)
                }
            }
        }
        switch self {
        case .blueToClear:
            switch cellValue {
            case 1:
                // Crystal-clear translucent blue (~29% opacity) so wood/tile/carpet shows cleanly underneath!
                return isGridLine ? (120, 200, 255, 92) : (30, 132, 255, 74)
            default:
                // Vacuumed -> completely clear, showing bare real floor with zero blue overlay!
                return (0, 0, 0, 0)
            }
        case .blueToGreen:
            switch cellValue {
            case 1:
                return isGridLine ? (120, 200, 255, 92) : (30, 132, 255, 74)
            case 2:
                return isGridLine ? (100, 238, 165, 95) : (26, 210, 125, 82)
            case 3:
                return (20, 224, 142, 102)
            default:
                return (16, 235, 168, 118)
            }
        case .blueToHeatmap:
            switch cellValue {
            case 1:
                return isGridLine ? (120, 200, 255, 92) : (30, 120, 255, 76)
            case 2:
                return (28, 214, 176, 84)
            case 3:
                return (68, 228, 92, 100)
            default:
                return (248, 206, 54, 118)
            }
        }
    }
}

public enum TrackingMode: String, CaseIterable, Identifiable, Sendable {
    case boxTrack = "box"
    case aimReticle = "aim"
    case wandMount = "wand"
    case manualTest = "manual"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .boxTrack: return "Box Track"
        case .aimReticle: return "Aim Reticle"
        case .wandMount: return "Wand Clip"
        case .manualTest: return "Manual Dial"
        }
    }

    public var shortName: String {
        switch self {
        case .boxTrack: return "Box"
        case .aimReticle: return "Aim"
        case .wandMount: return "Wand"
        case .manualTest: return "Test"
        }
    }

    public var symbolName: String {
        switch self {
        case .boxTrack: return "rectangle.dashed.badge.record"
        case .aimReticle: return "scope"
        case .wandMount: return "iphone.gen3"
        case .manualTest: return "dial.medium.fill"
        }
    }
}

public enum YawControlMode: String, CaseIterable, Identifiable, Sendable {
    case autoTravel = "auto"
    case matchPhone = "phone"
    case manualOffset = "manual"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .autoTravel: return "Follow Path"
        case .matchPhone: return "Match Phone"
        case .manualOffset: return "Lock Angle"
        }
    }
}

public enum AppStage: Sendable, Equatable {
    case scanningFloor
    case aligningFloor
    case drawingHeadBox
    case vacuuming
    case summary
}

/// Pure rigid SE(2) + height alignment transform for lining up a scanned RoomPlan floor plan
/// with the real room without ever resizing it (`scale` is strictly fixed at `1.0×`).
public struct FloorRigidTransform: Sendable, Equatable {
    /// Center of rotation in floor-grid local `(x, z)` meters (typically the room center).
    public var pivot: FloorPoint
    public var offsetX: Float
    public var offsetZ: Float
    public var yawRadians: Float
    public var floorY: Float

    public init(
        pivot: FloorPoint = FloorPoint(0, 0),
        offsetX: Float = 0,
        offsetZ: Float = 0,
        yawRadians: Float = 0,
        floorY: Float = -1.1
    ) {
        self.pivot = pivot
        self.offsetX = offsetX
        self.offsetZ = offsetZ
        self.yawRadians = PolygonMath.normalizeAngle(yawRadians)
        self.floorY = floorY
    }

    /// Maps a point in grid/floor-plan coordinates into aligned AR world coordinates.
    public func floorToWorld(_ local: FloorPoint) -> FloorPoint {
        let dx = local.x - pivot.x
        let dz = local.z - pivot.z
        let c = cos(yawRadians)
        let s = sin(yawRadians)
        return FloorPoint(
            pivot.x + offsetX + dx * c - dz * s,
            pivot.z + offsetZ + dx * s + dz * c
        )
    }

    /// Maps an AR world point into grid/floor-plan coordinates (inverse of `floorToWorld`).
    public func worldToFloor(_ world: FloorPoint) -> FloorPoint {
        let dx = world.x - (pivot.x + offsetX)
        let dz = world.z - (pivot.z + offsetZ)
        let c = cos(-yawRadians)
        let s = sin(-yawRadians)
        return FloorPoint(
            pivot.x + dx * c - dz * s,
            pivot.z + dx * s + dz * c
        )
    }

    /// Maps an AR world head pose into grid/floor-plan coordinates so coverage painting
    /// and minimap indicators always match the manually aligned room plan & bed cutouts!
    public func worldToFloor(_ pose: HeadPose2D) -> HeadPose2D {
        HeadPose2D(
            center: worldToFloor(pose.center),
            yawRadians: PolygonMath.normalizeAngle(pose.yawRadians - yawRadians),
            elevationMeters: pose.elevationMeters,
            confidence: pose.confidence,
            timestamp: pose.timestamp
        )
    }
}

/// Real-world measurement computed by raycasting the 4 corners of a screen-drawn box onto `y = floorY`.
public struct BoxCalibrationResult: Sendable, Equatable {
    public let center: FloorPoint
    public let widthMeters: Float
    public let depthMeters: Float
    public let yawRadians: Float
    /// Normalized UIKit portrait rect `(0...1)` with top-left origin.
    public let normalizedScreenRect: [Float]

    public init(
        center: FloorPoint,
        widthMeters: Float,
        depthMeters: Float,
        yawRadians: Float,
        normalizedScreenRect: [Float]
    ) {
        self.center = center
        self.widthMeters = widthMeters
        self.depthMeters = depthMeters
        self.yawRadians = yawRadians
        self.normalizedScreenRect = normalizedScreenRect
    }
}

public struct VacuumStats: Sendable, Equatable {
    public var totalFloorCells: Int
    public var coveredCells: Int
    public var multiPassCells: Int
    public var totalFloorAreaM2: Double
    public var coveredAreaM2: Double
    public var multiPassAreaM2: Double
    public var coverageFraction: Double
    public var multiPassFraction: Double
    public var elapsedSeconds: TimeInterval
    public var travelDistanceMeters: Double

    public static let empty = VacuumStats(
        totalFloorCells: 0,
        coveredCells: 0,
        multiPassCells: 0,
        totalFloorAreaM2: 0,
        coveredAreaM2: 0,
        multiPassAreaM2: 0,
        coverageFraction: 0,
        multiPassFraction: 0,
        elapsedSeconds: 0,
        travelDistanceMeters: 0
    )

    public var coveragePercent: Double {
        coverageFraction * 100.0
    }
}

public struct TrackingDiagnostics: Sendable, Equatable {
    public var statusText: String
    public var isLocked: Bool
    public var isLifted: Bool
    public var confidence: Float
    public var detectedMajorCm: Float
    public var detectedMinorCm: Float
    public var yawDegrees: Float

    public static let idle = TrackingDiagnostics(
        statusText: "Searching for head…",
        isLocked: false,
        isLifted: false,
        confidence: 0,
        detectedMajorCm: 0,
        detectedMinorCm: 0,
        yawDegrees: 0
    )
}

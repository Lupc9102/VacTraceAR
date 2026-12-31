import Foundation
@preconcurrency import ARKit
@preconcurrency import RealityKit
@preconcurrency import RoomPlan
import SwiftUI
import UIKit
import simd
import Combine

private struct FramePoseUpdate: Sendable {
    let cameraTransform: simd_float4x4
    let timestamp: TimeInterval
    let detection: HeadDetectionResult?
    let screenQuadNormalized: [CGPoint]?
    let reticleFloorPoint: FloorPoint?
}

/// Live result of snapping a user-drawn box to the vacuum head's pixel-contrast rectangle.
public struct ContrastSnapPreview: Sendable {
    public let widthMeters: Float
    public let depthMeters: Float
    public let yawRadians: Float
    public let center: FloorPoint
    public let confidence: Float
    public let foregroundYCbCr: [Float]
    /// 4 perspective-projected screen corners in normalized viewport coords (`0...1`, top-left origin).
    public let screenQuadNormalized: [CGPoint]
    /// Raw top-left normalized box matching the snapped quad (for seeding `VNTrackObjectRequest`).
    public let visionRect: CGRect
}

/// Off-main-thread ARKit session delegate attached **after** RoomPlan stops scanning.
/// Runs Apple Vision `VNTrackObjectRequest` + constrained LiDAR-elevation 2D PCA synchronously
/// on `queue` so `ARFrame` buffers are returned immediately with zero lag.
private final class ARFrameBridge: NSObject, ARSessionDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "com.vactrace.arprocessing", qos: .userInteractive)
    let tracker = BoxObjectTracker()

    private let stateLock = NSLock()
    private var stage: AppStage = .scanningFloor
    private var trackingMode: TrackingMode = .boxTrack
    private var isPaused: Bool = false
    private var lockedFloorY: Float?
    private var footprint = HeadFootprint()
    private var contrastSensitivity: Float = 0.50
    private var viewportSize = CGSize(width: 390, height: 844)
    private var lastEmit: TimeInterval = 0

    var onFramePose: (@Sendable (FramePoseUpdate) -> Void)?
    var onSessionError: (@Sendable (String) -> Void)?

    func configure(
        stage: AppStage,
        trackingMode: TrackingMode,
        isPaused: Bool,
        footprint: HeadFootprint,
        contrastSensitivity: Float,
        lockedFloorY: Float?,
        viewportSize: CGSize
    ) {
        stateLock.lock()
        self.stage = stage
        self.trackingMode = trackingMode
        self.isPaused = isPaused
        self.footprint = footprint
        self.contrastSensitivity = contrastSensitivity
        self.lockedFloorY = lockedFloorY
        self.viewportSize = viewportSize
        stateLock.unlock()
    }

    func seedBox(visionRect: CGRect, initialPose: HeadPose2D, referenceHeadYCbCr: [Float]?) {
        queue.async { [tracker] in
            tracker.seed(visionRect: visionRect, initialPose: initialPose, referenceHeadYCbCr: referenceHeadYCbCr)
        }
    }

    func resetTracker() {
        queue.async { [tracker] in
            tracker.reset()
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        onSessionError?(error.localizedDescription)
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        stateLock.lock()
        let currentStage = self.stage
        let mode = self.trackingMode
        let paused = self.isPaused
        let floorY = self.lockedFloorY
        let fp = self.footprint
        let sens = self.contrastSensitivity
        let vpSize = self.viewportSize
        stateLock.unlock()

        guard currentStage == .vacuuming, !paused else { return }
        let ts = frame.timestamp
        guard ts - lastEmit >= 0.032 else { return } // ~30 Hz tracking
        lastEmit = ts

        let camTransform = frame.camera.transform

        // Fast analytic center-ray intersection with `y = floorY` for Aim/Wand modes.
        var reticlePt: FloorPoint?
        if let floorY {
            let origin = SIMD3<Float>(camTransform.columns.3.x, camTransform.columns.3.y, camTransform.columns.3.z)
            let forward = -SIMD3<Float>(camTransform.columns.2.x, camTransform.columns.2.y, camTransform.columns.2.z)
            reticlePt = BoxGeometryProjector.intersectFloor(origin: origin, direction: forward, floorY: floorY, minDistance: 0.12, maxDistance: 5.0)
        }

        if mode == .boxTrack, let floorY {
            let depthData = frame.smoothedSceneDepth ?? frame.sceneDepth
            let detection = tracker.processFrame(
                colorBuffer: frame.capturedImage,
                depthBuffer: depthData?.depthMap,
                confidenceBuffer: depthData?.confidenceMap,
                cameraTransform: camTransform,
                intrinsics: frame.camera.intrinsics,
                imageResolution: frame.camera.imageResolution,
                floorY: floorY,
                footprint: fp,
                contrastSensitivity: sens,
                timestamp: ts
            )
            var screenQuad: [CGPoint]?
            if let corners = detection?.worldQuadCorners, vpSize.width > 1, vpSize.height > 1 {
                screenQuad = corners.map { c in
                    let pt = frame.camera.projectPoint(
                        SIMD3<Float>(c.x, floorY + 0.008, c.z),
                        orientation: .portrait,
                        viewportSize: vpSize
                    )
                    return CGPoint(x: pt.x / vpSize.width, y: pt.y / vpSize.height)
                }
            }
            onFramePose?(FramePoseUpdate(
                cameraTransform: camTransform,
                timestamp: ts,
                detection: detection,
                screenQuadNormalized: screenQuad,
                reticleFloorPoint: reticlePt
            ))
        } else {
            onFramePose?(FramePoseUpdate(
                cameraTransform: camTransform,
                timestamp: ts,
                detection: nil,
                screenQuadNormalized: nil,
                reticleFloorPoint: reticlePt
            ))
        }
    }
}

/// Central `@MainActor` controller owning the single shared `ARSession` across both
/// Apple `RoomPlan` scanning (clean architectural walls + bed/sofa cutouts) and
/// RealityKit vacuum coverage rendering (fixed premultiplied translucent blue → clear overlay).
@MainActor
public final class ARSessionManager: ObservableObject {
    public let arSession = ARSession()

    @Published public var stage: AppStage = .scanningFloor
    @Published public var footprint: HeadFootprint = HeadFootprint(
        name: "Swivel Head",
        widthMeters: 0.28,
        depthMeters: 0.105,
        suctionWidthRatio: 0.94,
        suctionDepthRatio: 1.0,
        shapeKind: .trapezoidNozzle
    )

    /// Default: crystal-clear translucent blue (~29%) that disappears completely once vacuumed!
    @Published public var theme: CoverageTheme = .blueToClear {
        didSet {
            forceTextureRefresh()
            refreshMinimap()
        }
    }
    @Published public var trackingMode: TrackingMode = .boxTrack {
        didSet {
            syncBridgeConfig()
            coverageGrid?.breakStroke()
            trackedScreenQuad = nil
            diagnostics = .idle
        }
    }
    @Published public var yawControlMode: YawControlMode = .autoTravel
    @Published public var manualYawDegrees: Float = 0
    @Published public var swivelResponsiveness: Float = 0.70
    @Published public var showSubtleGrid: Bool = true {
        didSet {
            forceTextureRefresh()
            refreshMinimap()
        }
    }
    @Published public var excludeTablesAndChairs: Bool = false {
        didSet {
            rebuildFloorFromCache()
        }
    }
    @Published public var isPaused: Bool = false {
        didSet {
            syncBridgeConfig()
            if isPaused { coverageGrid?.breakStroke() }
        }
    }

    // RoomPlan scan state
    @Published public var supportsRoomPlan: Bool = false
    @Published public var supportsLiDAR: Bool = false
    @Published public var isFinalizingScan: Bool = false
    @Published public var finalizingStatus: String = "Building Floor Plan…"
    @Published public var scannedWallCount: Int = 0
    @Published public var scannedFloorCount: Int = 0
    @Published public var scannedObstacleNames: [String] = []
    @Published public var roomPlanScanTrigger: Int = 0
    @Published public var roomPlanFinishTrigger: Int = 0
    @Published public var sessionError: String?

    private var hasFinalizedCurrentScan: Bool = false
    private var finalizeTimeoutTask: Task<Void, Never>?

    // Box calibration & live tracking feedback
    @Published public var contrastSensitivity: Float = 0.50 {
        didSet {
            syncBridgeConfig()
        }
    }
    @Published public var floorTransform: FloorRigidTransform = FloorRigidTransform() {
        didSet {
            lockedFloorY = floorTransform.floorY
            applyFloorOverlayTransform()
        }
    }
    @Published public var trackedScreenQuad: [CGPoint]?
    @Published public var boxCalibrationWarning: String?

    // Vacuuming feedback
    @Published public var stats: VacuumStats = .empty
    @Published public var diagnostics: TrackingDiagnostics = .idle
    @Published public var minimapImage: UIImage?
    @Published public var currentHeadPose: HeadPose2D?

    public var floorLocalHeadPose: HeadPose2D? {
        currentHeadPose.map { floorTransform.worldToFloor($0) }
    }

    public private(set) var coverageGrid: CoverageGrid?
    public private(set) var lockedFloorY: Float = -1.1
    private var cachedFloors: [RoomFloorBoundary] = []
    private var cachedObstacles: [RoomObstacleFootprint] = []
    private var latestViewportSize = CGSize(width: 390, height: 844)

    private weak var arView: ARView?
    private let bridge = ARFrameBridge()

    private let worldAnchor = AnchorEntity(world: .zero)
    private var floorOverlayEntity: ModelEntity?
    private var floorTexture: TextureResource?
    private var headGhostEntity: ModelEntity?
    private var headInnerEntity: ModelEntity?
    private var headArrowEntity: ModelEntity?

    private var timer: Timer?
    private var vacuumStartDate: Date?
    private var accumulatedElapsed: TimeInterval = 0
    private var lastTextureUpload: TimeInterval = 0
    private var lastMinimapRefresh: TimeInterval = 0
    private var lastReportedMilestone: Int = 0
    private var lastAimCenter: FloorPoint?
    private var currentAimYaw: Float = 0
    private var lastWandCenter: FloorPoint?
    private var currentWandYaw: Float = 0

    public init() {
        self.supportsRoomPlan = RoomCaptureSession.isSupported
        self.supportsLiDAR = ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) ||
            ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)

        bridge.onFramePose = { [weak self] update in
            Task { @MainActor in
                self?.handleFramePose(update)
            }
        }
        bridge.onSessionError = { [weak self] msg in
            Task { @MainActor in
                self?.sessionError = msg
            }
        }
    }

    // MARK: - RoomPlan Stage 1

    public func updateLiveRoomPlanSnapshot(
        walls: Int,
        floors: [RoomFloorBoundary],
        obstacles: [RoomObstacleFootprint]
    ) {
        scannedWallCount = walls
        scannedFloorCount = floors.count
        let refY = floors.first?.floorY
        scannedObstacleNames = obstacles
            .filter { obs in
                guard let refY else { return true }
                return obs.bottomY <= refY + RoomPlanFloorBuilder.maxFloorStandingBaseOffset
            }
            .map(\.label)

        // Continuously cache the live RoomPlan snapshot so finishing NEVER hangs waiting on post-processing!
        if !floors.isEmpty {
            cachedFloors = floors
        }
        if !obstacles.isEmpty {
            cachedObstacles = obstacles
        }
    }

    public func requestFinishRoomPlanScan() {
        guard !isFinalizingScan else { return }
        hasFinalizedCurrentScan = false
        isFinalizingScan = true
        finalizingStatus = "Stopping RoomPlan…"
        sessionError = nil
        roomPlanFinishTrigger += 1

        // Safety watchdog: if iOS RoomPlan `didEndWith` or `RoomBuilder` stalls > 2.5 s,
        // automatically finish using the live `didUpdate` architectural snapshot (or ARKit planes).
        finalizeTimeoutTask?.cancel()
        finalizeTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard let self, !self.hasFinalizedCurrentScan else { return }
            self.finalizingStatus = "Using live floor plan…"
            self.finishFromLiveSnapshotOrPlanes(reason: "RoomPlan export timed out — using live floor plan snapshot.")
        }
    }

    public func finishNowUsingLiveSnapshot() {
        guard !hasFinalizedCurrentScan else { return }
        finalizeTimeoutTask?.cancel()
        finishFromLiveSnapshotOrPlanes(reason: nil)
    }

    /// Called once `RoomCaptureSession` ends with `CapturedRoomData` (while `arSession` stays running!).
    public func handleRoomPlanFinished(data: CapturedRoomData?, error: String?) {
        guard !hasFinalizedCurrentScan else { return }
        if let error, data == nil {
            finalizeTimeoutTask?.cancel()
            finishFromLiveSnapshotOrPlanes(reason: "RoomPlan notice: \(error)")
            return
        }
        guard let data else {
            finalizeTimeoutTask?.cancel()
            finishFromLiveSnapshotOrPlanes(reason: nil)
            return
        }

        finalizingStatus = "Beautifying walls & furniture…"
        // CRITICAL: Run `RoomBuilder` detached off `@MainActor` so it never freezes the UI thread!
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let builder = RoomBuilder(options: [.beautifyObjects])
                let room = try await builder.capturedRoom(from: data)
                let extracted = RoomPlanFloorBuilder.extract(from: room)

                await MainActor.run {
                    guard let self, !self.hasFinalizedCurrentScan else { return }
                    self.finalizeTimeoutTask?.cancel()
                    if !extracted.floors.isEmpty {
                        self.cachedFloors = extracted.floors
                        self.cachedObstacles = extracted.obstacles
                        self.scannedWallCount = room.walls.count
                        self.scannedFloorCount = extracted.floors.count
                        self.scannedObstacleNames = extracted.obstacles
                            .filter { $0.bottomY <= (extracted.floors.first?.floorY ?? 0) + RoomPlanFloorBuilder.maxFloorStandingBaseOffset }
                            .map(\.label)
                    }
                    if let locked = RoomPlanFloorBuilder.bake(
                        floors: self.cachedFloors,
                        obstacles: self.cachedObstacles,
                        excludeMovableTablesAndChairs: self.excludeTablesAndChairs,
                        cellSize: 0.02
                    ) {
                        self.hasFinalizedCurrentScan = true
                        self.isFinalizingScan = false
                        self.transitionToDrawingBox(with: locked, preserveWorldOrigin: true)
                    } else {
                        self.finishFromLiveSnapshotOrPlanes(reason: nil)
                    }
                }
            } catch {
                await MainActor.run {
                    guard let self, !self.hasFinalizedCurrentScan else { return }
                    self.finalizeTimeoutTask?.cancel()
                    self.finishFromLiveSnapshotOrPlanes(reason: "RoomBuilder failed (\(error.localizedDescription)) — used live snapshot.")
                }
            }
        }
    }

    private func finishFromLiveSnapshotOrPlanes(reason: String?) {
        guard !hasFinalizedCurrentScan else { return }

        // 1. Try cached live RoomPlan floor polygons + furniture cutouts first!
        if !cachedFloors.isEmpty,
           let locked = RoomPlanFloorBuilder.bake(
               floors: cachedFloors,
               obstacles: cachedObstacles,
               excludeMovableTablesAndChairs: excludeTablesAndChairs,
               cellSize: 0.02
           ) {
            hasFinalizedCurrentScan = true
            isFinalizingScan = false
            finalizeTimeoutTask?.cancel()
            transitionToDrawingBox(with: locked, preserveWorldOrigin: true)
            return
        }

        // 2. Fallback: extract floor height & extent from ARKit horizontal plane anchors inside `arSession`.
        if let frame = arSession.currentFrame {
            let planes = frame.anchors.compactMap { $0 as? ARPlaneAnchor }.filter { $0.alignment == .horizontal }
            if !planes.isEmpty {
                let scanner = FloorScannerModel(tileSize: 0.04)
                for p in planes {
                    let boundary = p.geometry.boundaryVertices.map { v -> FloorPoint in
                        let w = p.transform * SIMD4<Float>(v.x, v.y, v.z, 1.0)
                        return FloorPoint(w.x, w.z)
                    }
                    let c = p.transform * SIMD4<Float>(p.center.x, p.center.y, p.center.z, 1.0)
                    scanner.upsertPlane(FloorPlaneSample(
                        id: p.identifier,
                        centerY: c.y,
                        areaM2: max(0.05, p.planeExtent.width * p.planeExtent.height),
                        worldBoundary: boundary
                    ))
                }
                if let baked = scanner.bakeLockedFloor(cellSize: 0.02) {
                    hasFinalizedCurrentScan = true
                    isFinalizingScan = false
                    finalizeTimeoutTask?.cancel()
                    transitionToDrawingBox(with: baked, preserveWorldOrigin: true)
                    return
                }
            }
        }

        // 3. Never stay stuck spinning — clearly report what happened and let the user continue scanning or use demo floor!
        isFinalizingScan = false
        finalizeTimeoutTask?.cancel()
        sessionError = reason ?? "No floor captured yet. Aim down at the floor & walls for a few seconds, or tap Try Demo Floor."
        // Restart scanning trigger cleanly if RoomPlan had already stopped.
        arSession.delegate = nil
        roomPlanScanTrigger += 1
    }

    /// Non-LiDAR / Simulator demo floor — includes a clean virtual bed cutout so you can verify
    /// that lines stay outside the bed and that the translucent blue floor disappears as you vacuum!
    public func startDemoFloor() {
        let demoFloor = RoomFloorBoundary(
            polygon: [
                FloorPoint(-1.6, -1.6),
                FloorPoint(1.6, -1.6),
                FloorPoint(1.6, 1.6),
                FloorPoint(-1.6, 1.6)
            ],
            floorY: -1.1
        )
        // Virtual bed in the back-right corner (cleanly cut out of the blue floor!)
        let demoBed = RoomObstacleFootprint(
            label: "Bed",
            polygon: [
                FloorPoint(0.15, -1.55),
                FloorPoint(1.55, -1.55),
                FloorPoint(1.55, -0.25),
                FloorPoint(0.15, -0.25)
            ],
            bottomY: -1.1,
            topY: -0.55,
            isMovableDining: false
        )
        cachedFloors = [demoFloor]
        cachedObstacles = [demoBed]
        scannedWallCount = 4
        scannedObstacleNames = ["Bed"]

        if let locked = RoomPlanFloorBuilder.bake(
            floors: cachedFloors,
            obstacles: cachedObstacles,
            excludeMovableTablesAndChairs: excludeTablesAndChairs,
            cellSize: 0.02
        ) {
            trackingMode = .manualTest
            transitionToDrawingBox(with: locked, preserveWorldOrigin: false)
        }
    }

    private func rebuildFloorFromCache() {
        guard !cachedFloors.isEmpty,
              let locked = RoomPlanFloorBuilder.bake(
                  floors: cachedFloors,
                  obstacles: cachedObstacles,
                  excludeMovableTablesAndChairs: excludeTablesAndChairs,
                  cellSize: 0.02
              ) else { return }
        lockedFloorY = locked.floorY
        coverageGrid = locked.grid
        setupFloorOverlayEntity(grid: locked.grid, floorY: locked.floorY)
        stats = locked.grid.stats(elapsedSeconds: accumulatedElapsed)
        refreshMinimap()
        syncBridgeConfig()
    }

    private func transitionToDrawingBox(with locked: LockedFloorData, preserveWorldOrigin: Bool) {
        lockedFloorY = locked.floorY
        coverageGrid = locked.grid
        let bounds = locked.grid.worldBounds
        floorTransform = FloorRigidTransform(
            pivot: FloorPoint(bounds.centerX, bounds.centerZ),
            offsetX: 0,
            offsetZ: 0,
            yawRadians: 0,
            floorY: locked.floorY
        )
        sessionError = nil
        boxCalibrationWarning = nil
        trackedScreenQuad = nil

        // Take ownership of `arSession.delegate` now that RoomPlan has stopped.
        arSession.delegateQueue = bridge.queue
        arSession.delegate = bridge

        // Do NOT overwrite an already-running RoomPlan ARWorldTrackingConfiguration — restarting
        // `arSession.run(...)` is a primary cause of sudden yaw/offset shifts after scanning!
        if !preserveWorldOrigin || arSession.configuration == nil {
            let config = ARWorldTrackingConfiguration()
            config.planeDetection = [.horizontal]
            let options: ARSession.RunOptions = preserveWorldOrigin ? [] : [.resetTracking, .removeExistingAnchors]
            arSession.run(config, options: options)
        }

        setupFloorOverlayEntity(grid: locked.grid, floorY: locked.floorY)
        rebuildHeadGhostMesh()
        stats = locked.grid.stats(elapsedSeconds: 0)
        refreshMinimap()

        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        stage = .aligningFloor
        syncBridgeConfig()
    }

    // MARK: - Rigid Manual Floor Plan Alignment (Move + Rotate, Scale Locked at 1.0×)

    /// Slides the floor plan horizontally relative to the camera's viewing direction and/or rotates it
    /// around the room center. Strictly rigid (NO scaling/resizing).
    public func applyFloorAlignmentDelta(screenPanDelta: CGSize, deltaYawRadians: Float, viewSize: CGSize) {
        var next = floorTransform
        if abs(deltaYawRadians) > 1e-5 {
            // Two-finger CCW twist on screen looking down rotates the floor plan CCW on the floor (`-yaw` in +Z down).
            next.yawRadians = PolygonMath.normalizeAngle(next.yawRadians + deltaYawRadians)
        }
        if screenPanDelta != .zero, let frame = arSession.currentFrame {
            let cam = frame.camera.transform
            let camY = cam.columns.3.y
            let heightAboveFloor = max(0.4, min(3.0, camY - next.floorY))
            let minDim = max(200.0, Float(min(viewSize.width, viewSize.height)))
            let metersPerPt = max(0.0015, min(0.009, heightAboveFloor * 1.15 / minDim))

            var right = SIMD2<Float>(cam.columns.0.x, cam.columns.0.z)
            let rLen = simd_length(right)
            right = rLen > 1e-4 ? right / rLen : SIMD2<Float>(1, 0)

            var forward = SIMD2<Float>(-cam.columns.2.x, -cam.columns.2.z)
            let fLen = simd_length(forward)
            forward = fLen > 1e-4 ? forward / fLen : SIMD2<Float>(0, -1)

            let dx = Float(screenPanDelta.width) * metersPerPt
            let dy = Float(-screenPanDelta.height) * metersPerPt
            let worldMove = right * dx + forward * dy
            next.offsetX += worldMove.x
            next.offsetZ += worldMove.y
        }
        floorTransform = next
        syncBridgeConfig()
    }

    public func nudgeFloorYaw(degrees: Float) {
        var next = floorTransform
        next.yawRadians = PolygonMath.normalizeAngle(next.yawRadians + degrees * .pi / 180.0)
        floorTransform = next
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    public func nudgeFloorY(meters: Float) {
        var next = floorTransform
        next.floorY += meters
        floorTransform = next
        syncBridgeConfig()
    }

    public func resetFloorAlignment() {
        guard let grid = coverageGrid else { return }
        let b = grid.worldBounds
        floorTransform = FloorRigidTransform(
            pivot: FloorPoint(b.centerX, b.centerZ),
            offsetX: 0,
            offsetZ: 0,
            yawRadians: 0,
            floorY: cachedFloors.first?.floorY ?? floorTransform.floorY
        )
        syncBridgeConfig()
    }

    public func confirmFloorAlignment() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        stage = .drawingHeadBox
        syncBridgeConfig()
    }

    public func reopenFloorAlignment() {
        isPaused = true
        trackedScreenQuad = nil
        bridge.resetTracker()
        coverageGrid?.breakStroke()
        stage = .aligningFloor
        syncBridgeConfig()
    }

    // MARK: - RealityKit View Attachment

    public func attach(arView: ARView) {
        self.arView = arView
        arView.automaticallyConfigureSession = false
        arView.session = arSession
        arView.environment.background = .cameraFeed()
        arView.scene.anchors.append(worldAnchor)

        // Ensure delegate is wired if jumping straight in from demo/non-RoomPlan path.
        arSession.delegateQueue = bridge.queue
        arSession.delegate = bridge

        if let grid = coverageGrid {
            setupFloorOverlayEntity(grid: grid, floorY: lockedFloorY)
            rebuildHeadGhostMesh()
        }
        if arView.bounds.width > 1 {
            latestViewportSize = arView.bounds.size
        }
        syncBridgeConfig()
    }

    public func updateViewportSize(_ size: CGSize) {
        guard size.width > 1, size.height > 1 else { return }
        latestViewportSize = size
        syncBridgeConfig()
    }

    public func syncBridgeConfig() {
        bridge.configure(
            stage: stage,
            trackingMode: trackingMode,
            isPaused: isPaused,
            footprint: footprint,
            contrastSensitivity: contrastSensitivity,
            lockedFloorY: lockedFloorY,
            viewportSize: latestViewportSize
        )
    }

    // MARK: - Stage 2: Pixel-Contrast Rectangle Snap & Calibration

    /// Immediately locks onto the vacuum head's **exact rotated rectangle by pixel contrast** inside the
    /// user-drawn box, projects the 4 real-world floor corners back to screen coordinates, and returns
    /// exact width/depth/yaw + foreground YCbCr color signature!
    public func snapHeadByContrast(screenRect: CGRect, viewSize: CGSize) -> ContrastSnapPreview? {
        guard viewSize.width > 1, viewSize.height > 1,
              screenRect.width >= 20, screenRect.height >= 20,
              let frame = arSession.currentFrame else {
            return nil
        }
        latestViewportSize = viewSize
        let normScreen = CGRect(
            x: max(0, screenRect.minX / viewSize.width),
            y: max(0, screenRect.minY / viewSize.height),
            width: min(1, screenRect.width / viewSize.width),
            height: min(1, screenRect.height / viewSize.height)
        )
        let invDisplay = frame.displayTransform(for: .portrait, viewportSize: viewSize).inverted()
        let rawRect = BoxGeometryProjector.mapNormalizedRect(normScreen, using: invDisplay)

        guard let hit = ContrastHeadDetector.detect(
            colorBuffer: frame.capturedImage,
            rawRect: rawRect,
            cameraTransform: frame.camera.transform,
            intrinsics: frame.camera.intrinsics,
            imageResolution: frame.camera.imageResolution,
            floorY: lockedFloorY,
            referenceHeadYCbCr: nil,
            sensitivity: contrastSensitivity,
            gridResolution: 96
        ) else {
            return nil
        }

        let r = hit.orientedRect
        let screenQuad = r.corners.map { c in
            let pt = frame.camera.projectPoint(
                SIMD3<Float>(c.x, lockedFloorY + 0.008, c.z),
                orientation: .portrait,
                viewportSize: viewSize
            )
            return CGPoint(x: pt.x / viewSize.width, y: pt.y / viewSize.height)
        }

        let xs = screenQuad.map(\.x), ys = screenQuad.map(\.y)
        let qNorm = CGRect(
            x: max(0, (xs.min() ?? normScreen.minX) - 0.02),
            y: max(0, (ys.min() ?? normScreen.minY) - 0.02),
            width: min(1, ((xs.max() ?? normScreen.maxX) - (xs.min() ?? normScreen.minX)) + 0.04),
            height: min(1, ((ys.max() ?? normScreen.maxY) - (ys.min() ?? normScreen.minY)) + 0.04)
        )
        let qRaw = BoxGeometryProjector.mapNormalizedRect(qNorm, using: invDisplay)
        let visionRect = BoxGeometryProjector.rawTopLeftToVisionBottomLeft(qRaw)

        return ContrastSnapPreview(
            widthMeters: max(0.04, min(0.80, r.width)),
            depthMeters: max(0.03, min(0.45, r.depth)),
            yawRadians: r.yawRadians,
            center: r.center,
            confidence: hit.confidence,
            foregroundYCbCr: hit.foregroundYCbCr,
            screenQuadNormalized: screenQuad,
            visionRect: visionRect
        )
    }

    /// Locks the snapped pixel-contrast oriented rectangle and starts tracking immediately!
    public func confirmSnappedHeadAndStart(preview: ContrastSnapPreview?, screenRect: CGRect, viewSize: CGSize) {
        latestViewportSize = viewSize
        boxCalibrationWarning = nil

        if let snap = preview ?? snapHeadByContrast(screenRect: screenRect, viewSize: viewSize),
           let frame = arSession.currentFrame {
            var fp = footprint
            fp.name = "Contrast Head"
            fp.widthMeters = snap.widthMeters
            fp.depthMeters = snap.depthMeters
            fp.shapeKind = .rectangle
            footprint = fp
            rebuildHeadGhostMesh()

            let startPose = HeadPose2D(
                center: snap.center,
                yawRadians: snap.yawRadians,
                elevationMeters: 0,
                confidence: snap.confidence,
                timestamp: frame.timestamp
            )
            bridge.seedBox(
                visionRect: snap.visionRect,
                initialPose: startPose,
                referenceHeadYCbCr: snap.foregroundYCbCr
            )
            trackedScreenQuad = snap.screenQuadNormalized
            trackingMode = .boxTrack
            beginVacuumSession(initialPose: startPose)
            return
        }

        if let measurement = measureBoxOnFloor(screenRect: screenRect, viewSize: viewSize),
           let frame = arSession.currentFrame {
            var fp = footprint
            fp.name = "Tracked Head"
            fp.widthMeters = measurement.widthMeters
            fp.depthMeters = measurement.depthMeters
            fp.shapeKind = .rectangle
            footprint = fp
            rebuildHeadGhostMesh()

            let normScreen = CGRect(
                x: screenRect.minX / viewSize.width,
                y: screenRect.minY / viewSize.height,
                width: screenRect.width / viewSize.width,
                height: screenRect.height / viewSize.height
            )
            let invDisplay = frame.displayTransform(for: .portrait, viewportSize: viewSize).inverted()
            let rawRect = BoxGeometryProjector.mapNormalizedRect(normScreen, using: invDisplay)
            let visionRect = BoxGeometryProjector.rawTopLeftToVisionBottomLeft(rawRect)

            let startPose = HeadPose2D(
                center: measurement.center,
                yawRadians: measurement.yawRadians,
                elevationMeters: 0,
                confidence: 0.7,
                timestamp: frame.timestamp
            )
            bridge.seedBox(visionRect: visionRect, initialPose: startPose, referenceHeadYCbCr: nil)
            trackingMode = .boxTrack
            beginVacuumSession(initialPose: startPose)
        } else {
            boxCalibrationWarning = "Couldn't detect a contrasting head on the floor — adjust Contrast slider, aim closer/lower, or tap Skip."
        }
    }

    /// Live-measures the real-world dimensions `(width × depth cm)` of a screen box drawn over
    /// the vacuum head by raycasting all 4 corners onto the locked `y = lockedFloorY` floor plane.
    public func measureBoxOnFloor(screenRect: CGRect, viewSize: CGSize) -> BoxCalibrationResult? {
        guard let arView, viewSize.width > 1, viewSize.height > 1 else { return nil }
        guard screenRect.width >= 18, screenRect.height >= 18 else { return nil }

        let corners = [
            CGPoint(x: screenRect.minX, y: screenRect.minY),
            CGPoint(x: screenRect.maxX, y: screenRect.minY),
            CGPoint(x: screenRect.maxX, y: screenRect.maxY),
            CGPoint(x: screenRect.minX, y: screenRect.maxY)
        ]

        var hits: [FloorPoint] = []
        hits.reserveCapacity(4)
        for pt in corners {
            guard let ray = arView.ray(through: pt),
                  let hit = BoxGeometryProjector.intersectFloor(origin: ray.origin, direction: ray.direction, floorY: lockedFloorY) else {
                return nil
            }
            hits.append(hit)
        }

        guard let m = BoxGeometryProjector.measureFootprint(
            topLeft: hits[0],
            topRight: hits[1],
            bottomRight: hits[2],
            bottomLeft: hits[3]
        ) else { return nil }

        let nx = Float(screenRect.minX / viewSize.width)
        let ny = Float(screenRect.minY / viewSize.height)
        let nw = Float(screenRect.width / viewSize.width)
        let nh = Float(screenRect.height / viewSize.height)

        return BoxCalibrationResult(
            center: m.center,
            widthMeters: m.widthMeters,
            depthMeters: m.depthMeters,
            yawRadians: m.yawRadians,
            normalizedScreenRect: [nx, ny, nw, nh]
        )
    }

    /// Locks the user-drawn box: sets exact real-world head size, seeds Vision `VNTrackObjectRequest`,
    /// and starts vacuuming immediately!
    public func confirmHeadBoxAndStart(screenRect: CGRect, viewSize: CGSize) {
        latestViewportSize = viewSize
        boxCalibrationWarning = nil

        if let measurement = measureBoxOnFloor(screenRect: screenRect, viewSize: viewSize),
           let frame = arSession.currentFrame {
            var fp = footprint
            fp.name = "Tracked Head"
            fp.widthMeters = measurement.widthMeters
            fp.depthMeters = measurement.depthMeters
            fp.shapeKind = .trapezoidNozzle
            footprint = fp
            rebuildHeadGhostMesh()

            // Convert screen portrait rect -> raw camera image rect -> Vision bottom-left rect (`orientation: .up`).
            let normScreen = CGRect(
                x: screenRect.minX / viewSize.width,
                y: screenRect.minY / viewSize.height,
                width: screenRect.width / viewSize.width,
                height: screenRect.height / viewSize.height
            )
            let invDisplay = frame.displayTransform(for: .portrait, viewportSize: viewSize).inverted()
            let rawRect = BoxGeometryProjector.mapNormalizedRect(normScreen, using: invDisplay)
            let visionRect = BoxGeometryProjector.rawTopLeftToVisionBottomLeft(rawRect)

            let startPose = HeadPose2D(
                center: measurement.center,
                yawRadians: measurement.yawRadians,
                elevationMeters: 0,
                confidence: 1.0,
                timestamp: frame.timestamp
            )
            bridge.seedBox(visionRect: visionRect, initialPose: startPose, referenceHeadYCbCr: nil)
            trackedScreenQuad = nil
            trackingMode = .boxTrack
            beginVacuumSession(initialPose: startPose)
        } else {
            // Friendly fallback when pointing above horizon or running in Simulator without camera feed.
            boxCalibrationWarning = "Couldn't project box corners onto the floor — aim down at the vacuum head on the floor, or use Manual / Demo mode."
        }
    }

    public func startManualWithoutBox() {
        trackingMode = .manualTest
        beginVacuumSession(initialPose: nil)
    }

    public func reopenDrawBox() {
        isPaused = true
        trackedScreenQuad = nil
        bridge.resetTracker()
        coverageGrid?.breakStroke()
        stage = .drawingHeadBox
        syncBridgeConfig()
    }

    private func beginVacuumSession(initialPose: HeadPose2D?) {
        guard let grid = coverageGrid else { return }
        stage = .vacuuming
        isPaused = false
        accumulatedElapsed = 0
        vacuumStartDate = Date()
        lastReportedMilestone = 0
        lastAimCenter = nil
        lastWandCenter = nil
        diagnostics = .idle
        grid.breakStroke()
        syncBridgeConfig()

        if let initialPose {
            applyActivePose(initialPose, paint: true, diagText: "Box Locked · \(Int(round(footprint.widthMeters * 100)))×\(Int(round(footprint.depthMeters * 100))) cm")
        } else if trackingMode == .manualTest {
            let b = grid.worldBounds
            let startPose = HeadPose2D(
                center: FloorPoint(b.centerX, b.centerZ),
                yawRadians: manualYawDegrees * .pi / 180.0,
                elevationMeters: 0,
                confidence: 1,
                timestamp: CACurrentMediaTime()
            )
            applyActivePose(startPose, paint: true, diagText: "Manual Test · \(Int(round(manualYawDegrees)))°")
        }

        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tickTimer()
            }
        }
        UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
    }

    public func finishVacuuming() {
        if let start = vacuumStartDate, !isPaused {
            accumulatedElapsed += Date().timeIntervalSince(start)
        }
        vacuumStartDate = nil
        timer?.invalidate()
        timer = nil
        trackedScreenQuad = nil
        if let grid = coverageGrid {
            stats = grid.stats(elapsedSeconds: accumulatedElapsed)
        }
        refreshMinimap()
        stage = .summary
        syncBridgeConfig()
    }

    public func resumeVacuuming() {
        vacuumStartDate = Date()
        isPaused = false
        stage = .vacuuming
        syncBridgeConfig()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tickTimer()
            }
        }
    }

    public func resetCoverageOnly() {
        coverageGrid?.resetCoverage()
        accumulatedElapsed = 0
        vacuumStartDate = Date()
        lastReportedMilestone = 0
        forceTextureRefresh()
        if let grid = coverageGrid {
            stats = grid.stats(elapsedSeconds: 0)
        }
        refreshMinimap()
    }

    public func rescanRoom() {
        timer?.invalidate()
        timer = nil
        vacuumStartDate = nil
        accumulatedElapsed = 0
        coverageGrid = nil
        cachedFloors = []
        cachedObstacles = []
        scannedWallCount = 0
        scannedObstacleNames = []
        stats = .empty
        minimapImage = nil
        currentHeadPose = nil
        trackedScreenQuad = nil
        diagnostics = .idle
        sessionError = nil
        isFinalizingScan = false

        floorOverlayEntity?.removeFromParent()
        floorOverlayEntity = nil
        floorTexture = nil
        headGhostEntity?.removeFromParent()
        headGhostEntity = nil
        headInnerEntity = nil
        headArrowEntity = nil

        bridge.resetTracker()
        // Detach our bridge delegate before RoomCaptureView restarts.
        arSession.delegate = nil
        arSession.pause()
        stage = .scanningFloor
        roomPlanScanTrigger += 1
    }

    private func tickTimer() {
        guard stage == .vacuuming, let grid = coverageGrid else { return }
        let elapsed = accumulatedElapsed + (isPaused ? 0 : (vacuumStartDate.map { Date().timeIntervalSince($0) } ?? 0))
        stats = grid.stats(elapsedSeconds: elapsed)
        let pct = Int(stats.coveragePercent)
        for milestone in [50, 75, 90, 98] where pct >= milestone && lastReportedMilestone < milestone {
            lastReportedMilestone = milestone
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
    }

    public func togglePause() {
        if isPaused {
            vacuumStartDate = Date()
            isPaused = false
        } else {
            if let start = vacuumStartDate {
                accumulatedElapsed += Date().timeIntervalSince(start)
            }
            vacuumStartDate = nil
            isPaused = true
        }
    }

    // MARK: - Frame Handling & Tracking Modes

    private func handleFramePose(_ update: FramePoseUpdate) {
        guard stage == .vacuuming, let grid = coverageGrid, !isPaused else { return }

        switch trackingMode {
        case .boxTrack:
            if let det = update.detection {
                trackedScreenQuad = update.screenQuadNormalized
                let wasLocked = diagnostics.isLocked
                if det.diagnostics.isLocked && !wasLocked {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                applyActivePose(det.pose, paint: grid.isFloor(at: det.pose.center) || true, diagText: det.diagnostics.statusText)
            } else {
                trackedScreenQuad = nil
                diagnostics = TrackingDiagnostics(
                    statusText: "Lost box — tap Redraw Box",
                    isLocked: false,
                    isLifted: false,
                    confidence: 0,
                    detectedMajorCm: 0,
                    detectedMinorCm: 0,
                    yawDegrees: diagnostics.yawDegrees
                )
            }

        case .aimReticle:
            trackedScreenQuad = nil
            guard let pt = update.reticleFloorPoint else {
                diagnostics = TrackingDiagnostics(
                    statusText: "Aim down at the floor",
                    isLocked: false,
                    isLifted: false,
                    confidence: 0,
                    detectedMajorCm: 0,
                    detectedMinorCm: 0,
                    yawDegrees: currentAimYaw * 180 / .pi
                )
                return
            }
            let phoneYaw = extractPhoneFloorYaw(from: update.cameraTransform)
            let yaw: Float
            switch yawControlMode {
            case .autoTravel:
                yaw = SwivelKinematics.updateYaw(
                    currentYaw: currentAimYaw,
                    prevCenter: lastAimCenter,
                    newCenter: pt,
                    wandYaw: phoneYaw,
                    swivelResponsiveness: 0.90
                )
            case .matchPhone:
                yaw = phoneYaw
            case .manualOffset:
                yaw = manualYawDegrees * .pi / 180.0
            }
            currentAimYaw = yaw
            lastAimCenter = pt

            let pose = HeadPose2D(center: pt, yawRadians: yaw, elevationMeters: 0, confidence: 0.95, timestamp: update.timestamp)
            let localPt = floorTransform.worldToFloor(pt)
            applyActivePose(pose, paint: grid.isFloor(at: localPt), diagText: "Aim · \(Int(round(yaw * 180 / .pi)))°")

        case .wandMount:
            trackedScreenQuad = nil
            let origin = SIMD3<Float>(
                update.cameraTransform.columns.3.x,
                update.cameraTransform.columns.3.y,
                update.cameraTransform.columns.3.z
            )
            let downHandle = -SIMD3<Float>(
                update.cameraTransform.columns.1.x,
                update.cameraTransform.columns.1.y,
                update.cameraTransform.columns.1.z
            )
            let rayDir = downHandle.y < -0.15 ? downHandle : -SIMD3<Float>(
                update.cameraTransform.columns.2.x,
                update.cameraTransform.columns.2.y,
                update.cameraTransform.columns.2.z
            )
            guard let pt = BoxGeometryProjector.intersectFloor(origin: origin, direction: rayDir, floorY: lockedFloorY, minDistance: 0.15, maxDistance: 3.0) else { return }
            let wandYaw = extractPhoneFloorYaw(from: update.cameraTransform)
            currentWandYaw = SwivelKinematics.updateYaw(
                currentYaw: currentWandYaw,
                prevCenter: lastWandCenter,
                newCenter: pt,
                wandYaw: wandYaw,
                swivelResponsiveness: swivelResponsiveness
            )
            lastWandCenter = pt
            let pose = HeadPose2D(center: pt, yawRadians: currentWandYaw, elevationMeters: 0, confidence: 1.0, timestamp: update.timestamp)
            applyActivePose(pose, paint: true, diagText: "Wand · \(Int(round(currentWandYaw * 180 / .pi)))°")

        case .manualTest:
            trackedScreenQuad = nil
        }
    }

    private func extractPhoneFloorYaw(from transform: simd_float4x4) -> Float {
        atan2(transform.columns.0.z, transform.columns.0.x)
    }

    private func applyActivePose(_ pose: HeadPose2D, paint: Bool, diagText: String) {
        currentHeadPose = pose
        updateHeadGhostTransform(pose: pose, active: paint)

        diagnostics = TrackingDiagnostics(
            statusText: diagText,
            isLocked: true,
            isLifted: !paint,
            confidence: pose.confidence,
            detectedMajorCm: diagnostics.detectedMajorCm,
            detectedMinorCm: diagnostics.detectedMinorCm,
            yawDegrees: pose.yawRadians * 180.0 / .pi
        )

        guard paint, let grid = coverageGrid else {
            coverageGrid?.breakStroke()
            return
        }

        // Convert world-space head pose into the manually aligned floor-plan frame before sweeping coverage!
        let floorPose = floorTransform.worldToFloor(pose)
        if grid.applyPose(floorPose, footprint: footprint) {
            let now = CACurrentMediaTime()
            if now - lastTextureUpload >= 0.045 {
                lastTextureUpload = now
                uploadFloorTexture(grid: grid)
            }
            if now - lastMinimapRefresh >= 0.14 {
                lastMinimapRefresh = now
                refreshMinimap()
            }
            let elapsed = accumulatedElapsed + (vacuumStartDate.map { Date().timeIntervalSince($0) } ?? 0)
            stats = grid.stats(elapsedSeconds: elapsed)
        }
    }

    // MARK: - Gestures & Manual Edge-Case Controls

    public func handleTap(at screenPoint: CGPoint) {
        guard stage == .vacuuming, let arView else { return }
        if trackingMode == .manualTest,
           let ray = arView.ray(through: screenPoint),
           let pt = BoxGeometryProjector.intersectFloor(origin: ray.origin, direction: ray.direction, floorY: lockedFloorY) {
            let pose = HeadPose2D(center: pt, yawRadians: manualYawDegrees * .pi / 180.0, elevationMeters: 0, confidence: 1, timestamp: CACurrentMediaTime())
            applyActivePose(pose, paint: true, diagText: "Manual Test · \(Int(round(manualYawDegrees)))°")
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    public func handleRotationGesture(deltaRadians: Float) {
        guard stage == .vacuuming else { return }
        manualYawDegrees = PolygonMath.normalizeAngle((manualYawDegrees * .pi / 180.0) + deltaRadians) * 180.0 / .pi
        yawControlMode = .manualOffset
        if trackingMode == .manualTest, let cur = currentHeadPose {
            let pose = HeadPose2D(center: cur.center, yawRadians: manualYawDegrees * .pi / 180.0, elevationMeters: 0, confidence: 1, timestamp: CACurrentMediaTime())
            applyActivePose(pose, paint: !isPaused, diagText: "Manual Test · \(Int(round(manualYawDegrees)))°")
        }
    }

    public func snapYaw90() {
        manualYawDegrees = PolygonMath.normalizeAngle((manualYawDegrees + 90.0) * .pi / 180.0) * 180.0 / .pi
        yawControlMode = .manualOffset
        if trackingMode == .manualTest, let cur = currentHeadPose {
            let pose = HeadPose2D(center: cur.center, yawRadians: manualYawDegrees * .pi / 180.0, elevationMeters: 0, confidence: 1, timestamp: CACurrentMediaTime())
            applyActivePose(pose, paint: !isPaused, diagText: "Manual Test · \(Int(round(manualYawDegrees)))°")
        }
    }

    public func nudgeManualHead(dx: Float, dz: Float) {
        guard stage == .vacuuming, let grid = coverageGrid else { return }
        let base = currentHeadPose?.center ?? FloorPoint(grid.worldBounds.centerX, grid.worldBounds.centerZ)
        let b = grid.worldBounds
        let next = FloorPoint(
            max(b.minX + 0.02, min(b.maxX - 0.02, base.x + dx)),
            max(b.minZ + 0.02, min(b.maxZ - 0.02, base.z + dz))
        )
        let pose = HeadPose2D(center: next, yawRadians: manualYawDegrees * .pi / 180.0, elevationMeters: 0, confidence: 1, timestamp: CACurrentMediaTime())
        applyActivePose(pose, paint: !isPaused, diagText: "Manual Test · \(Int(round(manualYawDegrees)))°")
    }

    /// Interpolated 3-case edge-case demo (wide forward, 90° thin slice, 45° diagonal) cleanly clipped outside bed/furniture!
    public func runEdgeCaseDemo() {
        guard let grid = coverageGrid else { return }
        let b = grid.worldBounds
        let cy = b.centerZ
        let t0 = CACurrentMediaTime()

        func demoLine(x: Float, zStart: Float, zEnd: Float, yaw: Float, startTime: TimeInterval) -> HeadPose2D {
            grid.breakStroke()
            let steps = 16
            var last = HeadPose2D(center: FloorPoint(x, zStart), yawRadians: yaw, timestamp: startTime)
            for i in 0...steps {
                let frac = Float(i) / Float(steps)
                let pose = HeadPose2D(
                    center: FloorPoint(x, zStart + (zEnd - zStart) * frac),
                    yawRadians: yaw,
                    timestamp: startTime + Double(i) * 0.04
                )
                grid.applyPose(pose, footprint: footprint)
                last = pose
            }
            return last
        }

        _ = demoLine(x: b.centerX - 0.70, zStart: cy + 0.85, zEnd: cy - 0.85, yaw: 0, startTime: t0)
        _ = demoLine(x: b.centerX - 0.15, zStart: cy + 0.85, zEnd: cy - 0.85, yaw: .pi * 0.5, startTime: t0 + 1.0)
        let localEnd = demoLine(x: b.centerX + 0.45, zStart: cy + 0.95, zEnd: cy - 0.85, yaw: .pi * 0.25, startTime: t0 + 2.0)

        let worldEnd = HeadPose2D(
            center: floorTransform.floorToWorld(localEnd.center),
            yawRadians: PolygonMath.normalizeAngle(localEnd.yawRadians + floorTransform.yawRadians),
            timestamp: localEnd.timestamp
        )
        currentHeadPose = worldEnd
        updateHeadGhostTransform(pose: worldEnd, active: true)
        forceTextureRefresh()
        refreshMinimap()
        let elapsed = accumulatedElapsed + (vacuumStartDate.map { Date().timeIntervalSince($0) } ?? 0)
        stats = grid.stats(elapsedSeconds: elapsed)
    }

    // MARK: - RealityKit Floor Overlay & 3D Head Ghost

    private func setupFloorOverlayEntity(grid: CoverageGrid, floorY: Float) {
        floorOverlayEntity?.removeFromParent()
        floorTexture = nil

        let b = grid.worldBounds
        let mesh = MeshResource.generatePlane(width: b.widthMeters, depth: b.depthMeters)
        guard let cg = grid.makeCGImage(theme: theme, showSubtleGrid: showSubtleGrid) else { return }

        do {
            let tex = try TextureResource.generate(from: cg, options: .init(semantic: .color))
            floorTexture = tex
            var mat = makeUnlitMaterial()
            mat.color = .init(tint: .white, texture: .init(tex))
            // `CoverageGrid.renderRGBA` outputs true premultiplied alpha (~29% blue -> 0% clear/translucent green).
            mat.blending = .transparent(opacity: .init(floatLiteral: 1.0))

            let entity = ModelEntity(mesh: mesh, materials: [mat])
            worldAnchor.addChild(entity)
            floorOverlayEntity = entity
            applyFloorOverlayTransform()
        } catch {
            sessionError = "Overlay texture error: \(error.localizedDescription)"
        }
    }

    private func applyFloorOverlayTransform() {
        guard let entity = floorOverlayEntity else { return }
        entity.position = SIMD3<Float>(
            floorTransform.pivot.x + floorTransform.offsetX,
            floorTransform.floorY + 0.005,
            floorTransform.pivot.z + floorTransform.offsetZ
        )
        // Rotate around room center matching `FloorRigidTransform` (`angle: -yaw` around +Y).
        entity.orientation = simd_quatf(angle: -floorTransform.yawRadians, axis: SIMD3<Float>(0, 1, 0))
    }

    private func uploadFloorTexture(grid: CoverageGrid) {
        guard let cg = grid.makeCGImage(theme: theme, showSubtleGrid: showSubtleGrid),
              let tex = floorTexture else { return }
        try? tex.replace(withImage: cg, options: .init(semantic: .color))
    }

    private func forceTextureRefresh() {
        guard let grid = coverageGrid else { return }
        uploadFloorTexture(grid: grid)
    }

    private func refreshMinimap() {
        guard let grid = coverageGrid,
              let cg = grid.makeCGImage(theme: theme, showSubtleGrid: false) else { return }
        minimapImage = UIImage(cgImage: cg)
    }

    private func rebuildHeadGhostMesh() {
        headGhostEntity?.removeFromParent()
        headGhostEntity = nil
        headInnerEntity = nil
        headArrowEntity = nil

        let hw = footprint.widthMeters * 0.5
        let hd = footprint.depthMeters * 0.5
        let bar: Float = 0.008

        let root = ModelEntity()
        var edgeMat = makeUnlitMaterial()
        edgeMat.color = .init(tint: UIColor(red: 0.25, green: 0.96, blue: 0.68, alpha: 0.90))
        edgeMat.blending = .transparent(opacity: .init(floatLiteral: 0.90))

        let topRail = ModelEntity(mesh: .generatePlane(width: footprint.widthMeters, depth: bar), materials: [edgeMat])
        topRail.position = SIMD3<Float>(0, 0.004, -hd)
        let botRail = ModelEntity(mesh: .generatePlane(width: footprint.widthMeters, depth: bar), materials: [edgeMat])
        botRail.position = SIMD3<Float>(0, 0.004, hd)
        let leftRail = ModelEntity(mesh: .generatePlane(width: bar, depth: footprint.depthMeters), materials: [edgeMat])
        leftRail.position = SIMD3<Float>(-hw, 0.004, 0)
        let rightRail = ModelEntity(mesh: .generatePlane(width: bar, depth: footprint.depthMeters), materials: [edgeMat])
        rightRail.position = SIMD3<Float>(hw, 0.004, 0)

        root.addChild(topRail)
        root.addChild(botRail)
        root.addChild(leftRail)
        root.addChild(rightRail)

        if let innerMesh = makePolygonMesh(footprint.effectivePolygon, yOffset: 0.002) {
            var innerMat = makeUnlitMaterial()
            innerMat.color = .init(tint: UIColor(red: 0.16, green: 0.94, blue: 0.58, alpha: 0.16))
            innerMat.blending = .transparent(opacity: .init(floatLiteral: 0.20))
            let inner = ModelEntity(mesh: innerMesh, materials: [innerMat])
            root.addChild(inner)
            headInnerEntity = inner
        }

        let arrowPoly = [
            FloorPoint(0, hd + 0.045),
            FloorPoint(-0.022, hd + 0.012),
            FloorPoint(0.022, hd + 0.012)
        ]
        if let arrowMesh = makePolygonMesh(arrowPoly, yOffset: 0.005) {
            var arrowMat = makeUnlitMaterial()
            arrowMat.color = .init(tint: .white)
            let arrow = ModelEntity(mesh: arrowMesh, materials: [arrowMat])
            root.addChild(arrow)
            headArrowEntity = arrow
        }

        root.isEnabled = false
        worldAnchor.addChild(root)
        headGhostEntity = root
    }

    private func updateHeadGhostTransform(pose: HeadPose2D, active: Bool) {
        guard let entity = headGhostEntity else { return }
        entity.isEnabled = true
        entity.position = SIMD3<Float>(pose.center.x, lockedFloorY + 0.008, pose.center.z)
        entity.orientation = simd_quatf(angle: -pose.yawRadians, axis: SIMD3<Float>(0, 1, 0))

        if let inner = headInnerEntity {
            var mat = makeUnlitMaterial()
            mat.color = .init(tint: active
                ? UIColor(red: 0.16, green: 0.94, blue: 0.58, alpha: 0.18)
                : UIColor(red: 1.0, green: 0.72, blue: 0.18, alpha: 0.22))
            mat.blending = .transparent(opacity: .init(floatLiteral: 0.22))
            inner.model?.materials = [mat]
        }
    }

    private func makeUnlitMaterial() -> UnlitMaterial {
        if #available(iOS 18.0, *) {
            var mat = UnlitMaterial(applyPostProcessToneMap: false)
            mat.faceCulling = .none
            return mat
        } else {
            return UnlitMaterial()
        }
    }

    private func makePolygonMesh(_ poly: [FloorPoint], yOffset: Float) -> MeshResource? {
        guard poly.count >= 3 else { return nil }
        let c = PolygonMath.centroid(poly)
        var positions: [SIMD3<Float>] = [SIMD3<Float>(c.x, yOffset, c.z)]
        var normals: [SIMD3<Float>] = [SIMD3<Float>(0, 1, 0)]
        for p in poly {
            positions.append(SIMD3<Float>(p.x, yOffset, p.z))
            normals.append(SIMD3<Float>(0, 1, 0))
        }
        var indices: [UInt32] = []
        let count = poly.count
        for i in 0..<count {
            let a = UInt32(i + 1)
            let b = UInt32(((i + 1) % count) + 1)
            let crossY = simd_cross(positions[Int(a)] - positions[0], positions[Int(b)] - positions[0]).y
            if crossY >= 0 {
                indices.append(0)
                indices.append(a)
                indices.append(b)
            } else {
                indices.append(0)
                indices.append(b)
                indices.append(a)
            }
        }
        var desc = MeshDescriptor(name: "HeadFootprint")
        desc.positions = MeshBuffer(positions)
        desc.normals = MeshBuffer(normals)
        desc.primitives = .triangles(indices)
        return try? MeshResource.generate(from: [desc])
    }
}

import Foundation
@preconcurrency import ARKit
@preconcurrency import RealityKit
import SwiftUI
import UIKit
import simd
import Combine

/// Sendable snapshot dispatched from the AR processing queue to `@MainActor`.
private struct FloorScanSnapshot: Sendable {
    let floorY: Float?
    let areaM2: Double
    let usedLiDAR: Bool
    let previewGridImage: CGImage?
    let previewBounds: CoverageGrid.BoundsWorld?
}

private struct FramePoseUpdate: Sendable {
    let cameraTransform: simd_float4x4
    let timestamp: TimeInterval
    let detection: HeadDetectionResult?
    let reticleFloorPoint: FloorPoint?
}

/// Off-main-thread ARKit session delegate that handles heavy LiDAR mesh parsing,
/// floor plane ingestion, and 2D PCA vacuum head detection without stalling 60 FPS AR rendering.
private final class ARFrameBridge: NSObject, ARSessionDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "com.vactrace.arprocessing", qos: .userInteractive)
    let scanner = FloorScannerModel(tileSize: 0.04)
    let tracker = LiDARHeadTracker()

    private let stateLock = NSLock()
    private var stage: AppStage = .scanningFloor
    private var trackingMode: TrackingMode = .autoLiDAR
    private var isPaused: Bool = false
    private var lockedFloorY: Float?
    private var lockedBounds: CoverageGrid.BoundsWorld?
    private var lockedMask: [UInt8] = []
    private var lockedMaskWidth: Int = 0
    private var lockedMaskHeight: Int = 0
    private var lockedMaskCellSize: Float = 0.02
    private var footprint = HeadFootprint()

    private var lastScanEmit: TimeInterval = 0
    private var lastTrackEmit: TimeInterval = 0
    private var isBusyTracking: Bool = false

    var onScanSnapshot: (@Sendable (FloorScanSnapshot) -> Void)?
    var onFramePose: (@Sendable (FramePoseUpdate) -> Void)?
    var onSessionError: (@Sendable (String) -> Void)?

    func configure(
        stage: AppStage,
        trackingMode: TrackingMode,
        isPaused: Bool,
        footprint: HeadFootprint
    ) {
        stateLock.lock()
        self.stage = stage
        self.trackingMode = trackingMode
        self.isPaused = isPaused
        self.footprint = footprint
        stateLock.unlock()
    }

    func setLockedFloor(_ locked: LockedFloorData?) {
        stateLock.lock()
        if let locked {
            lockedFloorY = locked.floorY
            lockedBounds = locked.grid.worldBounds
            lockedMask = locked.grid.cells
            lockedMaskWidth = locked.grid.width
            lockedMaskHeight = locked.grid.height
            lockedMaskCellSize = locked.grid.cellSize
        } else {
            lockedFloorY = nil
            lockedBounds = nil
            lockedMask = []
            lockedMaskWidth = 0
            lockedMaskHeight = 0
        }
        stateLock.unlock()
        tracker.reset()
    }

    func seedTracker(at point: FloorPoint) {
        queue.async { [tracker] in
            tracker.seed(at: point)
        }
    }

    func resetScanner() {
        scanner.reset()
        tracker.reset()
        setLockedFloor(nil)
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        onSessionError?(error.localizedDescription)
    }

    func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
        ingest(anchors: anchors)
    }

    func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
        ingest(anchors: anchors)
    }

    func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        queue.async { [weak self] in
            guard let self else { return }
            for anchor in anchors {
                if let plane = anchor as? ARPlaneAnchor {
                    self.scanner.removePlane(id: plane.identifier)
                }
            }
        }
    }

    func ingest(anchors: [ARAnchor]) {
        stateLock.lock()
        let currentStage = self.stage
        stateLock.unlock()
        guard currentStage == .scanningFloor else { return }

        var floorVerts: [SIMD3<Float>] = []
        var planeSamples: [FloorPlaneSample] = []

        for anchor in anchors {
            if let meshAnchor = anchor as? ARMeshAnchor {
                let geom = meshAnchor.geometry
                let verts = extractFloorVertices(from: geom, transform: meshAnchor.transform)
                if !verts.isEmpty {
                    floorVerts.append(contentsOf: verts)
                }
            } else if let plane = anchor as? ARPlaneAnchor, plane.alignment == .horizontal {
                let worldBoundary = plane.geometry.boundaryVertices.map { local -> FloorPoint in
                    let wp = plane.transform * SIMD4<Float>(local.x, local.y, local.z, 1.0)
                    return FloorPoint(wp.x, wp.z)
                }
                let centerWorld = plane.transform * SIMD4<Float>(plane.center.x, plane.center.y, plane.center.z, 1.0)
                let area = max(0.05, plane.planeExtent.width * plane.planeExtent.height)
                planeSamples.append(FloorPlaneSample(
                    id: plane.identifier,
                    centerY: centerWorld.y,
                    areaM2: area,
                    worldBoundary: worldBoundary
                ))
            }
        }

        if floorVerts.isEmpty && planeSamples.isEmpty { return }
        if !floorVerts.isEmpty {
            self.scanner.ingestFloorMeshVertices(floorVerts)
        }
        for pl in planeSamples {
            self.scanner.upsertPlane(pl)
        }
        let now = CACurrentMediaTime()
        if now - self.lastScanEmit >= 0.25 {
            self.lastScanEmit = now
            let est = self.scanner.currentEstimate()
            var previewCG: CGImage?
            var previewBounds: CoverageGrid.BoundsWorld?
            if let baked = self.scanner.bakeLockedFloor(cellSize: 0.05) {
                previewCG = baked.grid.makeCGImage(theme: .blueToGreen, showSubtleGrid: true)
                previewBounds = baked.grid.worldBounds
            }
            self.onScanSnapshot?(FloorScanSnapshot(
                floorY: est.floorY,
                areaM2: est.areaM2,
                usedLiDAR: est.usedLiDAR,
                previewGridImage: previewCG,
                previewBounds: previewBounds
            ))
        }
    }

    private func extractFloorVertices(from geometry: ARMeshGeometry, transform: simd_float4x4) -> [SIMD3<Float>] {
        let vertices = geometry.vertices
        let faces = geometry.faces
        let classification = geometry.classification

        guard faces.count > 0, faces.indexCountPerPrimitive == 3 else { return [] }
        let vBase = vertices.buffer.contents()
        let fBase = faces.buffer.contents()
        let cBase = classification?.buffer.contents()
        let floorRaw = ARMeshClassification.floor.rawValue

        var out: [SIMD3<Float>] = []
        out.reserveCapacity(min(2048, faces.count))

        // Stride lightly across huge dense meshes so scanning stays effortless.
        let step = max(1, faces.count / 1200)
        for fi in Swift.stride(from: 0, to: faces.count, by: step) {
            if let classification, let cBase {
                let cVal = cBase.advanced(by: classification.offset + fi * classification.stride)
                    .assumingMemoryBound(to: UInt8.self).pointee
                if cVal != floorRaw { continue }
            }

            let faceByteOffset = fi * faces.indexCountPerPrimitive * faces.bytesPerIndex
            let idx0 = readIndex(fBase, offset: faceByteOffset, bytesPerIndex: faces.bytesPerIndex)
            let idx1 = readIndex(fBase, offset: faceByteOffset + faces.bytesPerIndex, bytesPerIndex: faces.bytesPerIndex)
            let idx2 = readIndex(fBase, offset: faceByteOffset + 2 * faces.bytesPerIndex, bytesPerIndex: faces.bytesPerIndex)

            let v0 = readVertex(vBase, source: vertices, index: idx0)
            let v1 = readVertex(vBase, source: vertices, index: idx1)
            let v2 = readVertex(vBase, source: vertices, index: idx2)

            // Fallback normal check when classification isn't available (plain `.mesh` mode): keep only flat horizontal upward surfaces.
            if classification == nil {
                let n = simd_normalize(simd_cross(v1 - v0, v2 - v0))
                let worldN = simd_normalize(SIMD3<Float>(
                    transform.columns.0.x * n.x + transform.columns.1.x * n.y + transform.columns.2.x * n.z,
                    transform.columns.0.y * n.x + transform.columns.1.y * n.y + transform.columns.2.y * n.z,
                    transform.columns.0.z * n.x + transform.columns.1.z * n.y + transform.columns.2.z * n.z
                ))
                if worldN.y < 0.90 { continue }
            }

            let centroidLocal = (v0 + v1 + v2) / 3.0
            let w0 = transform * SIMD4<Float>(v0.x, v0.y, v0.z, 1.0)
            let w1 = transform * SIMD4<Float>(v1.x, v1.y, v1.z, 1.0)
            let w2 = transform * SIMD4<Float>(v2.x, v2.y, v2.z, 1.0)
            let wc = transform * SIMD4<Float>(centroidLocal.x, centroidLocal.y, centroidLocal.z, 1.0)

            out.append(SIMD3<Float>(w0.x, w0.y, w0.z))
            out.append(SIMD3<Float>(w1.x, w1.y, w1.z))
            out.append(SIMD3<Float>(w2.x, w2.y, w2.z))
            out.append(SIMD3<Float>(wc.x, wc.y, wc.z))
        }
        return out
    }

    @inline(__always)
    private func readIndex(_ base: UnsafeMutableRawPointer, offset: Int, bytesPerIndex: Int) -> Int {
        if bytesPerIndex == 4 {
            return Int(base.advanced(by: offset).assumingMemoryBound(to: UInt32.self).pointee)
        } else {
            return Int(base.advanced(by: offset).assumingMemoryBound(to: UInt16.self).pointee)
        }
    }

    @inline(__always)
    private func readVertex(_ base: UnsafeMutableRawPointer, source: ARGeometrySource, index: Int) -> SIMD3<Float> {
        base.advanced(by: source.offset + index * source.stride)
            .assumingMemoryBound(to: SIMD3<Float>.self).pointee
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        stateLock.lock()
        let currentStage = self.stage
        let mode = self.trackingMode
        let paused = self.isPaused
        let floorY = self.lockedFloorY
        let bounds = self.lockedBounds
        let mask = self.lockedMask
        let mw = self.lockedMaskWidth
        let mh = self.lockedMaskHeight
        let mcs = self.lockedMaskCellSize
        let fp = self.footprint
        let busy = self.isBusyTracking
        stateLock.unlock()

        guard currentStage == .vacuuming || currentStage == .configuringHead else { return }
        let camTransform = frame.camera.transform
        let ts = frame.timestamp

        // Compute fast analytic center-ray intersection with the locked floor plane (used by Aim & Wand modes).
        var reticlePt: FloorPoint?
        if let floorY {
            let origin = SIMD3<Float>(camTransform.columns.3.x, camTransform.columns.3.y, camTransform.columns.3.z)
            let forward = -SIMD3<Float>(camTransform.columns.2.x, camTransform.columns.2.y, camTransform.columns.2.z)
            if forward.y < -0.05 {
                let t = (floorY - origin.y) / forward.y
                if t > 0.12 && t < 5.0 {
                    let hit = origin + forward * t
                    reticlePt = FloorPoint(hit.x, hit.z)
                }
            }
        }

        // In Auto LiDAR mode while actively vacuuming, run depth-based cluster + 2D PCA tracker at ~15 Hz.
        if currentStage == .vacuuming,
           mode == .autoLiDAR,
           !paused,
           let floorY,
           let bounds,
           !mask.isEmpty,
           !busy,
           (ts - lastTrackEmit >= 0.06),
           let depthData = frame.smoothedSceneDepth ?? frame.sceneDepth {

            lastTrackEmit = ts
            stateLock.lock()
            isBusyTracking = true
            stateLock.unlock()

            let depthBuf = depthData.depthMap
            let confBuf = depthData.confidenceMap
            let colorBuf = frame.capturedImage
            let intrinsics = frame.camera.intrinsics
            let resolution = frame.camera.imageResolution

            // Delegate runs on `bridge.queue`, so run tracking synchronously to release `ARFrame` immediately.
            let detection = self.tracker.processFrame(
                depthBuffer: depthBuf,
                confidenceBuffer: confBuf,
                colorBuffer: colorBuf,
                cameraTransform: camTransform,
                intrinsics: intrinsics,
                imageResolution: resolution,
                floorY: floorY,
                gridBounds: bounds,
                floorMask: mask,
                maskWidth: mw,
                maskHeight: mh,
                maskCellSize: mcs,
                footprint: fp,
                timestamp: ts
            )
            self.stateLock.lock()
            self.isBusyTracking = false
            self.stateLock.unlock()

            self.onFramePose?(FramePoseUpdate(
                cameraTransform: camTransform,
                timestamp: ts,
                detection: detection,
                reticleFloorPoint: reticlePt
            ))
        } else {
            // Emit lightweight camera-ray update for Aim Reticle / Wand Mount / Preview at ~30 Hz.
            if ts - lastTrackEmit >= 0.03 {
                lastTrackEmit = ts
                onFramePose?(FramePoseUpdate(
                    cameraTransform: camTransform,
                    timestamp: ts,
                    detection: nil,
                    reticleFloorPoint: reticlePt
                ))
            }
        }
    }
}

/// Central `@MainActor` controller for VacTrace AR: manages ARKit session lifecycle,
/// RealityKit blue→green dynamic floor overlay, 3D head footprint ghost, coverage engine,
/// tracking modes, photo configuration, and session timer.
@MainActor
public final class ARSessionManager: ObservableObject {
    @Published public var stage: AppStage = .scanningFloor
    @Published public var footprint: HeadFootprint = HeadFootprint()
    @Published public var headCutoutImage: UIImage?
    @Published public var photoWarning: String?
    @Published public var isProcessingPhoto: Bool = false

    @Published public var theme: CoverageTheme = .blueToGreen {
        didSet {
            forceTextureRefresh()
            refreshMinimap()
        }
    }
    @Published public var trackingMode: TrackingMode = .autoLiDAR {
        didSet {
            syncBridgeConfig()
            coverageGrid?.breakStroke()
            diagnostics = .idle
        }
    }
    @Published public var yawControlMode: YawControlMode = .autoTravel
    @Published public var manualYawDegrees: Float = 0
    @Published public var swivelResponsiveness: Float = 0.65
    @Published public var showSubtleGrid: Bool = true {
        didSet {
            forceTextureRefresh()
            refreshMinimap()
        }
    }
    @Published public var isPaused: Bool = false {
        didSet {
            syncBridgeConfig()
            if isPaused {
                coverageGrid?.breakStroke()
            }
        }
    }

    // Scanning feedback
    @Published public var detectedFloorAreaM2: Double = 0
    @Published public var hasDetectedFloor: Bool = false
    @Published public var usingLiDARMesh: Bool = false
    @Published public var supportsLiDAR: Bool = false
    @Published public var supportsSceneDepth: Bool = false
    @Published public var sessionError: String?

    // Vacuuming feedback
    @Published public var stats: VacuumStats = .empty
    @Published public var diagnostics: TrackingDiagnostics = .idle
    @Published public var minimapImage: UIImage?
    @Published public var currentHeadPose: HeadPose2D?

    public private(set) var coverageGrid: CoverageGrid?
    public private(set) var lockedFloorY: Float = 0

    private weak var arView: ARView?
    private let bridge = ARFrameBridge()

    private let worldAnchor = AnchorEntity(world: .zero)
    private var floorOverlayEntity: ModelEntity?
    private var floorTexture: TextureResource?
    private var scanPreviewEntity: ModelEntity?
    private var scanPreviewTexture: TextureResource?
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
        self.supportsLiDAR = ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) ||
            ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
        self.supportsSceneDepth = ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) ||
            ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)

        if !supportsLiDAR || !supportsSceneDepth {
            self.trackingMode = .aimReticle
        }

        bridge.onScanSnapshot = { [weak self] snapshot in
            Task { @MainActor in
                self?.handleScanSnapshot(snapshot)
            }
        }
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

    public func attach(arView: ARView) {
        self.arView = arView
        arView.session.delegateQueue = bridge.queue
        arView.session.delegate = bridge
        arView.environment.background = .cameraFeed()
        arView.scene.anchors.append(worldAnchor)
        startARSession()
        syncBridgeConfig()
    }

    private func startARSession() {
        guard let arView else { return }
        sessionError = nil
        let config = ARWorldTrackingConfiguration()
        config.planeDetection = [.horizontal]
        config.environmentTexturing = .automatic

        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
            config.sceneReconstruction = .meshWithClassification
        } else if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            config.sceneReconstruction = .mesh
        }

        if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
            config.frameSemantics.insert(.smoothedSceneDepth)
        } else if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }

        arView.session.run(config, options: [.resetTracking, .removeExistingAnchors])
    }

    public func syncBridgeConfig() {
        bridge.configure(
            stage: stage,
            trackingMode: trackingMode,
            isPaused: isPaused,
            footprint: footprint
        )
    }

    public func updateFootprint(_ newFootprint: HeadFootprint) {
        footprint = newFootprint
        syncBridgeConfig()
        rebuildHeadGhostMesh()
    }

    // MARK: - Stage 1: Scanning

    private func handleScanSnapshot(_ snap: FloorScanSnapshot) {
        guard stage == .scanningFloor else { return }
        detectedFloorAreaM2 = snap.areaM2
        hasDetectedFloor = snap.floorY != nil && snap.areaM2 >= 0.25
        usingLiDARMesh = snap.usedLiDAR

        if let floorY = snap.floorY,
           let bounds = snap.previewBounds,
           let cg = snap.previewGridImage {
            updateScanPreviewEntity(floorY: floorY, bounds: bounds, cgImage: cg)
        }
    }

    private func updateScanPreviewEntity(floorY: Float, bounds: CoverageGrid.BoundsWorld, cgImage: CGImage) {
        let w = max(0.2, bounds.widthMeters)
        let d = max(0.2, bounds.depthMeters)
        let mesh = MeshResource.generatePlane(width: w, depth: d)

        do {
            if let existingTex = scanPreviewTexture {
                try existingTex.replace(withImage: cgImage, options: .init(semantic: .color))
            } else {
                scanPreviewTexture = try TextureResource.generate(from: cgImage, options: .init(semantic: .color))
            }
            var mat = makeUnlitMaterial()
            if let tex = scanPreviewTexture {
                mat.color = .init(tint: .white.withAlphaComponent(0.75), texture: .init(tex))
            }
            mat.blending = .transparent(opacity: .init(floatLiteral: 0.72))

            if let entity = scanPreviewEntity {
                entity.model?.mesh = mesh
                entity.model?.materials = [mat]
                entity.position = SIMD3<Float>(bounds.centerX, floorY + 0.004, bounds.centerZ)
            } else {
                let entity = ModelEntity(mesh: mesh, materials: [mat])
                entity.position = SIMD3<Float>(bounds.centerX, floorY + 0.004, bounds.centerZ)
                worldAnchor.addChild(entity)
                scanPreviewEntity = entity
            }
        } catch {
            // Silently ignore transient texture error on preview tick
        }
    }

    /// Locks the scanned room floor and proceeds to vacuum head setup.
    public func lockFloorAndContinue() {
        let baked = bridge.scanner.bakeLockedFloor(cellSize: 0.02)
        guard let locked = baked else {
            // Simulator / quick-test fallback: create a 3m × 3m virtual floor in front of camera.
            let demoGrid = CoverageGrid.rectangular(minX: -1.5, minZ: -1.5, widthMeters: 3.0, depthMeters: 3.0, cellSize: 0.02)
            let demoLocked = LockedFloorData(floorY: -1.1, grid: demoGrid, estimatedAreaM2: 9.0, usedLiDARMesh: false)
            applyLockedFloor(demoLocked)
            return
        }
        applyLockedFloor(locked)
    }

    /// Explicit demo floor mode so the user can test every edge case (90° thin slice, diagonal, pivot) without scanning a room.
    public func startDemoFloor() {
        let grid = CoverageGrid.rectangular(minX: -1.4, minZ: -1.2, widthMeters: 2.8, depthMeters: 2.4, cellSize: 0.02)
        let locked = LockedFloorData(floorY: -1.0, grid: grid, estimatedAreaM2: 6.72, usedLiDARMesh: false)
        applyLockedFloor(locked)
        trackingMode = .manualTest
        stage = .configuringHead
        syncBridgeConfig()
    }

    private func applyLockedFloor(_ locked: LockedFloorData) {
        lockedFloorY = locked.floorY
        coverageGrid = locked.grid
        usingLiDARMesh = locked.usedLiDARMesh
        detectedFloorAreaM2 = locked.estimatedAreaM2
        bridge.setLockedFloor(locked)

        scanPreviewEntity?.removeFromParent()
        scanPreviewEntity = nil
        scanPreviewTexture = nil

        setupFloorOverlayEntity(grid: locked.grid, floorY: locked.floorY)
        rebuildHeadGhostMesh()
        stats = locked.grid.stats(elapsedSeconds: 0)
        refreshMinimap()

        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        stage = .configuringHead
        syncBridgeConfig()
    }

    // MARK: - Stage 2: Head Photo Setup

    public func processHeadPhoto(data: Data) {
        isProcessingPhoto = true
        photoWarning = nil
        Task {
            let result = await HeadPhotoProcessor.process(imageData: data)
            await MainActor.run {
                self.isProcessingPhoto = false
                guard let result else {
                    self.photoWarning = "Could not isolate the vacuum head. Try a clearer photo or pick a preset shape."
                    return
                }
                self.headCutoutImage = UIImage(data: result.cutoutPNGData)
                var updated = self.footprint
                updated.normalizedSilhouette = result.normalizedSilhouette
                updated.dominantColorRGB = result.dominantColorRGB

                if result.likelyAngledPhoto {
                    // For 3/4 angled product shots (like a swivel head with the elbow sticking up),
                    // recommend clean Swivel T-Head footprint so the neck doesn't inflate floor depth!
                    updated.shapeKind = .trapezoidNozzle
                    self.photoWarning = "Looks like a 3/4 angled photo — using Swivel T-Head footprint so the neck doesn't inflate depth. Adjust width/depth cm below or switch to Photo Cutout for top-down shots."
                } else {
                    updated.shapeKind = .photoSilhouette
                    let estimatedDepth = max(0.03, min(0.30, updated.widthMeters / max(1.0, result.aspectWidthOverDepth)))
                    updated.depthMeters = estimatedDepth
                    self.photoWarning = result.usedVisionMask ? nil : "Used background color cutout — verify the silhouette preview below."
                }
                self.updateFootprint(updated)
            }
        }
    }

    public func applyPreset(_ preset: HeadPreset) {
        var updated = footprint
        updated.name = preset.name
        updated.widthMeters = preset.widthCm / 100.0
        updated.depthMeters = preset.depthCm / 100.0
        updated.suctionWidthRatio = preset.suctionWidthRatio
        updated.shapeKind = preset.shape
        updateFootprint(updated)
    }

    public func startVacuuming() {
        guard coverageGrid != nil else { return }
        stage = .vacuuming
        isPaused = false
        accumulatedElapsed = 0
        vacuumStartDate = Date()
        lastReportedMilestone = 0
        lastAimCenter = nil
        lastWandCenter = nil
        diagnostics = .idle
        coverageGrid?.breakStroke()
        syncBridgeConfig()

        // Seed manual test head at floor center so it's immediately visible!
        if trackingMode == .manualTest, let grid = coverageGrid {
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
        stats = .empty
        minimapImage = nil
        currentHeadPose = nil
        hasDetectedFloor = false
        detectedFloorAreaM2 = 0
        diagnostics = .idle

        floorOverlayEntity?.removeFromParent()
        floorOverlayEntity = nil
        floorTexture = nil
        scanPreviewEntity?.removeFromParent()
        scanPreviewEntity = nil
        scanPreviewTexture = nil
        headGhostEntity?.removeFromParent()
        headGhostEntity = nil
        headInnerEntity = nil
        headArrowEntity = nil

        bridge.resetScanner()
        stage = .scanningFloor
        syncBridgeConfig()
        startARSession()
    }

    private func tickTimer() {
        guard stage == .vacuuming, let grid = coverageGrid else { return }
        let elapsed: TimeInterval
        if let start = vacuumStartDate, !isPaused {
            elapsed = accumulatedElapsed + Date().timeIntervalSince(start)
        } else {
            elapsed = accumulatedElapsed
        }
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
        guard stage == .vacuuming, let grid = coverageGrid else { return }
        guard !isPaused else { return }

        switch trackingMode {
        case .autoLiDAR:
            if let det = update.detection {
                let wasLocked = diagnostics.isLocked
                diagnostics = det.diagnostics
                if det.diagnostics.isLocked && !wasLocked {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                applyActivePose(det.pose, paint: !det.diagnostics.isLifted, diagText: det.diagnostics.statusText)
            } else {
                diagnostics = TrackingDiagnostics(
                    statusText: "Searching — point at vacuum head or tap it",
                    isLocked: false,
                    isLifted: false,
                    confidence: 0,
                    detectedMajorCm: 0,
                    detectedMinorCm: 0,
                    yawDegrees: diagnostics.yawDegrees
                )
            }

        case .aimReticle:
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
            let deg = Int(round(yaw * 180 / .pi))
            applyActivePose(pose, paint: grid.isFloor(at: pt), diagText: "Aim Reticle · \(deg)°")

        case .wandMount:
            // Project phone's handle axis (`-Y` in phone portrait coordinates down the vacuum wand) to floor plane `y = lockedFloorY`.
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
            guard rayDir.y < -0.1 else { return }
            let t = (lockedFloorY - origin.y) / rayDir.y
            guard t > 0.15 && t < 3.0 else { return }
            let hit = origin + rayDir * t
            let pt = FloorPoint(hit.x, hit.z)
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
            let deg = Int(round(currentWandYaw * 180 / .pi))
            applyActivePose(pose, paint: true, diagText: "Wand Clip · \(deg)°")

        case .manualTest:
            break
        }
    }

    private func extractPhoneFloorYaw(from transform: simd_float4x4) -> Float {
        // Camera right vector (`+X`) projected onto floor plane gives the brush bar orientation directly.
        let rx = transform.columns.0.x
        let rz = transform.columns.0.z
        return atan2(rz, rx)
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

        let changed = grid.applyPose(pose, footprint: footprint)
        if changed {
            let now = CACurrentMediaTime()
            if now - lastTextureUpload >= 0.045 { // ~22 Hz smooth GPU updates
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

    /// Tapping the AR view in `Auto` mode raycasts to the floor and seeds the LiDAR tracker there.
    public func handleTap(at screenPoint: CGPoint) {
        guard stage == .vacuuming, let arView else { return }
        if let result = arView.raycast(from: screenPoint, allowing: .estimatedPlane, alignment: .horizontal).first {
            let wp = result.worldTransform.columns.3
            let pt = FloorPoint(wp.x, wp.z)
            bridge.seedTracker(at: pt)
            if trackingMode == .manualTest {
                let pose = HeadPose2D(center: pt, yawRadians: manualYawDegrees * .pi / 180.0, elevationMeters: 0, confidence: 1, timestamp: CACurrentMediaTime())
                applyActivePose(pose, paint: true, diagText: "Manual Test · \(Int(round(manualYawDegrees)))°")
            }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    /// Two-finger rotate gesture lets users twist head angle directly (awesome for diagonal / thin-slice edge cases).
    public func handleRotationGesture(deltaRadians: Float) {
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

    /// Runs a quick visual demonstration of the 3 edge cases on the floor:
    /// 1) straight forward (wide swath), 2) rotated 90° (thin slice), 3) diagonal 45° band!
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

        // 1. Wide forward push (yaw = 0°, move along Z)
        _ = demoLine(x: b.centerX - 0.65, zStart: cy + 0.55, zEnd: cy - 0.55, yaw: 0, startTime: t0)
        // 2. Sideways thin slice (yaw = 90°, move along Z)
        _ = demoLine(x: b.centerX, zStart: cy + 0.55, zEnd: cy - 0.55, yaw: .pi * 0.5, startTime: t0 + 1.0)
        // 3. Diagonal 45° band (yaw = 45°, move along Z)
        let endPose = demoLine(x: b.centerX + 0.65, zStart: cy + 0.55, zEnd: cy - 0.55, yaw: .pi * 0.25, startTime: t0 + 2.0)

        currentHeadPose = endPose
        updateHeadGhostTransform(pose: endPose, active: true)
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
            mat.blending = .transparent(opacity: .init(floatLiteral: 1.0))

            let entity = ModelEntity(mesh: mesh, materials: [mat])
            entity.position = SIMD3<Float>(b.centerX, floorY + 0.004, b.centerZ)
            worldAnchor.addChild(entity)
            floorOverlayEntity = entity
        } catch {
            sessionError = "Overlay texture error: \(error.localizedDescription)"
        }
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

        guard let shellMesh = makePolygonMesh(footprint.shellPolygon, yOffset: 0) else { return }
        var shellMat = makeUnlitMaterial()
        shellMat.color = .init(tint: UIColor(white: 1.0, alpha: 0.25))
        shellMat.blending = .transparent(opacity: .init(floatLiteral: 0.55))

        let root = ModelEntity(mesh: shellMesh, materials: [shellMat])

        // Active suction strip inside the outer shell
        if let innerMesh = makePolygonMesh(footprint.effectivePolygon, yOffset: 0.002) {
            var innerMat = makeUnlitMaterial()
            innerMat.color = .init(tint: UIColor(red: 0.16, green: 0.94, blue: 0.58, alpha: 0.72))
            innerMat.blending = .transparent(opacity: .init(floatLiteral: 0.75))
            let inner = ModelEntity(mesh: innerMesh, materials: [innerMat])
            root.addChild(inner)
            headInnerEntity = inner
        }

        // Crisp front direction arrow pointing along local `+Z`
        let arrowPoly = [
            FloorPoint(0, footprint.depthMeters * 0.85),
            FloorPoint(-0.025, footprint.depthMeters * 0.42),
            FloorPoint(0.025, footprint.depthMeters * 0.42)
        ]
        if let arrowMesh = makePolygonMesh(arrowPoly, yOffset: 0.004) {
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
        entity.position = SIMD3<Float>(pose.center.x, lockedFloorY + 0.012, pose.center.z)
        // Rotate local (x, z) by `+yaw` matching `HeadPose2D.transformLocal`:
        // x' = x cos - z sin, z' = x sin + z cos  ==> rotation around world -Y by `yaw` (or +Y by `-yaw`)!
        entity.orientation = simd_quatf(angle: -pose.yawRadians, axis: SIMD3<Float>(0, 1, 0))

        if let inner = headInnerEntity {
            var mat = makeUnlitMaterial()
            mat.color = .init(tint: active
                ? UIColor(red: 0.16, green: 0.94, blue: 0.58, alpha: 0.78)
                : UIColor(red: 1.0, green: 0.72, blue: 0.18, alpha: 0.65))
            mat.blending = .transparent(opacity: .init(floatLiteral: 0.78))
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

    /// Fan mesh builder for simple 2D floor polygons in RealityKit (`x, z` plane),
    /// ensuring `+Y` upward triangle winding so meshes render reliably on iOS 17+.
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

import SwiftUI
@preconcurrency import RoomPlan

struct RoomPlanScanView: View {
    @ObservedObject var manager: ARSessionManager

    var body: some View {
        ZStack {
            if manager.supportsRoomPlan {
                RoomPlanCaptureContainer(manager: manager)
                    .ignoresSafeArea()
            } else {
                Color(red: 0.04, green: 0.07, blue: 0.13).ignoresSafeArea()
                VStack(spacing: 12) {
                    Image(systemName: "lidar.scanner")
                        .font(.system(size: 44))
                        .foregroundStyle(.cyan)
                    Text("RoomPlan Requires LiDAR")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.white)
                    Text("Run on a LiDAR iPhone/iPad (12 Pro+) or test the demo floor with a bed cutout below.")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 36)
                }
            }

            VStack(spacing: 0) {
                // Top status row
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("VacTrace AR")
                            .font(.headline.weight(.bold))
                            .foregroundStyle(.white)
                        Text("Step 1 of 4 · RoomPlan Scan")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.8))
                    }
                    Spacer()
                    HStack(spacing: 6) {
                        Circle()
                            .fill(manager.scannedFloorCount > 0 ? Color.green : (manager.scannedWallCount > 0 ? Color.yellow : Color.cyan))
                            .frame(width: 8, height: 8)
                        Text("\(manager.scannedWallCount) walls · \(manager.scannedFloorCount) floor")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)

                if !manager.scannedObstacleNames.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Array(manager.scannedObstacleNames.prefix(8).enumerated()), id: \.offset) { _, name in
                                Text("Cut out: \(name)")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(Color.blue.opacity(0.65), in: Capsule())
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                    .padding(.top, 8)
                }

                if let error = manager.sessionError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.red.opacity(0.82), in: RoundedRectangle(cornerRadius: 12))
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                }

                Spacer()

                // Bottom action card
                VStack(spacing: 12) {
                    if manager.supportsRoomPlan {
                        Text(manager.isFinalizingScan
                             ? manager.finalizingStatus
                             : "Pan around the room so RoomPlan sees straight walls, your bed, sofa & cabinets. Furniture footprints are cut out automatically.")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.88))
                            .multilineTextAlignment(.center)

                        Button {
                            if manager.isFinalizingScan {
                                manager.finishNowUsingLiveSnapshot()
                            } else {
                                manager.requestFinishRoomPlanScan()
                            }
                        } label: {
                            HStack(spacing: 8) {
                                if manager.isFinalizingScan {
                                    ProgressView().tint(.white)
                                    Text("Tap to Force Continue Now")
                                } else {
                                    Image(systemName: "checkmark.rectangle.portrait.fill")
                                    Text("Finish & Lock Floor Plan")
                                }
                            }
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(manager.isFinalizingScan ? Color.orange : Color.blue, in: RoundedRectangle(cornerRadius: 16))
                            .foregroundStyle(.white)
                        }
                    }

                    Button {
                        manager.startDemoFloor()
                    } label: {
                        Text("Skip scan · Try Demo Floor (with Bed Cutout)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
                .padding(16)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22))
                .padding(.horizontal, 16)
                .padding(.bottom, 22)
            }
        }
    }
}

/// Wraps Apple's native `RoomCaptureView` wired directly to the manager's **shared `ARSession`**
/// so stopping with `pauseARSession: false` keeps exact world coordinates locked for RealityKit!
/// Also extracts live `CapturedRoom` floor + furniture snapshots on every update so finishing
/// never stalls even if `RoomBuilder` or `didEndWith` hangs.
private struct RoomPlanCaptureContainer: UIViewRepresentable {
    let manager: ARSessionManager

    func makeCoordinator() -> Coordinator {
        Coordinator(manager: manager)
    }

    func makeUIView(context: Context) -> RoomCaptureView {
        let view = RoomCaptureView(frame: .zero, arSession: manager.arSession)
        view.isModelEnabled = true
        view.captureSession.delegate = context.coordinator
        context.coordinator.captureView = view
        // Start slightly deferred so the view is mounted in a window with non-zero bounds.
        DispatchQueue.main.async {
            context.coordinator.startScan()
        }
        return view
    }

    func updateUIView(_ uiView: RoomCaptureView, context: Context) {
        if context.coordinator.lastScanTrigger != manager.roomPlanScanTrigger {
            context.coordinator.lastScanTrigger = manager.roomPlanScanTrigger
            context.coordinator.startScan()
        }
        if context.coordinator.lastFinishTrigger != manager.roomPlanFinishTrigger {
            context.coordinator.lastFinishTrigger = manager.roomPlanFinishTrigger
            context.coordinator.stopAndKeepARSession()
        }
    }

    @MainActor
    final class Coordinator: NSObject, RoomCaptureSessionDelegate {
        private let manager: ARSessionManager
        weak var captureView: RoomCaptureView?
        var lastScanTrigger: Int
        var lastFinishTrigger: Int
        private var hasStoppedForCurrentRun = false

        init(manager: ARSessionManager) {
            self.manager = manager
            self.lastScanTrigger = manager.roomPlanScanTrigger
            self.lastFinishTrigger = manager.roomPlanFinishTrigger
        }

        func startScan() {
            guard let captureView else { return }
            hasStoppedForCurrentRun = false
            captureView.captureSession.delegate = self
            var config = RoomCaptureSession.Configuration()
            config.isCoachingEnabled = true
            captureView.captureSession.run(configuration: config)
        }

        func stopAndKeepARSession() {
            guard let captureView, !hasStoppedForCurrentRun else { return }
            hasStoppedForCurrentRun = true
            // Keep underlying ARSession alive so RoomPlan walls/bed cutouts stay locked to the room!
            captureView.captureSession.stop(pauseARSession: false)
        }

        private nonisolated func forwardLiveRoom(_ room: CapturedRoom) {
            let wallCount = room.walls.count
            let extracted = RoomPlanFloorBuilder.extract(from: room)
            Task { @MainActor [weak self] in
                self?.manager.updateLiveRoomPlanSnapshot(
                    walls: wallCount,
                    floors: extracted.floors,
                    obstacles: extracted.obstacles
                )
            }
        }

        nonisolated func captureSession(_ session: RoomCaptureSession, didAdd room: CapturedRoom) {
            forwardLiveRoom(room)
        }

        nonisolated func captureSession(_ session: RoomCaptureSession, didChange room: CapturedRoom) {
            forwardLiveRoom(room)
        }

        nonisolated func captureSession(_ session: RoomCaptureSession, didUpdate room: CapturedRoom) {
            forwardLiveRoom(room)
        }

        nonisolated func captureSession(_ session: RoomCaptureSession, didEndWith data: CapturedRoomData, error: Error?) {
            let errMsg = error?.localizedDescription
            Task { @MainActor [weak self] in
                self?.manager.handleRoomPlanFinished(data: data, error: errMsg)
            }
        }
    }
}

import SwiftUI

/// Step 2 of 4: Manually align the RoomPlan floor plan to your real room walls & bed!
/// - Drag (1 or 2 fingers) to slide horizontally relative to the camera.
/// - Twist with 2 fingers to rotate around the room center.
/// - **No resizing / scale is strictly locked at 1.0× real-world meters.**
struct AlignFloorView: View {
    @ObservedObject var manager: ARSessionManager
    @State private var lastDrag: CGSize = .zero
    @State private var lastAngle: Angle = .zero

    var body: some View {
        GeometryReader { geo in
            let viewSize = geo.size

            ZStack {
                // Full-screen rigid pan + rotate gesture surface (intentionally NO MagnificationGesture!)
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 2)
                            .onChanged { value in
                                let delta = CGSize(
                                    width: value.translation.width - lastDrag.width,
                                    height: value.translation.height - lastDrag.height
                                )
                                lastDrag = value.translation
                                manager.applyFloorAlignmentDelta(screenPanDelta: delta, deltaYawRadians: 0, viewSize: viewSize)
                            }
                            .onEnded { _ in
                                lastDrag = .zero
                            }
                            .simultaneously(with:
                                RotateGesture(minimumAngleDelta: .degrees(0.5))
                                    .onChanged { value in
                                        let delta = Float((value.rotation - lastAngle).radians)
                                        lastAngle = value.rotation
                                        manager.applyFloorAlignmentDelta(screenPanDelta: .zero, deltaYawRadians: delta, viewSize: viewSize)
                                    }
                                    .onEnded { _ in
                                        lastAngle = .zero
                                    }
                            )
                    )

                VStack(spacing: 0) {
                    // Top header
                    HStack {
                        Button {
                            manager.rescanRoom()
                        } label: {
                            Label("Rescan", systemImage: "chevron.left")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                        Spacer()
                        Text("Step 2 of 4 · Align Floor Plan")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)

                    Text("Drag to move · Twist with 2 fingers to rotate\n(Size is locked 1:1 — no resizing)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                        .padding(.top, 12)
                        .allowsHitTesting(false)

                    Spacer()

                    // Bottom rigid adjustment controls
                    VStack(spacing: 10) {
                        let tx = manager.floorTransform
                        HStack {
                            Text(String(format: "ΔX %+.0f cm · ΔZ %+.0f cm · %+.1f°", tx.offsetX * 100, tx.offsetZ * 100, tx.yawRadians * 180 / .pi))
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(.cyan)
                            Spacer()
                            Button("Reset") {
                                manager.resetFloorAlignment()
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.8))
                        }

                        // Fine rotation nudge bar
                        HStack(spacing: 8) {
                            NudgeButton(label: "-5°") { manager.nudgeFloorYaw(degrees: -5) }
                            NudgeButton(label: "-1°") { manager.nudgeFloorYaw(degrees: -1) }
                            NudgeButton(label: "+1°") { manager.nudgeFloorYaw(degrees: 1) }
                            NudgeButton(label: "+5°") { manager.nudgeFloorYaw(degrees: 5) }
                            NudgeButton(label: "+90°") { manager.nudgeFloorYaw(degrees: 90) }
                        }

                        // Subtle height nudge if floor floats slightly above/below real floor
                        HStack(spacing: 8) {
                            Text("Height")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.75))
                            Spacer()
                            NudgeButton(label: "-2 cm") { manager.nudgeFloorY(meters: -0.02) }
                            NudgeButton(label: "+2 cm") { manager.nudgeFloorY(meters: 0.02) }
                        }

                        Toggle("Cut out tables & chairs too", isOn: $manager.excludeTablesAndChairs)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .tint(.blue)

                        Button {
                            manager.confirmFloorAlignment()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "checkmark.circle.fill")
                                Text("Aligned · Lock Vacuum Head Next")
                                    .fontWeight(.bold)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(Color.blue, in: RoundedRectangle(cornerRadius: 14))
                            .foregroundStyle(.white)
                        }
                    }
                    .padding(14)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22))
                    .padding(.horizontal, 14)
                    .padding(.bottom, 18)
                }
            }
            .onAppear {
                manager.updateViewportSize(viewSize)
            }
            .onChange(of: viewSize) { _, newSize in
                manager.updateViewportSize(newSize)
            }
        }
    }
}

private struct NudgeButton: View {
    let label: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.caption2.weight(.bold).monospacedDigit())
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
                .foregroundStyle(.white)
        }
    }
}

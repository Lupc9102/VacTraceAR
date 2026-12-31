import SwiftUI

struct ScanOverlayView: View {
    @ObservedObject var manager: ARSessionManager

    var body: some View {
        VStack(spacing: 0) {
            // Top bar
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("VacTrace AR")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.white)
                    Text("Step 1 of 3 · Scan Floor")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.75))
                }
                Spacer()
                HStack(spacing: 6) {
                    Circle()
                        .fill(manager.usingLiDARMesh ? Color.cyan : (manager.supportsLiDAR ? Color.blue : Color.orange))
                        .frame(width: 8, height: 8)
                    Text(manager.usingLiDARMesh ? "LiDAR Mesh" : (manager.supportsLiDAR ? "Scanning LiDAR" : "Plane Mode"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)

            if let error = manager.sessionError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.red.opacity(0.75), in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, 16)
                    .padding(.top, 10)
            }

            Spacer()

            // Center subtle scan guidance when floor isn't locked yet
            if !manager.hasDetectedFloor {
                VStack(spacing: 10) {
                    Image(systemName: "camera.metering.center.weighted")
                        .font(.system(size: 36, weight: .light))
                        .foregroundStyle(.cyan)
                    Text("Point at your floor and pan slowly")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Text("Walk near walls, sofa edges & doorways so the translucent blue map hugs the room.")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                }
                .padding(18)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
                .padding(.horizontal, 28)
            }

            Spacer()

            // Bottom card
            VStack(spacing: 14) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("DETECTED FLOOR")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white.opacity(0.65))
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(String(format: "%.1f", manager.detectedFloorAreaM2))
                                .font(.system(size: 36, weight: .heavy, design: .rounded).monospacedDigit())
                                .foregroundStyle(.white)
                                .contentTransition(.numericText())
                            Text("m²")
                                .font(.headline.weight(.semibold))
                                .foregroundStyle(.cyan)
                        }
                    }
                    Spacer()
                    Image(systemName: manager.hasDetectedFloor ? "checkmark.circle.fill" : "waveform.path.ecg")
                        .font(.title2)
                        .foregroundStyle(manager.hasDetectedFloor ? .green : .cyan)
                }

                Button {
                    manager.lockFloorAndContinue()
                } label: {
                    HStack {
                        Image(systemName: "lock.fill")
                        Text(manager.hasDetectedFloor ? "Lock Floor & Set Vacuum Head" : "Lock Floor (Or Use Virtual 3×3m)")
                            .fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(manager.hasDetectedFloor ? Color.blue : Color.blue.opacity(0.65), in: RoundedRectangle(cornerRadius: 16))
                    .foregroundStyle(.white)
                }

                Button {
                    manager.startDemoFloor()
                } label: {
                    Text("Skip scan · Try Demo Floor (Test 90° & Diagonal)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.8))
                }
            }
            .padding(18)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24))
            .padding(.horizontal, 16)
            .padding(.bottom, 22)
        }
    }
}

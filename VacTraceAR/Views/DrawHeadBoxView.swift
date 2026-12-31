import SwiftUI

/// Step 2: Drag a box directly over your vacuum head sitting flat on the floor.
/// Corners raycast straight onto the locked `floorY` plane to measure real-world width × depth
/// automatically and seed Apple Vision `VNTrackObjectRequest` tracking!
struct DrawHeadBoxView: View {
    @ObservedObject var manager: ARSessionManager
    @State private var boxRect: CGRect?
    @State private var dragStart: CGPoint?
    @State private var liveMeasurement: BoxCalibrationResult?

    var body: some View {
        GeometryReader { geo in
            let viewSize = geo.size

            ZStack {
                // Full-screen transparent drawing gesture surface
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 6)
                            .onChanged { value in
                                if dragStart == nil {
                                    dragStart = value.startLocation
                                }
                                let p0 = dragStart ?? value.startLocation
                                let p1 = value.location
                                let rect = CGRect(
                                    x: min(p0.x, p1.x),
                                    y: min(p0.y, p1.y),
                                    width: max(20, abs(p1.x - p0.x)),
                                    height: max(20, abs(p1.y - p0.y))
                                )
                                boxRect = rect
                                liveMeasurement = manager.measureBoxOnFloor(screenRect: rect, viewSize: viewSize)
                            }
                            .onEnded { _ in
                                dragStart = nil
                                if let rect = boxRect {
                                    liveMeasurement = manager.measureBoxOnFloor(screenRect: rect, viewSize: viewSize)
                                }
                            }
                    )

                // Drawn selection box overlay
                if let rect = boxRect {
                    Rectangle()
                        .fill(Color.mint.opacity(0.14))
                        .overlay(
                            Rectangle()
                                .stroke(Color.mint, style: StrokeStyle(lineWidth: 2.5, dash: [8, 5]))
                        )
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)

                    // Corner dots for crisp precision feedback
                    ForEach(0..<4, id: \.self) { idx in
                        let cx = (idx == 0 || idx == 3) ? rect.minX : rect.maxX
                        let cy = (idx == 0 || idx == 1) ? rect.minY : rect.maxY
                        Circle()
                            .fill(Color.mint)
                            .frame(width: 12, height: 12)
                            .position(x: cx, y: cy)
                    }

                    // Live real-world ground-plane size pill above box
                    if let m = liveMeasurement {
                        Text(String(format: "≈ %.0f × %.0f cm", m.widthMeters * 100, m.depthMeters * 100))
                            .font(.caption.weight(.bold).monospacedDigit())
                            .foregroundStyle(.black)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.mint, in: Capsule())
                            .position(x: rect.midX, y: max(48, rect.minY - 22))
                    } else {
                        Text("Aim lower at the floor")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Color.orange.opacity(0.85), in: Capsule())
                            .position(x: rect.midX, y: max(48, rect.minY - 22))
                    }
                }

                // Floating top & bottom instructions
                VStack(spacing: 0) {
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
                        Text("Step 2 of 3 · Box Vacuum Head")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)

                    if boxRect == nil {
                        Text("Point at your vacuum head flat on the floor,\nthen drag a box around it")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                            .padding(.top, 20)
                    }

                    Spacer()

                    if let warn = manager.boxCalibrationWarning {
                        Text(warn)
                            .font(.caption)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .padding(10)
                            .background(Color.orange.opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
                            .padding(.horizontal, 16)
                            .padding(.bottom, 8)
                    }

                    VStack(spacing: 10) {
                        HStack {
                            Toggle("Cut out tables & chairs too", isOn: $manager.excludeTablesAndChairs)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .tint(.blue)
                        }

                        Picker("Overlay", selection: $manager.theme) {
                            ForEach(CoverageTheme.allCases) { t in
                                Text(t.displayName).tag(t)
                            }
                        }
                        .pickerStyle(.segmented)

                        HStack(spacing: 10) {
                            Button {
                                boxRect = nil
                                liveMeasurement = nil
                            } label: {
                                Text("Clear")
                                    .font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 18)
                                    .padding(.vertical, 14)
                                    .background(Color.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 14))
                                    .foregroundStyle(.white)
                            }
                            .disabled(boxRect == nil)

                            Button {
                                if let rect = boxRect {
                                    manager.confirmHeadBoxAndStart(screenRect: rect, viewSize: viewSize)
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "play.fill")
                                    Text("Lock Box & Start Vacuuming")
                                        .fontWeight(.bold)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                                .background(boxRect != nil ? Color.blue : Color.blue.opacity(0.45), in: RoundedRectangle(cornerRadius: 14))
                                .foregroundStyle(.white)
                            }
                            .disabled(boxRect == nil)
                        }

                        Button {
                            manager.startManualWithoutBox()
                        } label: {
                            Text("Skip box · Use Manual / Demo Mode")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.8))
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

import SwiftUI

/// Step 2: Drag a loose box over your vacuum head flat on the floor — VacTrace AR immediately
/// locks onto the head's **exact rotated rectangle by pixel contrast** in YCbCr camera space,
/// projects the 4 corners onto the locked floor plane, and snaps a sleek oriented quad onto it!
struct DrawHeadBoxView: View {
    @ObservedObject var manager: ARSessionManager
    @State private var boxRect: CGRect?
    @State private var dragStart: CGPoint?
    @State private var snappedPreview: ContrastSnapPreview?
    @State private var lastLiveSnapTime: TimeInterval = 0

    var body: some View {
        GeometryReader { geo in
            let viewSize = geo.size

            ZStack {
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
                                    width: max(24, abs(p1.x - p0.x)),
                                    height: max(24, abs(p1.y - p0.y))
                                )
                                boxRect = rect
                                let now = Date.timeIntervalSinceReferenceDate
                                if now - lastLiveSnapTime >= 0.09 {
                                    lastLiveSnapTime = now
                                    snappedPreview = manager.snapHeadByContrast(screenRect: rect, viewSize: viewSize)
                                }
                            }
                            .onEnded { _ in
                                dragStart = nil
                                if let rect = boxRect {
                                    snappedPreview = manager.snapHeadByContrast(screenRect: rect, viewSize: viewSize)
                                }
                            }
                    )

                // Loose subtle drag guide (fades once contrast quad locks!)
                if let rect = boxRect {
                    Rectangle()
                        .stroke(
                            snappedPreview != nil ? Color.white.opacity(0.28) : Color.cyan.opacity(0.85),
                            style: StrokeStyle(lineWidth: 1.4, dash: [6, 5])
                        )
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                        .allowsHitTesting(false)
                }

                // Exact perspective-rotated pixel-contrast quad hugging the vacuum head!
                if let snap = snappedPreview, snap.screenQuadNormalized.count == 4 {
                    OrientedQuadOverlay(normalizedCorners: snap.screenQuadNormalized, viewSize: viewSize, color: .mint)
                        .allowsHitTesting(false)

                    let avgX = snap.screenQuadNormalized.map(\.x).reduce(0, +) / 4.0 * viewSize.width
                    let minY = (snap.screenQuadNormalized.map(\.y).min() ?? 0.5) * viewSize.height
                    let deg = Int(round((snap.yawRadians * 180.0 / .pi).truncatingRemainder(dividingBy: 180)))
                    Text(String(format: "%.0f×%.0f cm · %d° · %d%% lock", snap.widthMeters * 100, snap.depthMeters * 100, deg, Int(round(snap.confidence * 100))))
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(.black)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(Color.mint, in: Capsule())
                        .position(x: max(90, min(viewSize.width - 90, avgX)), y: max(56, minY - 22))
                        .allowsHitTesting(false)
                } else if let rect = boxRect {
                    Text("No contrast lock — adjust slider or aim tighter")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Color.orange.opacity(0.85), in: Capsule())
                        .position(x: max(120, min(viewSize.width - 120, rect.midX)), y: max(56, rect.minY - 20))
                        .allowsHitTesting(false)
                }

                // Floating top & bottom instructions
                VStack(spacing: 0) {
                    HStack {
                        Button {
                            manager.reopenFloorAlignment()
                        } label: {
                            Label("Align", systemImage: "chevron.left")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                        Spacer()
                        Text("Step 3 of 4 · Lock Head Contrast")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)

                    if boxRect == nil {
                        Text("Draw a loose box around your vacuum head.\nIt auto-snaps to the rotated shape by pixel contrast.")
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
                        HStack(spacing: 10) {
                            Text("Contrast")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.85))
                            Slider(value: $manager.contrastSensitivity, in: 0.1...0.95)
                                .tint(.mint)
                                .onChange(of: manager.contrastSensitivity) { _, _ in
                                    if let rect = boxRect {
                                        snappedPreview = manager.snapHeadByContrast(screenRect: rect, viewSize: viewSize)
                                    }
                                }
                            if boxRect != nil {
                                Button("Re-snap") {
                                    if let rect = boxRect {
                                        snappedPreview = manager.snapHeadByContrast(screenRect: rect, viewSize: viewSize)
                                    }
                                }
                                .font(.caption2.weight(.bold))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                                .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))
                                .foregroundStyle(.mint)
                            }
                        }

                        Toggle("Cut out tables & chairs too", isOn: $manager.excludeTablesAndChairs)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .tint(.blue)

                        Picker("Overlay", selection: $manager.theme) {
                            ForEach(CoverageTheme.allCases) { t in
                                Text(t.displayName).tag(t)
                            }
                        }
                        .pickerStyle(.segmented)

                        HStack(spacing: 10) {
                            Button {
                                boxRect = nil
                                snappedPreview = nil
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
                                    manager.confirmSnappedHeadAndStart(preview: snappedPreview, screenRect: rect, viewSize: viewSize)
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "viewfinder")
                                    Text(snappedPreview != nil ? "Lock Shape & Vacuum" : "Start Tracking")
                                        .fontWeight(.bold)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                                .background(
                                    snappedPreview != nil ? Color.mint : (boxRect != nil ? Color.blue : Color.blue.opacity(0.45)),
                                    in: RoundedRectangle(cornerRadius: 14)
                                )
                                .foregroundStyle(snappedPreview != nil ? .black : .white)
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

/// Sleek perspective-exact 4-corner rotated rectangle overlay with glowing corner dots & subtle fill.
struct OrientedQuadOverlay: View {
    let normalizedCorners: [CGPoint]
    let viewSize: CGSize
    let color: Color

    var body: some View {
        let pts = normalizedCorners.map { CGPoint(x: $0.x * viewSize.width, y: $0.y * viewSize.height) }
        Canvas { ctx, _ in
            guard pts.count == 4 else { return }
            var quad = Path()
            quad.move(to: pts[0])
            quad.addLine(to: pts[1])
            quad.addLine(to: pts[2])
            quad.addLine(to: pts[3])
            quad.closeSubpath()

            ctx.fill(quad, with: .color(color.opacity(0.14)))
            ctx.stroke(quad, with: .color(color), style: StrokeStyle(lineWidth: 2.5, lineJoin: .round))

            // Corner ticks
            for p in pts {
                let dot = Path(ellipseIn: CGRect(x: p.x - 4.5, y: p.y - 4.5, width: 9, height: 9))
                ctx.fill(dot, with: .color(color))
                ctx.stroke(dot, with: .color(.black.opacity(0.45)), lineWidth: 1)
            }

            // Thin centerline indicating the wide nozzle axis (rotation reference)
            let midL = CGPoint(x: (pts[0].x + pts[3].x) * 0.5, y: (pts[0].y + pts[3].y) * 0.5)
            let midR = CGPoint(x: (pts[1].x + pts[2].x) * 0.5, y: (pts[1].y + pts[2].y) * 0.5)
            var axis = Path()
            axis.move(to: midL)
            axis.addLine(to: midR)
            ctx.stroke(axis, with: .color(.white.opacity(0.75)), style: StrokeStyle(lineWidth: 1.5, dash: [4, 4]))
        }
    }
}

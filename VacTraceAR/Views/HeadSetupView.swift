import SwiftUI
import PhotosUI

struct HeadSetupView: View {
    @ObservedObject var manager: ARSessionManager
    @State private var selectedItem: PhotosPickerItem?
    @State private var showCamera = false

    var body: some View {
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
                Text("Step 2 of 3 · Vacuum Head")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.ultraThinMaterial, in: Capsule())
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)

            Spacer(minLength: 12)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    // Live Footprint & Photo Preview Card
                    HStack(spacing: 14) {
                        FootprintPreviewCard(footprint: manager.footprint)
                            .frame(width: 140, height: 112)

                        VStack(alignment: .leading, spacing: 8) {
                            if let cutout = manager.headCutoutImage {
                                HStack(spacing: 8) {
                                    Image(uiImage: cutout)
                                        .resizable()
                                        .scaledToFit()
                                        .frame(width: 44, height: 44)
                                        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text("Photo Loaded")
                                            .font(.caption.weight(.bold))
                                            .foregroundStyle(.green)
                                        Text("Color + shape ready")
                                            .font(.caption2)
                                            .foregroundStyle(.white.opacity(0.7))
                                    }
                                }
                            } else {
                                Text("Add your vacuum head photo")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                            }

                            HStack(spacing: 8) {
                                PhotosPicker(selection: $selectedItem, matching: .images) {
                                    Label("Library", systemImage: "photo.fill")
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 8)
                                        .background(Color.blue, in: RoundedRectangle(cornerRadius: 10))
                                        .foregroundStyle(.white)
                                }
                                Button {
                                    showCamera = true
                                } label: {
                                    Label("Snap", systemImage: "camera.fill")
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 8)
                                        .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 10))
                                        .foregroundStyle(.white)
                                }
                            }

                            if manager.isProcessingPhoto {
                                HStack(spacing: 6) {
                                    ProgressView().scaleEffect(0.7)
                                    Text("Isolating silhouette…")
                                        .font(.caption2)
                                        .foregroundStyle(.white.opacity(0.75))
                                }
                            }
                        }
                    }

                    if let warning = manager.photoWarning {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "info.circle.fill")
                                .foregroundStyle(.yellow)
                            Text(warning)
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.9))
                        }
                        .padding(10)
                        .background(Color.yellow.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
                    }

                    // Quick Presets
                    VStack(alignment: .leading, spacing: 6) {
                        Text("HEAD PRESETS")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white.opacity(0.6))
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(HeadPreset.all) { preset in
                                    Button {
                                        manager.applyPreset(preset)
                                    } label: {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(preset.name)
                                                .font(.caption.weight(.semibold))
                                            Text("\(Int(preset.widthCm))×\(String(format: "%.0f", preset.depthCm)) cm")
                                                .font(.caption2)
                                                .opacity(0.75)
                                        }
                                        .padding(.horizontal, 11)
                                        .padding(.vertical, 8)
                                        .background(
                                            manager.footprint.name == preset.name
                                                ? Color.blue.opacity(0.85)
                                                : Color.white.opacity(0.12),
                                            in: RoundedRectangle(cornerRadius: 12)
                                        )
                                        .foregroundStyle(.white)
                                    }
                                }
                            }
                        }
                    }

                    // Footprint Shape Picker
                    VStack(alignment: .leading, spacing: 6) {
                        Text("FOOTPRINT SHAPE")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white.opacity(0.6))
                        Picker("Shape", selection: Binding(
                            get: { manager.footprint.shapeKind },
                            set: { kind in
                                var fp = manager.footprint
                                fp.shapeKind = kind
                                manager.updateFootprint(fp)
                            }
                        )) {
                            ForEach(HeadShapeKind.allCases) { kind in
                                Text(kind.displayName).tag(kind)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    // Physical dimensions sliders
                    VStack(spacing: 10) {
                        DimensionSlider(
                            title: "Head Width",
                            valueCm: Binding(
                                get: { manager.footprint.widthMeters * 100 },
                                set: { v in
                                    var fp = manager.footprint
                                    fp.widthMeters = v / 100
                                    manager.updateFootprint(fp)
                                }
                            ),
                            range: 4...45,
                            step: 0.5,
                            tint: .cyan
                        )
                        DimensionSlider(
                            title: "Head Depth (front-to-back)",
                            valueCm: Binding(
                                get: { manager.footprint.depthMeters * 100 },
                                set: { v in
                                    var fp = manager.footprint
                                    fp.depthMeters = v / 100
                                    manager.updateFootprint(fp)
                                }
                            ),
                            range: 3...25,
                            step: 0.5,
                            tint: .blue
                        )
                        VStack(spacing: 2) {
                            HStack {
                                Text("Active Suction Edge")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.white.opacity(0.85))
                                Spacer()
                                Text("\(Int(round(manager.footprint.suctionWidthRatio * 100)))% · \(String(format: "%.1f cm", manager.footprint.effectiveWidthMeters * 100))")
                                    .font(.caption.weight(.bold).monospacedDigit())
                                    .foregroundStyle(.green)
                            }
                            Slider(
                                value: Binding(
                                    get: { manager.footprint.suctionWidthRatio },
                                    set: { v in
                                        var fp = manager.footprint
                                        fp.suctionWidthRatio = v
                                        manager.updateFootprint(fp)
                                    }
                                ),
                                in: 0.65...1.0,
                                step: 0.01
                            )
                            .tint(.green)
                        }
                    }

                    // Tracking Mode & Theme
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("TRACKING MODE")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white.opacity(0.6))
                            Picker("Tracking", selection: $manager.trackingMode) {
                                ForEach(TrackingMode.allCases) { mode in
                                    Text(mode.shortName).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("FLOOR COLOR MODE")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white.opacity(0.6))
                        Picker("Theme", selection: $manager.theme) {
                            ForEach(CoverageTheme.allCases) { t in
                                Text(t.displayName).tag(t)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    Button {
                        manager.startVacuuming()
                    } label: {
                        HStack {
                            Image(systemName: "play.fill")
                            Text("Start Vacuuming")
                                .fontWeight(.bold)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 15)
                        .background(
                            LinearGradient(colors: [.blue, .mint], startPoint: .leading, endPoint: .trailing),
                            in: RoundedRectangle(cornerRadius: 16)
                        )
                        .foregroundStyle(.white)
                    }
                    .padding(.top, 4)
                }
                .padding(18)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24))
                .padding(.horizontal, 14)
                .padding(.bottom, 16)
            }
            .frame(maxHeight: 540)
        }
        .onChange(of: selectedItem) { _, newItem in
            guard let newItem else { return }
            Task {
                if let data = try? await newItem.loadTransferable(type: Data.self) {
                    manager.processHeadPhoto(data: data)
                }
            }
        }
        .sheet(isPresented: $showCamera) {
            CameraCaptureSheet { image in
                if let data = image.jpegData(compressionQuality: 0.9) {
                    manager.processHeadPhoto(data: data)
                }
            }
        }
    }
}

private struct DimensionSlider: View {
    let title: String
    @Binding var valueCm: Float
    let range: ClosedRange<Float>
    let step: Float
    let tint: Color

    var body: some View {
        VStack(spacing: 2) {
            HStack {
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.85))
                Spacer()
                Text(String(format: "%.1f cm", valueCm))
                    .font(.caption.weight(.bold).monospacedDigit())
                    .foregroundStyle(tint)
            }
            Slider(value: $valueCm, in: range, step: step)
                .tint(tint)
        }
    }
}

/// Top-down scaled preview showing outer nozzle shell (white outline) + active suction strip (green).
private struct FootprintPreviewCard: View {
    let footprint: HeadFootprint

    var body: some View {
        GeometryReader { geo in
            let pad: CGFloat = 14
            let availW = geo.size.width - pad * 2
            let availH = geo.size.height - pad * 2
            let maxSpan = max(footprint.widthMeters, footprint.depthMeters, 0.12)
            let scale = min(availW, availH) / CGFloat(maxSpan)
            let cx = geo.size.width * 0.5
            let cy = geo.size.height * 0.5

            ZStack {
                RoundedRectangle(cornerRadius: 14)
                    .fill(Color.black.opacity(0.45))
                Canvas { ctx, _ in
                    // Outer shell
                    let shellPath = makePath(footprint.shellPolygon, cx: cx, cy: cy, scale: scale)
                    ctx.fill(shellPath, with: .color(.white.opacity(0.16)))
                    ctx.stroke(shellPath, with: .color(.white.opacity(0.85)), lineWidth: 1.5)

                    // Active suction strip
                    let effPath = makePath(footprint.effectivePolygon, cx: cx, cy: cy, scale: scale)
                    ctx.fill(effPath, with: .color(.green.opacity(0.55)))
                    ctx.stroke(effPath, with: .color(.mint), lineWidth: 1.5)

                    // Forward arrow
                    var arrow = Path()
                    let yTip = cy - CGFloat(footprint.depthMeters * 0.5) * scale - 10
                    arrow.move(to: CGPoint(x: cx, y: yTip))
                    arrow.addLine(to: CGPoint(x: cx - 5, y: yTip + 7))
                    arrow.addLine(to: CGPoint(x: cx + 5, y: yTip + 7))
                    arrow.closeSubpath()
                    ctx.fill(arrow, with: .color(.cyan))
                }
                VStack {
                    Spacer()
                    Text("\(String(format: "%.0f×%.1f cm", footprint.widthMeters * 100, footprint.depthMeters * 100))")
                        .font(.system(size: 10, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.bottom, 5)
                }
            }
        }
    }

    private func makePath(_ poly: [FloorPoint], cx: CGFloat, cy: CGFloat, scale: CGFloat) -> Path {
        var path = Path()
        guard let first = poly.first else { return path }
        path.move(to: CGPoint(x: cx + CGFloat(first.x) * scale, y: cy + CGFloat(first.z) * scale))
        for p in poly.dropFirst() {
            path.addLine(to: CGPoint(x: cx + CGFloat(p.x) * scale, y: cy + CGFloat(p.z) * scale))
        }
        path.closeSubpath()
        return path
    }
}

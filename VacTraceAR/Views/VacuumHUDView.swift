import SwiftUI

struct VacuumHUDView: View {
    @ObservedObject var manager: ARSessionManager
    @State private var showExpandedMap = false
    @State private var showControls = false

    private var timerText: String {
        let s = Int(manager.stats.elapsedSeconds)
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                // Live Vision tracking box overlay so you always see what's locked!
                if manager.trackingMode == .boxTrack,
                   let normRect = manager.trackedScreenRect,
                   !manager.isPaused {
                    let r = CGRect(
                        x: normRect.minX * geo.size.width,
                        y: normRect.minY * geo.size.height,
                        width: normRect.width * geo.size.width,
                        height: normRect.height * geo.size.height
                    )
                    Rectangle()
                        .stroke(Color.mint.opacity(0.95), lineWidth: 2.5)
                        .frame(width: max(18, r.width), height: max(18, r.height))
                        .position(x: r.midX, y: r.midY)
                        .allowsHitTesting(false)
                }

                // Aim reticle crosshair when in Aim mode
                if manager.trackingMode == .aimReticle && !manager.isPaused {
                    VStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.system(size: 28, weight: .light))
                            .foregroundStyle(.white.opacity(0.9))
                            .shadow(color: .black.opacity(0.7), radius: 3)
                        Text("AIM AT VACUUM HEAD")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.45), in: Capsule())
                    }
                    .allowsHitTesting(false)
                }

                VStack(spacing: 0) {
                    // Top HUD row
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(alignment: .firstTextBaseline, spacing: 2) {
                                Text(String(format: "%.1f", manager.stats.coveragePercent))
                                    .font(.system(size: 38, weight: .heavy, design: .rounded).monospacedDigit())
                                    .foregroundStyle(.white)
                                    .contentTransition(.numericText())
                                Text("%")
                                    .font(.title3.weight(.bold))
                                    .foregroundStyle(.mint)
                            }
                            Text(String(format: "%.2f / %.2f m² · %@", manager.stats.coveredAreaM2, manager.stats.totalFloorAreaM2, timerText))
                                .font(.caption2.weight(.semibold).monospacedDigit())
                                .foregroundStyle(.white.opacity(0.82))

                            HStack(spacing: 5) {
                                Circle()
                                    .fill(statusDotColor)
                                    .frame(width: 7, height: 7)
                                Text(manager.isPaused ? "Paused" : manager.diagnostics.statusText)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                            }
                            .padding(.top, 2)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))

                        Spacer()

                        // Live overhead minimap (shows crisp floor plan + bed cutout!)
                        Button {
                            showExpandedMap = true
                        } label: {
                            MinimapView(
                                image: manager.minimapImage,
                                grid: manager.coverageGrid,
                                headPose: manager.currentHeadPose,
                                footprint: manager.footprint
                            )
                            .frame(width: 96, height: 96)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 10)

                    Spacer()

                    if showControls || manager.trackingMode == .manualTest {
                        AngleAndTestDrawer(manager: manager)
                            .padding(.horizontal, 14)
                            .padding(.bottom, 8)
                    }

                    // Bottom action bar
                    VStack(spacing: 10) {
                        Picker("Mode", selection: $manager.trackingMode) {
                            ForEach(TrackingMode.allCases) { mode in
                                Text(mode.shortName).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)

                        HStack(spacing: 8) {
                            Button {
                                manager.togglePause()
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: manager.isPaused ? "play.fill" : "pause.fill")
                                    Text(manager.isPaused ? "Resume" : "Pause")
                                        .font(.subheadline.weight(.semibold))
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(manager.isPaused ? Color.orange : Color.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 14))
                                .foregroundStyle(.white)
                            }

                            Button {
                                manager.reopenDrawBox()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "rectangle.dashed")
                                    Text("Rebox")
                                        .font(.caption.weight(.bold))
                                }
                                .padding(.horizontal, 12)
                                .frame(height: 46)
                                .background(Color.blue.opacity(0.75), in: RoundedRectangle(cornerRadius: 14))
                                .foregroundStyle(.white)
                            }

                            Button {
                                withAnimation(.spring(duration: 0.25)) {
                                    showControls.toggle()
                                }
                            } label: {
                                Image(systemName: "rotate.right.fill")
                                    .font(.body.weight(.semibold))
                                    .frame(width: 44, height: 46)
                                    .background(showControls ? Color.blue : Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 14))
                                    .foregroundStyle(.white)
                            }

                            Menu {
                                Picker("Overlay Color", selection: $manager.theme) {
                                    ForEach(CoverageTheme.allCases) { t in
                                        Text(t.displayName).tag(t)
                                    }
                                }
                                Toggle("Show 50 cm Grid", isOn: $manager.showSubtleGrid)
                                Toggle("Cut out tables & chairs", isOn: $manager.excludeTablesAndChairs)
                                Divider()
                                Button {
                                    manager.runEdgeCaseDemo()
                                } label: {
                                    Label("Demo: Straight / 90° / 45°", systemImage: "sparkles")
                                }
                                Button(role: .destructive) {
                                    manager.resetCoverageOnly()
                                } label: {
                                    Label("Clear Painted Floor", systemImage: "arrow.counterclockwise")
                                }
                                Button(role: .destructive) {
                                    manager.rescanRoom()
                                } label: {
                                    Label("Scan New Room", systemImage: "camera.viewfinder")
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle.fill")
                                    .font(.title3)
                                    .frame(width: 44, height: 46)
                                    .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 14))
                                    .foregroundStyle(.white)
                            }

                            Button {
                                manager.finishVacuuming()
                            } label: {
                                Image(systemName: "checkmark")
                                    .font(.body.weight(.bold))
                                    .frame(width: 44, height: 46)
                                    .background(Color.green, in: RoundedRectangle(cornerRadius: 14))
                                    .foregroundStyle(.black)
                            }
                        }
                    }
                    .padding(12)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22))
                    .padding(.horizontal, 14)
                    .padding(.bottom, 18)
                }
            }
            .onAppear {
                manager.updateViewportSize(geo.size)
            }
            .onChange(of: geo.size) { _, newSize in
                manager.updateViewportSize(newSize)
            }
        }
        .sheet(isPresented: $showExpandedMap) {
            NavigationStack {
                VStack(spacing: 16) {
                    MinimapView(
                        image: manager.minimapImage,
                        grid: manager.coverageGrid,
                        headPose: manager.currentHeadPose,
                        footprint: manager.footprint
                    )
                    .aspectRatio(1, contentMode: .fit)
                    .padding()

                    HStack(spacing: 24) {
                        StatBadge(title: "Cleaned", value: String(format: "%.1f%%", manager.stats.coveragePercent), color: .mint)
                        StatBadge(title: "2+ Passes", value: String(format: "%.0f%%", manager.stats.multiPassFraction * 100), color: .yellow)
                        StatBadge(title: "Head", value: "\(Int(round(manager.footprint.widthMeters * 100)))×\(Int(round(manager.footprint.depthMeters * 100)))cm", color: .cyan)
                    }
                    Spacer()
                }
                .padding()
                .background(Color(red: 0.04, green: 0.07, blue: 0.13))
                .navigationTitle("Live Floor Plan")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { showExpandedMap = false }
                    }
                }
            }
        }
    }

    private var statusDotColor: Color {
        if manager.isPaused { return .orange }
        if manager.diagnostics.isLifted { return .yellow }
        return manager.diagnostics.isLocked ? .green : .red
    }
}

private struct AngleAndTestDrawer: View {
    @ObservedObject var manager: ARSessionManager

    var body: some View {
        VStack(spacing: 10) {
            if manager.trackingMode == .aimReticle {
                Picker("Yaw Mode", selection: $manager.yawControlMode) {
                    ForEach(YawControlMode.allCases) { m in
                        Text(m.displayName).tag(m)
                    }
                }
                .pickerStyle(.segmented)
            }

            if manager.trackingMode == .wandMount {
                VStack(spacing: 2) {
                    HStack {
                        Text("Swivel Neck Response")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.8))
                        Spacer()
                        Text(manager.swivelResponsiveness > 0.7 ? "Free Swivel" : (manager.swivelResponsiveness < 0.2 ? "Rigid" : "Balanced"))
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.cyan)
                    }
                    Slider(value: $manager.swivelResponsiveness, in: 0...1)
                        .tint(.cyan)
                }
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Head Angle: \(Int(round(manager.manualYawDegrees)))°")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white)
                    Slider(value: $manager.manualYawDegrees, in: -180...180, step: 1)
                        .tint(.mint)
                        .onChange(of: manager.manualYawDegrees) { _, _ in
                            manager.yawControlMode = .manualOffset
                            if manager.trackingMode == .manualTest {
                                manager.nudgeManualHead(dx: 0, dz: 0)
                            }
                        }
                }

                Button {
                    manager.snapYaw90()
                } label: {
                    Text("+90°")
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(Color.blue.opacity(0.85), in: RoundedRectangle(cornerRadius: 10))
                        .foregroundStyle(.white)
                }
            }

            if manager.trackingMode == .manualTest {
                HStack(spacing: 8) {
                    MoveBtn(icon: "arrow.left") { manager.nudgeManualHead(dx: -0.18, dz: 0) }
                    MoveBtn(icon: "arrow.up") { manager.nudgeManualHead(dx: 0, dz: -0.18) }
                    MoveBtn(icon: "arrow.down") { manager.nudgeManualHead(dx: 0, dz: 0.18) }
                    MoveBtn(icon: "arrow.right") { manager.nudgeManualHead(dx: 0.18, dz: 0) }
                    MoveBtn(icon: "arrow.up.right") { manager.nudgeManualHead(dx: 0.14, dz: -0.14) }
                    Spacer()
                    Button {
                        manager.runEdgeCaseDemo()
                    } label: {
                        Text("Demo 3")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 9)
                            .background(Color.mint.opacity(0.85), in: RoundedRectangle(cornerRadius: 10))
                            .foregroundStyle(.black)
                    }
                }
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
    }
}

private struct MoveBtn: View {
    let icon: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.caption.weight(.bold))
                .frame(width: 34, height: 34)
                .background(Color.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
                .foregroundStyle(.white)
        }
    }
}

struct StatBadge: View {
    let title: String
    let value: String
    let color: Color
    var body: some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.headline.weight(.bold).monospacedDigit())
                .foregroundStyle(color)
            Text(title)
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.65))
        }
    }
}

import SwiftUI

struct SummaryView: View {
    @ObservedObject var manager: ARSessionManager
    @State private var exportedImage: UIImage?
    @State private var savedToast = false

    private var timerText: String {
        let s = Int(manager.stats.elapsedSeconds)
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    var body: some View {
        ZStack {
            Color(red: 0.03, green: 0.05, blue: 0.11).opacity(0.92).ignoresSafeArea()

            VStack(spacing: 18) {
                VStack(spacing: 4) {
                    Text("Session Complete")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.white)
                    Text(String(format: "%.1f%% of scanned floor cleaned", manager.stats.coveragePercent))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.mint)
                }

                if let card = exportedImage {
                    Image(uiImage: card)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 20))
                        .shadow(color: .black.opacity(0.45), radius: 18, y: 10)
                        .frame(maxHeight: 420)
                } else {
                    MinimapView(
                        image: manager.minimapImage,
                        grid: manager.coverageGrid,
                        headPose: nil,
                        footprint: manager.footprint
                    )
                    .frame(height: 280)
                }

                HStack(spacing: 24) {
                    StatBadge(title: "Area", value: String(format: "%.2f m²", manager.stats.coveredAreaM2), color: .cyan)
                    StatBadge(title: "2+ Passes", value: String(format: "%.0f%%", manager.stats.multiPassFraction * 100), color: .yellow)
                    StatBadge(title: "Time", value: timerText, color: .white)
                }

                if savedToast {
                    Text("Saved to Photos!")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.green)
                }

                HStack(spacing: 12) {
                    if let card = exportedImage {
                        ShareLink(
                            item: Image(uiImage: card),
                            preview: SharePreview("VacTrace AR Floor Map", image: Image(uiImage: card))
                        ) {
                            Label("Share Map", systemImage: "square.and.arrow.up")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 13)
                                .background(Color.blue, in: RoundedRectangle(cornerRadius: 14))
                                .foregroundStyle(.white)
                        }

                        Button {
                            UIImageWriteToSavedPhotosAlbum(card, nil, nil, nil)
                            savedToast = true
                        } label: {
                            Label("Save", systemImage: "arrow.down.to.line")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 18)
                                .padding(.vertical, 13)
                                .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 14))
                                .foregroundStyle(.white)
                        }
                    }
                }

                HStack(spacing: 12) {
                    Button {
                        manager.resumeVacuuming()
                    } label: {
                        Text("Keep Vacuuming")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(Color.mint.opacity(0.85), in: RoundedRectangle(cornerRadius: 14))
                            .foregroundStyle(.black)
                    }
                    Button {
                        manager.rescanRoom()
                    } label: {
                        Text("New Room")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(Color.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 14))
                            .foregroundStyle(.white)
                    }
                }
            }
            .padding(20)
        }
        .onAppear {
            if let grid = manager.coverageGrid {
                exportedImage = CoverageExporter.renderSummaryCard(
                    grid: grid,
                    theme: manager.theme,
                    stats: manager.stats,
                    footprint: manager.footprint
                )
            }
        }
    }
}

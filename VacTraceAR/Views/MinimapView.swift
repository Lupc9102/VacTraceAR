import SwiftUI

struct MinimapView: View {
    let image: UIImage?
    let grid: CoverageGrid?
    let headPose: HeadPose2D?
    let footprint: HeadFootprint

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14)
                .fill(Color.black.opacity(0.60))
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(Color.white.opacity(0.22), lineWidth: 1)
                )

            if let image, let grid {
                GeometryReader { geo in
                    let inset: CGFloat = 6
                    let boxW = geo.size.width - inset * 2
                    let boxH = geo.size.height - inset * 2
                    let imgAspect = CGFloat(image.size.width) / max(1, CGFloat(image.size.height))
                    let drawW = (boxW / boxH > imgAspect) ? boxH * imgAspect : boxW
                    let drawH = (boxW / boxH > imgAspect) ? boxH : boxW / imgAspect
                    let ox = (geo.size.width - drawW) * 0.5
                    let oy = (geo.size.height - drawH) * 0.5

                    ZStack {
                        Image(uiImage: image)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: drawW, height: drawH)
                            .position(x: geo.size.width * 0.5, y: geo.size.height * 0.5)

                        if let pose = headPose {
                            let scaleX = drawW / CGFloat(max(0.01, grid.worldBounds.widthMeters))
                            let scaleZ = drawH / CGFloat(max(0.01, grid.worldBounds.depthMeters))
                            let poly = pose.worldPolygon(for: footprint)
                            Path { path in
                                guard let first = poly.first else { return }
                                let fn = grid.worldToNormalized(first)
                                path.move(to: CGPoint(x: ox + CGFloat(fn.u) * drawW, y: oy + CGFloat(fn.v) * drawH))
                                for pt in poly.dropFirst() {
                                    let uv = grid.worldToNormalized(pt)
                                    path.addLine(to: CGPoint(x: ox + CGFloat(uv.u) * drawW, y: oy + CGFloat(uv.v) * drawH))
                                }
                                path.closeSubpath()
                            }
                            .fill(Color.white.opacity(0.9))
                            .overlay(
                                Path { path in
                                    guard let first = poly.first else { return }
                                    let fn = grid.worldToNormalized(first)
                                    path.move(to: CGPoint(x: ox + CGFloat(fn.u) * drawW, y: oy + CGFloat(fn.v) * drawH))
                                    for pt in poly.dropFirst() {
                                        let uv = grid.worldToNormalized(pt)
                                        path.addLine(to: CGPoint(x: ox + CGFloat(uv.u) * drawW, y: oy + CGFloat(uv.v) * drawH))
                                    }
                                    path.closeSubpath()
                                }
                                .stroke(Color.black.opacity(0.7), lineWidth: max(0.8, min(scaleX, scaleZ) * 0.008))
                            )
                        }
                    }
                }
            } else {
                Image(systemName: "map")
                    .foregroundStyle(.white.opacity(0.45))
            }
        }
    }
}

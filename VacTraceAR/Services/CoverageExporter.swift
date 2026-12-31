import Foundation
import UIKit

public enum CoverageExporter {
    /// Renders a high-contrast shareable PNG summary card containing the top-down floor coverage map,
    /// room stats, vacuum head size, and color legend.
    @MainActor
    public static func renderSummaryCard(
        grid: CoverageGrid,
        theme: CoverageTheme,
        stats: VacuumStats,
        footprint: HeadFootprint
    ) -> UIImage? {
        let size = CGSize(width: 1080, height: 1350)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)

        let mapCG = grid.makeCGImage(theme: theme, showSubtleGrid: true)

        return renderer.image { ctx in
            let cg = ctx.cgContext
            // Deep slate background
            let colors = [
                UIColor(red: 0.04, green: 0.07, blue: 0.13, alpha: 1.0).cgColor,
                UIColor(red: 0.02, green: 0.04, blue: 0.08, alpha: 1.0).cgColor
            ]
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors as CFArray,
                locations: [0, 1]
            ) {
                cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            }

            // Header
            let titleAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 48, weight: .bold),
                .foregroundColor: UIColor.white
            ]
            "VacTrace AR".draw(at: CGPoint(x: 72, y: 64), withAttributes: titleAttrs)

            let dateFmt = DateFormatter()
            dateFmt.dateStyle = .medium
            dateFmt.timeStyle = .short
            let subAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 24, weight: .medium),
                .foregroundColor: UIColor(white: 0.65, alpha: 1.0)
            ]
            "Floor coverage · \(dateFmt.string(from: Date()))".draw(at: CGPoint(x: 72, y: 126), withAttributes: subAttrs)

            // Big coverage percent badge
            let pctText = String(format: "%.1f%%", stats.coveragePercent)
            let pctAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedDigitSystemFont(ofSize: 72, weight: .heavy),
                .foregroundColor: UIColor(red: 0.18, green: 0.90, blue: 0.56, alpha: 1.0)
            ]
            let pctSize = pctText.size(withAttributes: pctAttrs)
            pctText.draw(at: CGPoint(x: size.width - 72 - pctSize.width, y: 62), withAttributes: pctAttrs)

            // Map card container
            let cardRect = CGRect(x: 64, y: 204, width: size.width - 128, height: 820)
            let cardPath = UIBezierPath(roundedRect: cardRect, cornerRadius: 36)
            UIColor(red: 0.08, green: 0.12, blue: 0.20, alpha: 0.95).setFill()
            cardPath.fill()
            UIColor(red: 0.28, green: 0.55, blue: 0.95, alpha: 0.35).setStroke()
            cardPath.lineWidth = 2
            cardPath.stroke()

            if let mapCG {
                let inset = cardRect.insetBy(dx: 40, dy: 40)
                let mapAspect = CGFloat(mapCG.width) / max(1, CGFloat(mapCG.height))
                var drawRect = inset
                if inset.width / inset.height > mapAspect {
                    let w = inset.height * mapAspect
                    drawRect = CGRect(x: inset.midX - w * 0.5, y: inset.minY, width: w, height: inset.height)
                } else {
                    let h = inset.width / mapAspect
                    drawRect = CGRect(x: inset.minX, y: inset.midY - h * 0.5, width: inset.width, height: h)
                }
                cg.saveGState()
                cg.interpolationQuality = .none
                UIImage(cgImage: mapCG).draw(in: drawRect)
                cg.restoreGState()
            }

            // Legend row
            let legendY: CGFloat = 1054
            drawSwatch(at: CGPoint(x: 72, y: legendY), color: UIColor(red: 0.13, green: 0.50, blue: 1.0, alpha: 0.85), label: "Missed")
            drawSwatch(at: CGPoint(x: 240, y: legendY), color: UIColor(red: 0.11, green: 0.80, blue: 0.48, alpha: 0.90), label: "Cleaned (1 pass)")
            drawSwatch(at: CGPoint(x: 520, y: legendY), color: UIColor(red: 0.08, green: 0.92, blue: 0.66, alpha: 1.0), label: "Deep cleaned (2+ passes)")

            // Bottom stat grid
            let statY: CGFloat = 1126
            let minutes = Int(stats.elapsedSeconds) / 60
            let seconds = Int(stats.elapsedSeconds) % 60
            let headDesc = String(format: "%.0f × %.0f cm", footprint.widthMeters * 100, footprint.depthMeters * 100)

            let items: [(String, String)] = [
                ("AREA CLEANED", String(format: "%.2f / %.2f m²", stats.coveredAreaM2, stats.totalFloorAreaM2)),
                ("2+ PASSES", String(format: "%.0f%%", stats.multiPassFraction * 100)),
                ("TIME", String(format: "%d:%02d", minutes, seconds)),
                ("HEAD SIZE", headDesc)
            ]
            let colW = (size.width - 144) / 2
            for (i, item) in items.enumerated() {
                let col = i % 2
                let row = i / 2
                let ox = 72 + CGFloat(col) * (colW + 16)
                let oy = statY + CGFloat(row) * 90
                let labelAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 18, weight: .semibold),
                    .foregroundColor: UIColor(white: 0.55, alpha: 1.0)
                ]
                let valAttrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedDigitSystemFont(ofSize: 34, weight: .bold),
                    .foregroundColor: UIColor.white
                ]
                item.0.draw(at: CGPoint(x: ox, y: oy), withAttributes: labelAttrs)
                item.1.draw(at: CGPoint(x: ox, y: oy + 24), withAttributes: valAttrs)
            }
        }
    }

    private static func drawSwatch(at point: CGPoint, color: UIColor, label: String) {
        let swatch = UIBezierPath(roundedRect: CGRect(x: point.x, y: point.y + 4, width: 22, height: 22), cornerRadius: 6)
        color.setFill()
        swatch.fill()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 22, weight: .medium),
            .foregroundColor: UIColor(white: 0.85, alpha: 1.0)
        ]
        label.draw(at: CGPoint(x: point.x + 32, y: point.y), withAttributes: attrs)
    }
}

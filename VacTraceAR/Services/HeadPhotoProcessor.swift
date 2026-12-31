import Foundation
import CoreGraphics
import CoreImage
@preconcurrency import Vision
import UIKit

/// Sendable output produced when analyzing a vacuum head photo on-device.
public struct ProcessedHeadPhoto: Sendable {
    public let cutoutPNGData: Data
    public let normalizedSilhouette: [FloorPoint]
    public let aspectWidthOverDepth: Float
    public let dominantColorRGB: [Float]
    public let usedVisionMask: Bool
    /// True when the cutout looks tall/square (common for 3/4 product photos with a swivel neck sticking up).
    public let likelyAngledPhoto: Bool
}

public enum HeadPhotoProcessor {
    /// Analyzes a user-supplied photo of a vacuum cleaner head:
    /// 1. Cuts out the background (Vision `VNGenerateForegroundInstanceMaskRequest` on iOS 17+, with uniform-background fallback).
    /// 2. Extracts the tight silhouette contour aligned so its widest axis runs along local `X`.
    /// 3. Computes dominant foreground RGB for LiDAR visual matching while vacuuming.
    public static func process(imageData: Data) async -> ProcessedHeadPhoto? {
        await Task.detached(priority: .userInitiated) {
            processSync(imageData: imageData)
        }.value
    }

    private static func processSync(imageData: Data) -> ProcessedHeadPhoto? {
        guard let originalImage = UIImage(data: imageData) else { return nil }
        guard let cgSource = normalizeOrientation(originalImage, maxDimension: 512) else { return nil }

        let width = cgSource.width
        let height = cgSource.height
        guard width > 8, height > 8 else { return nil }

        // Render RGB bytes for analysis & compositing.
        guard let rgbPixels = renderRGBA(cgSource) else { return nil }

        // 1. Try Vision foreground instance mask first (best for real handheld photos of a vacuum head on carpet/wood).
        var usedVision = false
        var alphaMask: [UInt8]
        if let visionMask = generateVisionMask(cgImage: cgSource, targetWidth: width, targetHeight: height) {
            alphaMask = visionMask
            usedVision = true
        } else {
            // 2. Fallback: corner-sampled background color keying (great for white/clean product photos like studio shots).
            alphaMask = generateColorKeyMask(rgba: rgbPixels, width: width, height: height)
        }

        let fgCount = alphaMask.reduce(0) { $0 + ($1 > 120 ? 1 : 0) }
        if fgCount < (width * height) / 100 {
            // Safety fallback if Vision returned an empty mask on Simulator or unusual background.
            alphaMask = generateColorKeyMask(rgba: rgbPixels, width: width, height: height)
            usedVision = false
        }

        // Compute tight bounding box of foreground pixels.
        var minX = width
        var maxX = 0
        var minY = height
        var maxY = 0
        var rSum: Double = 0
        var gSum: Double = 0
        var bSum: Double = 0
        var colorCount: Double = 0

        for y in 0..<height {
            let row = y * width
            for x in 0..<width {
                let a = alphaMask[row + x]
                if a > 120 {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }

                    let px = (row + x) * 4
                    rSum += Double(rgbPixels[px]) / 255.0
                    gSum += Double(rgbPixels[px + 1]) / 255.0
                    bSum += Double(rgbPixels[px + 2]) / 255.0
                    colorCount += 1
                }
            }
        }

        guard maxX > minX + 4, maxY > minY + 4, colorCount > 20 else { return nil }

        let domR = Float(rSum / colorCount)
        let domG = Float(gSum / colorCount)
        let domB = Float(bSum / colorCount)

        // Extract cutout PNG cropped tightly with small padding.
        let pad = 8
        let cropX0 = max(0, minX - pad)
        let cropY0 = max(0, minY - pad)
        let cropX1 = min(width - 1, maxX + pad)
        let cropY1 = min(height - 1, maxY + pad)
        let cropW = cropX1 - cropX0 + 1
        let cropH = cropY1 - cropY0 + 1

        var croppedRGBA = [UInt8](repeating: 0, count: cropW * cropH * 4)
        for cy in 0..<cropH {
            let sy = cropY0 + cy
            for cx in 0..<cropW {
                let sx = cropX0 + cx
                let srcIdx = sy * width + sx
                let a = alphaMask[srcIdx]
                let sPx = srcIdx * 4
                let dPx = (cy * cropW + cx) * 4
                // Premultiplied alpha
                let af = Float(a) / 255.0
                croppedRGBA[dPx] = UInt8(min(255, max(0, Float(rgbPixels[sPx]) * af)))
                croppedRGBA[dPx + 1] = UInt8(min(255, max(0, Float(rgbPixels[sPx + 1]) * af)))
                croppedRGBA[dPx + 2] = UInt8(min(255, max(0, Float(rgbPixels[sPx + 2]) * af)))
                croppedRGBA[dPx + 3] = a
            }
        }

        guard let cutoutCG = makeCGImage(rgba: croppedRGBA, width: cropW, height: cropH),
              let pngData = UIImage(cgImage: cutoutCG).pngData() else {
            return nil
        }

        // Extract outer contour points around the mask using angular ray-marching from centroid
        // (supports subtle notches/tapers while keeping vertex order guaranteed clean and non-self-intersecting!).
        let contour = extractRadialContour(mask: alphaMask, width: width, height: height, sampleCount: 36)
        let canonical = PolygonMath.canonicalizeSilhouette(contour, maxVertices: 32)
        let silhouette = canonical?.points ?? [
            FloorPoint(-0.5, -0.5),
            FloorPoint(0.5, -0.5),
            FloorPoint(0.5, 0.5),
            FloorPoint(-0.5, 0.5)
        ]
        let aspect = max(1.0, min(6.0, canonical?.aspectWidthOverDepth ?? (Float(cropW) / max(1, Float(cropH)))))
        // Studio 3/4 nozzle shots (with elbow sticking up) typically have aspect < 1.9; top-down flat heads are typically >= 2.2.
        let likelyAngled = aspect < 1.85

        return ProcessedHeadPhoto(
            cutoutPNGData: pngData,
            normalizedSilhouette: silhouette,
            aspectWidthOverDepth: aspect,
            dominantColorRGB: [domR, domG, domB],
            usedVisionMask: usedVision,
            likelyAngledPhoto: likelyAngled
        )
    }

    /// Generates an upright, downscaled `CGImage` in RGBA8888 orientation.
    private static func normalizeOrientation(_ image: UIImage, maxDimension: CGFloat) -> CGImage? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(1.0, maxDimension / max(size.width, size.height))
        let targetSize = CGSize(width: max(16, floor(size.width * scale)), height: max(16, floor(size.height * scale)))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let rendered = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        return rendered.cgImage
    }

    private static func renderRGBA(_ cgImage: CGImage) -> [UInt8]? {
        let w = cgImage.width
        let h = cgImage.height
        var buffer = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: &buffer,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        return buffer
    }

    private static func makeCGImage(rgba: [UInt8], width: Int, height: Int) -> CGImage? {
        let data = Data(rgba)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private static func generateVisionMask(cgImage: CGImage, targetWidth: Int, targetHeight: Int) -> [UInt8]? {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
            guard let observation = request.results?.first, !observation.allInstances.isEmpty else {
                return nil
            }
            let maskPixelBuffer = try observation.generateScaledMaskForImage(
                forInstances: observation.allInstances,
                from: handler
            )
            let ciMask = CIImage(cvPixelBuffer: maskPixelBuffer)
            let ciContext = CIContext(options: [.useSoftwareRenderer: false])
            var scaled = [UInt8](repeating: 0, count: targetWidth * targetHeight)
            let scaleX = CGFloat(targetWidth) / max(1, ciMask.extent.width)
            let scaleY = CGFloat(targetHeight) / max(1, ciMask.extent.height)
            let resized = ciMask.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
            ciContext.render(
                resized,
                toBitmap: &scaled,
                rowBytes: targetWidth,
                bounds: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight),
                format: .R8,
                colorSpace: CGColorSpaceCreateDeviceGray()
            )
            return scaled
        } catch {
            return nil
        }
    }

    /// Corner-sampled background chroma/luminance mask for clean product shots or Simulator fallback.
    private static func generateColorKeyMask(rgba: [UInt8], width: Int, height: Int) -> [UInt8] {
        // Sample average color from the 4 corners (5x5 patches).
        let patch = max(2, min(8, min(width, height) / 16))
        var rBg: Float = 0
        var gBg: Float = 0
        var bBg: Float = 0
        var n: Float = 0
        let corners = [
            (0, 0),
            (max(0, width - patch), 0),
            (0, max(0, height - patch)),
            (max(0, width - patch), max(0, height - patch))
        ]
        for (cx, cy) in corners {
            for y in cy..<min(height, cy + patch) {
                for x in cx..<min(width, cx + patch) {
                    let px = (y * width + x) * 4
                    if rgba[px + 3] < 32 { continue }
                    rBg += Float(rgba[px])
                    gBg += Float(rgba[px + 1])
                    bBg += Float(rgba[px + 2])
                    n += 1
                }
            }
        }
        let hasOpaqueCorners = n > 0
        if hasOpaqueCorners {
            rBg /= n
            gBg /= n
            bBg /= n
        }

        var mask = [UInt8](repeating: 0, count: width * height)
        for i in 0..<(width * height) {
            let px = i * 4
            let a = rgba[px + 3]
            if a < 100 {
                mask[i] = 0
                continue
            }
            if !hasOpaqueCorners {
                mask[i] = a
                continue
            }
            let dr = Float(rgba[px]) - rBg
            let dg = Float(rgba[px + 1]) - gBg
            let db = Float(rgba[px + 2]) - bBg
            let dist = sqrt(dr * dr + dg * dg + db * db)
            if dist > 42 {
                mask[i] = 255
            } else if dist > 26 {
                mask[i] = UInt8(((dist - 26) / 16.0) * 255.0)
            } else {
                mask[i] = 0
            }
        }
        return mask
    }

    private static func extractRadialContour(mask: [UInt8], width: Int, height: Int, sampleCount: Int) -> [FloorPoint] {
        var sumX: Float = 0
        var sumY: Float = 0
        var count: Float = 0
        for y in 0..<height {
            let row = y * width
            for x in 0..<width where mask[row + x] > 120 {
                sumX += Float(x)
                sumY += Float(y)
                count += 1
            }
        }
        guard count > 0 else { return [] }
        let cx = sumX / count
        let cy = sumY / count
        let maxR = hypot(Float(width), Float(height))

        var pts: [FloorPoint] = []
        pts.reserveCapacity(sampleCount)
        for i in 0..<sampleCount {
            let angle = (Float(i) / Float(sampleCount)) * (2 * .pi)
            let dx = cos(angle)
            let dy = sin(angle)
            var lastInside = FloorPoint(cx, cy)
            var r: Float = 0
            while r < maxR {
                let sx = Int(round(cx + dx * r))
                let sy = Int(round(cy + dy * r))
                if sx < 0 || sx >= width || sy < 0 || sy >= height { break }
                if mask[sy * width + sx] > 120 {
                    lastInside = FloorPoint(Float(sx), Float(sy))
                }
                r += 1.5
            }
            pts.append(lastInside)
        }
        return pts
    }
}

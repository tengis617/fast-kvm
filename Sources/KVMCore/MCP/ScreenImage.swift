import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

/// Pictures of the remote screen for a model to read. Positions are always in pixels of the full picture
/// as sent, so what the model sees is what it clicks.
enum ScreenImage {
    static let longestSide = 1456.0

    /// Size of the full picture as sent.
    static func size(of buffer: CVPixelBuffer) -> CGSize {
        let (w, h) = (Double(CVPixelBufferGetWidth(buffer)), Double(CVPixelBufferGetHeight(buffer)))
        let scale = min(1, longestSide / max(w, h))
        return CGSize(width: (w * scale).rounded(), height: (h * scale).rounded())
    }

    static func jpeg(_ buffer: CVPixelBuffer, region: CGRect? = nil) -> Data? {
        var made: CGImage?
        VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &made)
        guard var image = made else { return nil }
        var target = size(of: buffer)
        if let region {
            let scale = Double(image.width) / target.width
            let crop = region.applying(.init(scaleX: scale, y: scale)).integral
                .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
            guard crop.width >= 1, crop.height >= 1, let cut = image.cropping(to: crop) else { return nil }
            image = cut
            // Small regions are enlarged, which helps a model read small text.
            let zoom = min(longestSide / max(crop.width, crop.height), 3)
            target = CGSize(width: (crop.width * zoom).rounded(), height: (crop.height * zoom).rounded())
        }
        guard let context = CGContext(
            data: nil, width: Int(target.width), height: Int(target.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(origin: .zero, size: target))
        let data = NSMutableData()
        guard let result = context.makeImage(),
              let file = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(file, result, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(file) ? data as Data : nil
    }

    /// Brightness of every fourth pixel (every second across and down): enough to tell whether something changed,
    /// without keeping the decoder's own pictures.
    struct Gray: Sendable {
        /// Size of the full picture as sent.
        let size: CGSize
        private let width: Int
        private let height: Int
        private let pixels: [UInt8]

        init(_ buffer: CVPixelBuffer) {
            size = ScreenImage.size(of: buffer)
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let (w, h) = (CVPixelBufferGetWidth(buffer) / 2, CVPixelBufferGetHeight(buffer) / 2)
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else {
                (width, height, pixels) = (0, 0, [])
                return
            }
            let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            (width, height) = (w, h)
            pixels = [UInt8](unsafeUninitializedCapacity: w * h) { out, count in
                for y in 0..<h {
                    let line = (base + y * 2 * row).assumingMemoryBound(to: UInt8.self)
                    for x in 0..<w { out[y * w + x] = line[x * 2] }
                }
                count = w * h
            }
        }

        /// Share of points that differ, from 0 to 1, in the whole picture or a square of about 90 pixels.
        func difference(_ other: Gray, around p: CGPoint? = nil) -> Double {
            guard width == other.width, height == other.height, width > 0 else { return 1 }
            var (xs, ys, step) = (0..<width, 0..<height, 4)
            if let p {
                let (x, y) = (Int(p.x / size.width * Double(width)), Int(p.y / size.height * Double(height)))
                xs = max(0, x - 22)..<min(width, x + 23)
                ys = max(0, y - 22)..<min(height, y + 23)
                step = 1
            }
            var (changed, all) = (0, 0)
            for y in stride(from: ys.lowerBound, to: ys.upperBound, by: step) {
                for x in stride(from: xs.lowerBound, to: xs.upperBound, by: step) {
                    all += 1
                    if abs(Int(pixels[y * width + x]) - Int(other.pixels[y * width + x])) > 12 { changed += 1 }
                }
            }
            return all == 0 ? 1 : Double(changed) / Double(all)
        }

        /// Ignores changes as small as a blinking text cursor.
        func isLike(_ other: Gray) -> Bool { difference(other) <= 0.0005 }
    }
}

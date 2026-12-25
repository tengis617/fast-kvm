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

        /// Share of points that differ, from 0 to 1.
        func difference(_ other: Gray) -> Double {
            guard width == other.width, height == other.height, width > 0 else { return 1 }
            var (changed, all) = (0, 0)
            for y in stride(from: 0, to: height, by: 4) {
                for x in stride(from: 0, to: width, by: 4) {
                    all += 1
                    if differs(other, x, y) { changed += 1 }
                }
            }
            return Double(changed) / Double(all)
        }

        /// Whether the 90 or so pixels around a point show something else now. Counts how many of 6 by 6 cells
        /// changed, because replaced text changes few pixels but many cells, and a text cursor changes few cells.
        /// The mouse pointer isn't part of the scene: `pointers` are where it was, from 0 to 1.
        func changed(_ other: Gray, around p: CGPoint, ignoring pointers: [CGPoint]) -> Bool {
            guard width == other.width, height == other.height, width > 0 else { return true }
            let (cx, cy) = (Int(p.x / size.width * Double(width)), Int(p.y / size.height * Double(height)))
            let masks = pointers.map {
                CGRect(x: $0.x * Double(width) - 8, y: $0.y * Double(height) - 8, width: 26, height: 26)
            }
            var cells = [Int](repeating: 0, count: 36)
            for dy in 0..<45 {
                for dx in 0..<45 {
                    let (x, y) = (cx + dx - 22, cy + dy - 22)
                    guard x >= 0, y >= 0, x < width, y < height, differs(other, x, y),
                          !masks.contains(where: { $0.contains(CGPoint(x: x, y: y)) }) else { continue }
                    cells[dy * 6 / 45 * 6 + dx * 6 / 45] += 1
                }
            }
            return cells.count { $0 >= 2 } > 6
        }

        private func differs(_ other: Gray, _ x: Int, _ y: Int) -> Bool {
            abs(Int(pixels[y * width + x]) - Int(other.pixels[y * width + x])) > 12
        }

        /// Ignores changes as small as a blinking text cursor.
        func isLike(_ other: Gray) -> Bool { difference(other) <= 0.0005 }
    }
}

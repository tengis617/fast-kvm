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

    /// Brightness at points spread evenly over the picture.
    static func sample(_ buffer: CVPixelBuffer) -> [UInt8] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return [] }
        let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let (w, h) = (CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer))
        var out: [UInt8] = []
        for y in stride(from: 4, to: h, by: 8) {
            for x in stride(from: 4, to: w, by: 8) { out.append(base.load(fromByteOffset: y * row + x, as: UInt8.self)) }
        }
        return out
    }

    /// Ignores changes as small as a blinking text cursor.
    static func alike(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        let changed = zip(a, b).count { abs(Int($0) - Int($1)) > 12 }
        return changed <= max(6, a.count / 2000)
    }
}

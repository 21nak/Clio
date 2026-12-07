import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

public enum ImagePixelHasher {
    private static let sampleDimension = 64

    /// Computes a deterministic SHA-256 fingerprint from decoded image dimensions and normalized 64x64 RGBA pixels.
    /// Identical visual images encoded in different formats (PNG vs TIFF vs JPEG) produce the same pixel hash.
    public static func pixelHash(from imageData: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }

        let width = sampleDimension
        let height = sampleDimension
        let bytesPerRow = width * 4
        var buffer = Data(count: height * bytesPerRow)

        let rendered: Bool = buffer.withUnsafeMutableBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return false }
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            guard let context = CGContext(
                data: baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return false
            }
            context.interpolationQuality = .high
            context.clear(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }

        guard rendered else { return nil }

        var hasher = SHA256()
        hasher.update(data: Data("\(cgImage.width)x\(cgImage.height)\0".utf8))
        hasher.update(data: buffer)
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

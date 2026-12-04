import ClipCore
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct ThumbnailResult: Sendable {
    public let jpegData: Data
    public let originalWidth: Int
    public let originalHeight: Int

    public init(jpegData: Data, originalWidth: Int, originalHeight: Int) {
        self.jpegData = jpegData
        self.originalWidth = originalWidth
        self.originalHeight = originalHeight
    }
}

public enum ThumbnailGenerator {
    public static func generateThumbnail(
        from imageData: Data,
        maxPixelSize: Int = ClioConstants.thumbnailMaxPixelSize,
        compressionQuality: Double = 0.82
    ) -> ThumbnailResult? {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil) else {
            return nil
        }

        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let originalWidth = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let originalHeight = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]

        guard let cgThumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }

        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        let destOptions: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: compressionQuality
        ]
        CGImageDestinationAddImage(destination, cgThumbnail, destOptions as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }

        let finalW = originalWidth > 0 ? originalWidth : cgThumbnail.width
        let finalH = originalHeight > 0 ? originalHeight : cgThumbnail.height
        return ThumbnailResult(
            jpegData: mutableData as Data,
            originalWidth: finalW,
            originalHeight: finalH
        )
    }

    public static func imageDimensions(from imageData: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = properties[kCGImagePropertyPixelWidth] as? Int,
              let h = properties[kCGImagePropertyPixelHeight] as? Int else {
            return nil
        }
        return (w, h)
    }
}

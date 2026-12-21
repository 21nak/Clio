import AppKit
import ImageIO
import UniformTypeIdentifiers

enum ClipboardImage {
    static func isValidPNG(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) != nil else { return false }
        return CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
    }

    static func compactPNG(from data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.tiff.identifier,
              CGImageSourceGetCount(source) == 1,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.bitsPerComponent == 8, image.colorSpace?.model == .rgb,
              !image.bitmapInfo.contains(.floatComponents) else { return nil }
        let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        guard (info?[kCGImagePropertyOrientation] as? Int ?? 1) == 1,
              let png = encode(source, as: .png), png.count < data.count,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        return png
    }

    private static func encode(_ source: CGImageSource, as type: UTType) -> Data? {
        let bytes = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(bytes, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImageFromSource(destination, source, 0, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return bytes as Data
    }

    // NSPasteboardItem doesn't retain its provider. Keep a stateless provider alive across pastes.
    private final class TIFFProvider: NSObject, NSPasteboardItemDataProvider, @unchecked Sendable {
        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
            guard let data = item.data(forType: .png),
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let tiff = encode(source, as: .tiff) else { return }
            item.setData(tiff, forType: type)
        }
    }

    private static let provider = TIFFProvider()

    static func offerTIFF(on item: NSPasteboardItem) {
        if item.types.contains(.png), !item.types.contains(.tiff) {
            item.setDataProvider(provider, forTypes: [.tiff])
        }
    }
}

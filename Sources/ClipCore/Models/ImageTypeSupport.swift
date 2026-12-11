import Foundation
import UniformTypeIdentifiers

public enum ImageTypeSupport {
    /// Prioritized raster image UTIs for capture, thumbnail decoding, and Quick Look.
    /// Encoded formats (PNG/JPEG/WebP/HEIC/GIF) are preferred ahead of uncompressed TIFF.
    public static let preferredImageUTIs: [String] = [
        "public.png",
        "public.jpeg",
        "public.webp",
        "org.webmproject.webp",
        "public.heic",
        "public.heif",
        "com.compuserve.gif",
        "public.tiff",
        "com.microsoft.bmp",
        "public.avif",
        "public.jpeg-2000",
        "com.apple.icns",
        "com.microsoft.ico"
    ]

    public static let legacyImagePasteboardTypes: Set<String> = [
        "public.image",
        "Apple PNG pasteboard type",
        "NeXT TIFF v4.0 pasteboard type",
        "NSTIFFPboardType"
    ]

    public static let imageFileExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "heic", "heif",
        "tiff", "tif", "bmp", "avif", "ico", "icns", "jp2"
    ]

    public static func isImageUTI(_ uti: String) -> Bool {
        if uti == "public.svg-image" {
            return false
        }
        if preferredImageUTIs.contains(uti) || legacyImagePasteboardTypes.contains(uti) {
            return true
        }
        if let type = UTType(uti) {
            return type.conforms(to: .image) && !type.conforms(to: .svg)
        }
        return false
    }

    public static func isImageFilePath(_ path: String) -> Bool {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return !ext.isEmpty && imageFileExtensions.contains(ext)
    }

    public static func isImageFileURL(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let ext = url.pathExtension.lowercased()
        return !ext.isEmpty && imageFileExtensions.contains(ext)
    }

    public static func formatName(forUTI uti: String) -> String {
        switch uti.lowercased() {
        case "public.png", "apple png pasteboard type":
            return "PNG"
        case "public.jpeg":
            return "JPEG"
        case "public.webp", "org.webmproject.webp":
            return "WebP"
        case "public.heic":
            return "HEIC"
        case "public.heif":
            return "HEIF"
        case "com.compuserve.gif":
            return "GIF"
        case "public.tiff", "next tiff v4.0 pasteboard type", "nstiffpboardtype":
            return "TIFF"
        case "com.microsoft.bmp":
            return "BMP"
        case "public.avif":
            return "AVIF"
        case "public.jpeg-2000":
            return "JP2"
        case "com.apple.icns":
            return "ICNS"
        case "com.microsoft.ico":
            return "ICO"
        default:
            if let ext = UTType(uti)?.preferredFilenameExtension, !ext.isEmpty {
                return formatName(forFileExtension: ext)
            }
            return "IMAGE"
        }
    }

    public static func formatName(forFileExtension ext: String) -> String {
        switch ext.lowercased() {
        case "png": return "PNG"
        case "jpg", "jpeg": return "JPEG"
        case "webp": return "WebP"
        case "heic": return "HEIC"
        case "heif": return "HEIF"
        case "gif": return "GIF"
        case "tif", "tiff": return "TIFF"
        case "bmp": return "BMP"
        case "avif": return "AVIF"
        case "jp2": return "JP2"
        case "icns": return "ICNS"
        case "ico": return "ICO"
        default: return ext.isEmpty ? "IMAGE" : ext.uppercased()
        }
    }

    public static func fileExtension(forUTI uti: String) -> String {
        switch uti.lowercased() {
        case "public.png", "apple png pasteboard type":
            return "png"
        case "public.jpeg":
            return "jpg"
        case "public.webp", "org.webmproject.webp":
            return "webp"
        case "public.heic":
            return "heic"
        case "public.heif":
            return "heif"
        case "com.compuserve.gif":
            return "gif"
        case "public.tiff", "next tiff v4.0 pasteboard type", "nstiffpboardtype":
            return "tiff"
        case "com.microsoft.bmp":
            return "bmp"
        case "public.avif":
            return "avif"
        default:
            return UTType(uti)?.preferredFilenameExtension ?? "png"
        }
    }

    public static func uti(forFileExtension ext: String) -> String? {
        switch ext.lowercased() {
        case "png": return "public.png"
        case "jpg", "jpeg": return "public.jpeg"
        case "webp": return "org.webmproject.webp"
        case "heic": return "public.heic"
        case "heif": return "public.heif"
        case "gif": return "com.compuserve.gif"
        case "tif", "tiff": return "public.tiff"
        case "bmp": return "com.microsoft.bmp"
        case "avif": return "public.avif"
        default:
            return UTType(filenameExtension: ext)?.identifier
        }
    }
}

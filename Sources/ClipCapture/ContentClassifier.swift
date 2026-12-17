import ClipCore
import Foundation

public struct ClassificationResult: Sendable {
    public let contentType: ContentType
    public let title: String
    public let plainText: String?
    public let previewMeta: PreviewMetadata

    public init(
        contentType: ContentType,
        title: String,
        plainText: String?,
        previewMeta: PreviewMetadata
    ) {
        self.contentType = contentType
        self.title = title
        self.plainText = plainText
        self.previewMeta = previewMeta
    }
}

public enum ContentClassifier {
    public static func classify(
        plainText: String?,
        hasRTF: Bool = false,
        hasHTML: Bool = false,
        htmlContent: String? = nil,
        hasImage: Bool = false,
        imageFormat: String? = nil,
        fileURLs: [URL] = [],
        recordImages: Bool = true,
        sourceAccentHex: String? = nil
    ) -> ClassificationResult {
        var meta = PreviewMetadata(sourceAccentHex: sourceAccentHex)

        // 1. Only promote a single local image file when recording images is enabled.
        if !fileURLs.isEmpty {
            let paths = fileURLs.map(\.path)
            meta.filePaths = paths
            meta.fileCount = paths.count

            if fileURLs.count == 1,
               let singleURL = fileURLs.first,
               ImageTypeSupport.isImageFileURL(singleURL) {
                if recordImages {
                    let format = imageFormat ?? ImageTypeSupport.formatName(forFileExtension: singleURL.pathExtension)
                    meta.imageFormat = format
                    let fileName = singleURL.lastPathComponent.isEmpty ? "图片 (\(format))" : singleURL.lastPathComponent
                    return ClassificationResult(
                        contentType: .image,
                        title: fileName,
                        plainText: nil,
                        previewMeta: meta
                    )
                }
                // Prevent the shelf from loading a thumbnail from the original file later.
                meta.fileReferenceOnly = true
            }

            let firstName = fileURLs.first?.lastPathComponent ?? "文件"
            let title = paths.count > 1 ? "\(firstName) 等 \(paths.count) 个文件" : firstName
            let textFallback = plainText ?? paths.joined(separator: "\n")
            return ClassificationResult(
                contentType: .file,
                title: title,
                plainText: textFallback,
                previewMeta: meta
            )
        }

        // 2. Image: pure image OR composite image pasteboard (e.g. browser/IM "Copy Image" with URL, filename, or <img> HTML)
        let hasImage = recordImages && hasImage
        let trimmed = plainText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if hasImage && (trimmed.isEmpty || (!hasRTF && isAccompanyingImageText(trimmed, hasHTML: hasHTML, htmlContent: htmlContent))) {
            let format = imageFormat ?? "PNG"
            meta.imageFormat = format
            if !trimmed.isEmpty, let url = parseWebURL(trimmed) {
                meta.linkURL = url.absoluteString
                meta.linkDomain = url.host
            }
            let title: String
            if !trimmed.isEmpty, looksLikeImageFileNameOrPath(trimmed) {
                title = URL(fileURLWithPath: trimmed).lastPathComponent
            } else {
                title = "图片 (\(format))"
            }
            return ClassificationResult(
                contentType: .image,
                title: title,
                plainText: nil,
                previewMeta: meta
            )
        }

        // 3. Text-based classifications
        if let text = plainText, !trimmed.isEmpty {
            meta.charCount = text.count
            meta.lineCount = text.components(separatedBy: .newlines).count

            // 3a. Color value
            if let parsedColor = parseColor(trimmed) {
                meta.colorHex = parsedColor.hex
                meta.colorRGB = parsedColor.rgb
                return ClassificationResult(
                    contentType: .color,
                    title: parsedColor.hex,
                    plainText: text,
                    previewMeta: meta
                )
            }

            // 3b. Single URL link
            if !trimmed.contains(where: \.isNewline),
               let url = parseWebURL(trimmed) {
                meta.linkURL = url.absoluteString
                meta.linkDomain = url.host
                return ClassificationResult(
                    contentType: .link,
                    title: url.host ?? url.absoluteString,
                    plainText: text,
                    previewMeta: meta
                )
            }

            // 3c. Code heuristic
            if looksLikeCode(trimmed) {
                return ClassificationResult(
                    contentType: .code,
                    title: makeTitle(from: trimmed),
                    plainText: text,
                    previewMeta: meta
                )
            }

            // 3d. Rich text / HTML
            if hasRTF {
                return ClassificationResult(
                    contentType: .rtf,
                    title: makeTitle(from: trimmed),
                    plainText: text,
                    previewMeta: meta
                )
            }

            if hasHTML {
                return ClassificationResult(
                    contentType: .html,
                    title: makeTitle(from: trimmed),
                    plainText: text,
                    previewMeta: meta
                )
            }

            return ClassificationResult(
                contentType: .text,
                title: makeTitle(from: trimmed),
                plainText: text,
                previewMeta: meta
            )
        }

        // Fallback if image was present alongside empty text
        if hasImage {
            meta.imageFormat = imageFormat ?? "PNG"
            return ClassificationResult(
                contentType: .image,
                title: "图片",
                plainText: nil,
                previewMeta: meta
            )
        }

        return ClassificationResult(
            contentType: .text,
            title: "剪贴板项目",
            plainText: plainText,
            previewMeta: meta
        )
    }

    // MARK: - Helpers

    public static func parseColor(_ raw: String) -> (hex: String, rgb: String)? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        // #RGB or #RRGGBB or #RRGGBBAA
        if s.hasPrefix("#") {
            let hexPart = String(s.dropFirst())
            guard hexPart.allSatisfy({ $0.isHexDigit }) else { return nil }
            if hexPart.count == 3 {
                let chars = Array(hexPart)
                let expanded = "\(chars[0])\(chars[0])\(chars[1])\(chars[1])\(chars[2])\(chars[2])".uppercased()
                if let rgb = hexToRGBString(expanded) {
                    return ("#\(expanded)", rgb)
                }
            } else if hexPart.count == 6 || hexPart.count == 8 {
                let upper = hexPart.uppercased()
                let rgbHex = String(upper.prefix(6))
                if let rgb = hexToRGBString(rgbHex) {
                    return ("#\(upper)", rgb)
                }
            }
            return nil
        }

        // rgb(r, g, b) or rgba(r, g, b, a)
        let lower = s.lowercased()
        if lower.hasPrefix("rgb(") || lower.hasPrefix("rgba("), lower.hasSuffix(")") {
            let inside = lower
                .replacingOccurrences(of: "rgba(", with: "")
                .replacingOccurrences(of: "rgb(", with: "")
                .dropLast()
            let parts = inside.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count >= 3,
               let r = Int(parts[0]), (0...255).contains(r),
               let g = Int(parts[1]), (0...255).contains(g),
               let b = Int(parts[2]), (0...255).contains(b) {
                let hex = String(format: "#%02X%02X%02X", r, g, b)
                return (hex, "rgb(\(r), \(g), \(b))")
            }
        }

        // hsl(h, s%, l%)
        if lower.hasPrefix("hsl(") || lower.hasPrefix("hsla("), lower.hasSuffix(")") {
            let inside = lower
                .replacingOccurrences(of: "hsla(", with: "")
                .replacingOccurrences(of: "hsl(", with: "")
                .dropLast()
            let parts = inside.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count >= 3,
               let h = Double(parts[0]),
               let sat = Double(parts[1].replacingOccurrences(of: "%", with: "")),
               let light = Double(parts[2].replacingOccurrences(of: "%", with: "")) {
                let (r, g, b) = hslToRGB(h: h, s: sat / 100.0, l: light / 100.0)
                let hex = String(format: "#%02X%02X%02X", r, g, b)
                return (hex, "rgb(\(r), \(g), \(b))")
            }
        }

        return nil
    }

    private static func hexToRGBString(_ hex6: String) -> String? {
        guard hex6.count == 6, let val = UInt32(hex6, radix: 16) else { return nil }
        let r = (val >> 16) & 0xFF
        let g = (val >> 8) & 0xFF
        let b = val & 0xFF
        return "rgb(\(r), \(g), \(b))"
    }

    private static func hslToRGB(h: Double, s: Double, l: Double) -> (Int, Int, Int) {
        let hue = ((h.truncatingRemainder(dividingBy: 360)) + 360).truncatingRemainder(dividingBy: 360) / 360.0
        let sat = max(0, min(1, s))
        let light = max(0, min(1, l))
        if sat == 0 {
            let v = Int(round(light * 255))
            return (v, v, v)
        }
        let q = light < 0.5 ? light * (1 + sat) : light + sat - light * sat
        let p = 2 * light - q
        func hue2rgb(_ tIn: Double) -> Double {
            var t = tIn
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1.0 / 6.0 { return p + (q - p) * 6 * t }
            if t < 1.0 / 2.0 { return q }
            if t < 2.0 / 3.0 { return p + (q - p) * (2.0 / 3.0 - t) * 6 }
            return p
        }
        return (
            Int(round(hue2rgb(hue + 1.0 / 3.0) * 255)),
            Int(round(hue2rgb(hue) * 255)),
            Int(round(hue2rgb(hue - 1.0 / 3.0) * 255))
        )
    }

    private static func parseWebURL(_ text: String) -> URL? {
        guard text.count <= 2048,
              !text.contains(" "),
              let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host,
              host.contains(".") || host == "localhost" else {
            return nil
        }
        return url
    }

    public static func looksLikeCode(_ text: String) -> Bool {
        if text.hasPrefix("#!/") { return true }

        let codeKeywords = [
            "func ", "import ", "struct ", "class ", "enum ", "protocol ",
            "const ", "let ", "var ", "function ", "export ", "async ",
            "def ", "return ", "public ", "private ", "SELECT ", "INSERT INTO ",
            "CREATE TABLE ", "package ", "#include "
        ]
        var score = 0
        for kw in codeKeywords where text.contains(kw) {
            score += 2
        }

        let codeTokens = ["=>", "->", "&&", "||", "!=", "===", "();", "{}", "[]", "://"]
        for tok in codeTokens where text.contains(tok) {
            score += 1
        }

        let lines = text.components(separatedBy: .newlines)
        if lines.count >= 2 {
            let indentedLines = lines.filter { $0.hasPrefix("    ") || $0.hasPrefix("\t") || $0.hasPrefix("  ") }
            if indentedLines.count >= 1 && (text.contains("{") || text.contains(":") || text.contains(";")) {
                score += 2
            }
        }

        // JSON object/array check
        if (text.hasPrefix("{") && text.hasSuffix("}")) || (text.hasPrefix("[") && text.hasSuffix("]")) {
            if text.contains("\":") {
                score += 3
            }
        }

        return score >= 3
    }

    private static func isAccompanyingImageText(_ trimmed: String, hasHTML: Bool, htmlContent: String?) -> Bool {
        if trimmed.isEmpty { return true }

        // Browser / IM "Copy Image" often puts the image URL as plain text alongside image bytes
        if !trimmed.contains(where: \.isNewline), parseWebURL(trimmed) != nil {
            return true
        }

        // Screenshot tools / Preview / Finder / IM often include the image filename or path as plain text
        if looksLikeImageFileNameOrPath(trimmed) {
            return true
        }

        // HTML snippet wrapping an <img> tag (e.g. Chrome/Safari/Electron Copy Image) with short alt/caption text
        if let html = htmlContent?.lowercased(), html.contains("<img"),
           !trimmed.contains(where: \.isNewline), trimmed.count <= 200 {
            return true
        }

        // Short single-line caption/label accompanying raw image bytes without RTF/HTML document
        if !hasHTML,
           !trimmed.contains(where: \.isNewline),
           trimmed.count <= 120,
           parseColor(trimmed) == nil,
           !looksLikeCode(trimmed) {
            return true
        }

        return false
    }

    private static func looksLikeImageFileNameOrPath(_ text: String) -> Bool {
        guard !text.contains(where: \.isNewline), text.count <= 512 else { return false }
        let cleaned = text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        if let url = URL(string: cleaned), url.isFileURL {
            return ImageTypeSupport.isImageFileURL(url)
        }
        return ImageTypeSupport.isImageFilePath(cleaned)
    }

    private static func makeTitle(from text: String) -> String {
        let firstLine = text.components(separatedBy: .newlines)
            .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? text
        let cleaned = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count <= 80 {
            return cleaned
        }
        return String(cleaned.prefix(80)) + "…"
    }
}

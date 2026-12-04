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
        hasImage: Bool = false,
        imageFormat: String? = nil,
        fileURLs: [URL] = [],
        sourceAccentHex: String? = nil
    ) -> ClassificationResult {
        var meta = PreviewMetadata(sourceAccentHex: sourceAccentHex)

        // 1. Files take precedence when file URLs are present
        if !fileURLs.isEmpty {
            let paths = fileURLs.map(\.path)
            meta.filePaths = paths
            meta.fileCount = paths.count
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

        // 2. Pure image (no meaningful text)
        let trimmed = plainText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if hasImage && trimmed.isEmpty {
            meta.imageFormat = imageFormat ?? "PNG"
            return ClassificationResult(
                contentType: .image,
                title: "图片 (\(meta.imageFormat ?? "PNG"))",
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

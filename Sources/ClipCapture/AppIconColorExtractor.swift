import AppKit
import Foundation
import os

public final class AppIconColorExtractor: Sendable {
    public static let shared = AppIconColorExtractor()

    private struct CacheState: @unchecked Sendable {
        var accentHexByBundleID: [String: String?] = [:]
        var iconByBundleID: [String: NSImage?] = [:]
    }

    private let cache = OSAllocatedUnfairLock(initialState: CacheState())

    private init() {}

    public func cachedIcon(forBundleID bundleID: String?) -> (found: Bool, icon: NSImage?) {
        guard let bundleID else { return (true, nil) }
        return cache.withLock { state in
            if let entry = state.iconByBundleID[bundleID] {
                return (true, entry)
            }
            return (false, nil)
        }
    }

    public func cachedDominantAccentHex(forBundleID bundleID: String?) -> (found: Bool, hex: String?) {
        guard let bundleID else { return (true, nil) }
        return cache.withLock { state in
            if let entry = state.accentHexByBundleID[bundleID] {
                return (true, entry)
            }
            return (false, nil)
        }
    }

    public func icon(forBundleID bundleID: String?) -> NSImage? {
        guard let bundleID else { return nil }
        if let cached = cache.withLock({ $0.iconByBundleID[bundleID] }) {
            return cached
        }
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            cache.withLock { $0.iconByBundleID[bundleID] = Optional<NSImage>.none }
            return nil
        }
        let icon = NSWorkspace.shared.icon(forFile: appURL.path)
        icon.size = NSSize(width: 64, height: 64)
        cache.withLock { $0.iconByBundleID[bundleID] = icon }
        return icon
    }

    public func dominantAccentHex(forBundleID bundleID: String?, icon existingIcon: NSImage? = nil) -> String? {
        guard let bundleID else { return nil }
        if let cached = cache.withLock({ $0.accentHexByBundleID[bundleID] }) {
            return cached
        }

        let targetIcon = existingIcon ?? icon(forBundleID: bundleID)
        guard let targetIcon else {
            cache.withLock { $0.accentHexByBundleID[bundleID] = Optional<String>.none }
            return nil
        }

        let hex = extractDominantHex(from: targetIcon) ?? "#7A7A80"
        cache.withLock {
            $0.accentHexByBundleID[bundleID] = hex
            if $0.iconByBundleID[bundleID] == nil {
                $0.iconByBundleID[bundleID] = targetIcon
            }
        }
        return hex
    }

    private func extractDominantHex(from image: NSImage) -> String? {
        let size = 24
        var proposedRect = NSRect(x: 0, y: 0, width: size, height: size)
        guard let cgImage = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil) else {
            return nil
        }

        let bytesPerRow = size * 4
        var pixels = [UInt8](repeating: 0, count: size * bytesPerRow)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: &pixels,
                  width: size,
                  height: size,
                  bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))

        // Bucket saturated hues (12 buckets) + track dark/monochrome dominance
        var hueBuckets: [(r: Double, g: Double, b: Double, weight: Double)] = Array(repeating: (0, 0, 0, 0), count: 12)
        var darkPixelWeight: Double = 0
        var totalOpaqueWeight: Double = 0

        for idx in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = Double(pixels[idx + 3]) / 255.0
            guard alpha > 0.5 else { continue }

            // Unpremultiply RGB channels in sRGB
            let r = min(1.0, (Double(pixels[idx]) / 255.0) / alpha)
            let g = min(1.0, (Double(pixels[idx + 1]) / 255.0) / alpha)
            let b = min(1.0, (Double(pixels[idx + 2]) / 255.0) / alpha)
            let maxC = max(r, g, b)
            let minC = min(r, g, b)
            let sat = maxC > 0 ? (maxC - minC) / maxC : 0
            let lum = 0.299 * r + 0.587 * g + 0.114 * b

            totalOpaqueWeight += alpha

            // Ignore pure white icon frames/backgrounds
            if lum > 0.90 && sat < 0.12 { continue }

            if lum < 0.22 && sat < 0.25 {
                darkPixelWeight += alpha
                continue
            }

            if sat >= 0.18 {
                let delta = maxC - minC
                var h = 0.0
                if delta > 0 {
                    if maxC == r {
                        h = ((g - b) / delta).truncatingRemainder(dividingBy: 6.0)
                    } else if maxC == g {
                        h = (b - r) / delta + 2.0
                    } else {
                        h = (r - g) / delta + 4.0
                    }
                    h /= 6.0
                    if h < 0 { h += 1.0 }
                }
                let bucket = min(11, max(0, Int(h * 12.0)))
                let weight = (0.3 + sat * 2.2) * alpha
                hueBuckets[bucket].r += r * weight
                hueBuckets[bucket].g += g * weight
                hueBuckets[bucket].b += b * weight
                hueBuckets[bucket].weight += weight
            }
        }

        // Find strongest vivid hue bucket
        let bestBucket = hueBuckets.max(by: { $0.weight < $1.weight })

        // If the app icon is predominantly monochrome/black (e.g. Terminal, ChatGPT, Notion, Arc dark),
        // return a deep obsidian black header like Paste (#0B0B0D)
        if let best = bestBucket, best.weight > max(darkPixelWeight * 0.55, 3.0) {
            let avg = NSColor(
                srgbRed: CGFloat(best.r / best.weight),
                green: CGFloat(best.g / best.weight),
                blue: CGFloat(best.b / best.weight),
                alpha: 1.0
            )
            var h: CGFloat = 0
            var s: CGFloat = 0
            var br: CGFloat = 0
            var a: CGFloat = 1
            avg.getHue(&h, saturation: &s, brightness: &br, alpha: &a)

            // High-saturation, vibrant Paste-grade header colors with crisp white text legibility
            let tunedSat = min(max(s * 1.18, 0.72), 0.94)
            let isYellowish = (h > 0.11 && h < 0.22)
            let maxBri: CGFloat = isYellowish ? 0.72 : 0.86
            let tunedBri = min(max(br * 0.95, 0.56), maxBri)
            let tuned = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)
            let hsb = NSColor(hue: h, saturation: tunedSat, brightness: tunedBri, alpha: 1.0)
                .usingColorSpace(.sRGB) ?? tuned

            return String(
                format: "#%02X%02X%02X",
                Int(round(hsb.redComponent * 255)),
                Int(round(hsb.greenComponent * 255)),
                Int(round(hsb.blueComponent * 255))
            )
        }

        if totalOpaqueWeight > 0 && darkPixelWeight / totalOpaqueWeight > 0.14 {
            return "#0B0B0D"
        }

        // Neutral Paste-style slate gray fallback for colorless / light-gray icons (never force blue)
        return "#7A7A80"
    }
}

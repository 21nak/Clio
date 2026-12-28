import Compression
import CryptoKit
import Foundation

public final class BlobStore: Sendable {
    public let baseDirectory: URL
    public let blobsDirectory: URL
    public let thumbnailsDirectory: URL

    // 8-byte magic header + 8-byte big-endian original length + LZFSE payload.
    private static let compressedMagic = Data([0x43, 0x4C, 0x49, 0x4F, 0x5A, 0x31, 0x00, 0x00]) // "CLIOZ1\0\0"
    private static let headerSize = 16

    public init(baseDirectory: URL) throws {
        self.baseDirectory = baseDirectory
        self.blobsDirectory = baseDirectory.appendingPathComponent("Blobs", isDirectory: true)
        self.thumbnailsDirectory = baseDirectory.appendingPathComponent("Thumbnails", isDirectory: true)

        let fm = FileManager.default
        try fm.createDirectory(at: blobsDirectory, withIntermediateDirectories: true)
        try fm.createDirectory(at: thumbnailsDirectory, withIntermediateDirectories: true)
    }

    public static func sha256Hex(for data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public func blobURL(for hash: String) -> URL {
        let prefix = String(hash.prefix(2))
        return blobsDirectory
            .appendingPathComponent(prefix, isDirectory: true)
            .appendingPathComponent("\(hash).bin", isDirectory: false)
    }

    public func writeBlob(_ data: Data) throws -> String {
        let hash = Self.sha256Hex(for: data)
        let url = blobURL(for: hash)
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let stored = Self.encodeForStorage(data)
            try stored.write(to: url, options: .atomic)
        }
        return hash
    }

    public func readBlob(hash: String) throws -> Data? {
        let url = blobURL(for: hash)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let raw = try Data(contentsOf: url)
        return try Self.decodeFromStorage(raw)
    }

    /// Transparently compresses any legacy uncompressed blobs on disk when LZFSE saves at least 10%.
    public func compactExistingBlobs() throws -> (compressedCount: Int, savedBytes: Int64) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: blobsDirectory.path) else { return (0, 0) }
        var compressedCount = 0
        var savedBytes: Int64 = 0

        let subdirs = try fm.contentsOfDirectory(at: blobsDirectory, includingPropertiesForKeys: nil)
        for subdir in subdirs {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: subdir.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let files = try fm.contentsOfDirectory(
                at: subdir,
                includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
            )
            for file in files where file.pathExtension == "bin" {
                let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                guard values?.isRegularFile == true, (values?.fileSize ?? 0) >= 1024 else { continue }
                guard let header = Self.readFileHeader(at: file, maxBytes: Self.headerSize),
                      !Self.isCompressedEnvelope(header),
                      !Self.isAlreadyCompressedFormat(header) else {
                    continue
                }
                guard let raw = try? Data(contentsOf: file), !Self.isCompressedEnvelope(raw) else { continue }
                let encoded = Self.encodeForStorage(raw)
                if Self.isCompressedEnvelope(encoded), encoded.count < raw.count {
                    try encoded.write(to: file, options: .atomic)
                    compressedCount += 1
                    savedBytes += Int64(raw.count - encoded.count)
                }
            }
        }
        return (compressedCount, savedBytes)
    }

    private static func readFileHeader(at url: URL, maxBytes: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: maxBytes)
    }

    public static func isCompressedEnvelope(_ data: Data) -> Bool {
        data.count >= headerSize && data.prefix(compressedMagic.count) == compressedMagic
    }

    private static func isAlreadyCompressedFormat(_ data: Data) -> Bool {
        if data.count >= 8, data.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return true } // PNG
        if data.count >= 3, data.prefix(3) == Data([0xFF, 0xD8, 0xFF]) { return true } // JPEG
        if data.count >= 4, data.prefix(4) == Data([0x47, 0x49, 0x46, 0x38]) { return true } // GIF8
        if data.count >= 12, data.prefix(4) == Data([0x52, 0x49, 0x46, 0x46]),
           data.subdata(in: 8..<12) == Data([0x57, 0x45, 0x42, 0x50]) { return true } // WebP
        if data.count >= 12, data.subdata(in: 4..<8) == Data([0x66, 0x74, 0x79, 0x70]) { return true } // HEIC/AVIF/MP4
        if data.count >= 4, data.prefix(4) == Data([0x50, 0x4B, 0x03, 0x04]) { return true } // ZIP
        return false
    }

    private static func encodeForStorage(_ data: Data) -> Data {
        guard data.count >= 1024, !isAlreadyCompressedFormat(data), !isCompressedEnvelope(data) else {
            return data
        }
        let dstCapacity = data.count
        var dst = Data(count: dstCapacity)
        let compressedSize: Int = data.withUnsafeBytes { srcBuf in
            guard let srcPtr = srcBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return dst.withUnsafeMutableBytes { dstBuf in
                guard let dstPtr = dstBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(dstPtr, dstCapacity, srcPtr, data.count, nil, COMPRESSION_LZFSE)
            }
        }
        // Only wrap if compression saves at least 10% after the 16-byte header.
        guard compressedSize > 0, (compressedSize + headerSize) * 10 <= data.count * 9 else {
            return data
        }
        var out = Data(capacity: headerSize + compressedSize)
        out.append(compressedMagic)
        var origLen = UInt64(data.count).bigEndian
        withUnsafeBytes(of: &origLen) { out.append(contentsOf: $0) }
        out.append(dst.prefix(compressedSize))
        return out
    }

    private static func decodeFromStorage(_ raw: Data) throws -> Data {
        guard isCompressedEnvelope(raw) else { return raw }
        var bigEndianLen: UInt64 = 0
        _ = withUnsafeMutableBytes(of: &bigEndianLen) {
            raw.copyBytes(to: $0, from: compressedMagic.count..<headerSize)
        }
        let expectedLen = Int(UInt64(bigEndian: bigEndianLen))
        guard expectedLen > 0, expectedLen <= 128 * 1024 * 1024 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let payload = raw.subdata(in: headerSize..<raw.count)
        var dst = Data(count: expectedLen)
        let decodedSize: Int = payload.withUnsafeBytes { srcBuf in
            guard let srcPtr = srcBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return dst.withUnsafeMutableBytes { dstBuf in
                guard let dstPtr = dstBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(dstPtr, expectedLen, srcPtr, payload.count, nil, COMPRESSION_LZFSE)
            }
        }
        guard decodedSize == expectedLen else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return dst
    }

    public func thumbnailURL(for relativePath: String) -> URL {
        thumbnailsDirectory.appendingPathComponent(relativePath, isDirectory: false)
    }

    public func writeThumbnail(_ data: Data, filename: String) throws -> String {
        let url = thumbnailURL(for: filename)
        try FileManager.default.createDirectory(at: thumbnailsDirectory, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return filename
    }

    public func deleteBlob(hash: String) {
        let url = blobURL(for: hash)
        try? FileManager.default.removeItem(at: url)
        let subdir = url.deletingLastPathComponent()
        if let remaining = try? FileManager.default.contentsOfDirectory(at: subdir, includingPropertiesForKeys: nil),
           remaining.isEmpty {
            try? FileManager.default.removeItem(at: subdir)
        }
    }

    public func deleteThumbnail(relativePath: String) {
        try? FileManager.default.removeItem(at: thumbnailURL(for: relativePath))
    }

    public func deleteBlobs(excluding referencedHashes: Set<String>) throws -> Int {
        let fm = FileManager.default
        guard fm.fileExists(atPath: blobsDirectory.path) else { return 0 }
        var deletedCount = 0

        let subdirs = try fm.contentsOfDirectory(at: blobsDirectory, includingPropertiesForKeys: nil)
        for subdir in subdirs {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: subdir.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let files = try fm.contentsOfDirectory(at: subdir, includingPropertiesForKeys: nil)
            for file in files where file.pathExtension == "bin" {
                let hash = file.deletingPathExtension().lastPathComponent
                if !referencedHashes.contains(hash) {
                    try? fm.removeItem(at: file)
                    deletedCount += 1
                }
            }
            if let remaining = try? fm.contentsOfDirectory(at: subdir, includingPropertiesForKeys: nil), remaining.isEmpty {
                try? fm.removeItem(at: subdir)
            }
        }
        return deletedCount
    }

    public func deleteThumbnails(excluding referencedPaths: Set<String>) throws -> Int {
        let fm = FileManager.default
        guard fm.fileExists(atPath: thumbnailsDirectory.path) else { return 0 }
        var deletedCount = 0

        let files = try fm.contentsOfDirectory(at: thumbnailsDirectory, includingPropertiesForKeys: nil)
        for file in files {
            let name = file.lastPathComponent
            if !referencedPaths.contains(name) {
                try? fm.removeItem(at: file)
                deletedCount += 1
            }
        }
        return deletedCount
    }
}

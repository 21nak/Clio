import CryptoKit
import Foundation

public final class BlobStore: Sendable {
    public let baseDirectory: URL
    public let blobsDirectory: URL
    public let thumbnailsDirectory: URL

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
            try data.write(to: url, options: .atomic)
        }
        return hash
    }

    public func readBlob(hash: String) throws -> Data? {
        let url = blobURL(for: hash)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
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

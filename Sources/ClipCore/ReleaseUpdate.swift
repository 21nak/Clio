import CoreServices
import Security
import CryptoKit
import Foundation

package struct ReleaseUpdate: Sendable {
    private struct Release: Decodable {
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]

        struct Asset: Decodable {
            let name: String
            let size: Int
            let digest: String?
            let browser_download_url: String
        }
    }

    package let version: String
    package let url: URL
    private let size: Int
    let digest: String

    private static let latest = URL(string: "https://api.github.com/repos/21nak/Clio/releases/latest")!

    package static func latestRelease(current: String, session: URLSession) async throws -> (Self?, Data) {
        let request = URLRequest(url: latest, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        let (data, response) = try await session.data(for: request)
        guard response.url == latest, (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return (try parse(data, current: current), data)
    }

    package static func parse(_ data: Data, current: String) throws -> Self? {
        let release = try JSONDecoder().decode(Release.self, from: data)
        guard !release.draft, !release.prerelease else { return nil }
        let tag = release.tag_name
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        func parts(_ text: String) throws -> [Int] {
            let components = text.components(separatedBy: ".")
            guard components.count == 3 else { throw URLError(.cannotParseResponse) }
            return try components.map {
                guard let n = Int($0), n >= 0, String(n) == $0 else { throw URLError(.cannotParseResponse) }
                return n
            }
        }
        guard try parts(current).lexicographicallyPrecedes(parts(version)) else { return nil }
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        let name = "Clio-\(tag)-macos-\(arch).zip"
        let url = URL(string: "https://github.com/21nak/Clio/releases/download/\(tag)/\(name)")!
        guard let asset = release.assets.first(where: { $0.name == name }),
              asset.browser_download_url == url.absoluteString, (1...64 * 1024 * 1024).contains(asset.size),
              let digest = asset.digest, digest.hasPrefix("sha256:"), digest.count == 71,
              digest.dropFirst(7).allSatisfy(\.isHexDigit) else {
            throw URLError(.cannotParseResponse)
        }
        return Self(version: version, url: url, size: asset.size, digest: digest)
    }

    package func verify(_ data: Data) throws {
        guard data.count == size,
              "sha256:" + SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == digest else {
            throw URLError(.cannotDecodeContentData)
        }
    }

    package func download(session: URLSession, to cache: URL) async throws -> URL {
        let zip = cache.appendingPathComponent(url.lastPathComponent)
        if FileManager.default.fileExists(atPath: zip.path), (try? await validateArchive(zip)) != nil { return zip }
        let (file, response) = try await session.download(from: url)
        defer { try? FileManager.default.removeItem(at: file) }
        try validateDownload(response)
        let archive = try validatedBytes(file)
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try archive.write(to: zip, options: .atomic)
        try quarantine(zip)
        // Retain only the newest archive managed by this updater.
        for old in try FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: [.isRegularFileKey])
            where old != zip && old.lastPathComponent.hasPrefix("Clio-") && old.pathExtension == "zip" {
            if (try? old.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                try? FileManager.default.removeItem(at: old)
            }
        }
        return zip
    }

    private func validatedBytes(_ file: URL) throws -> Data {
        let attrs = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard attrs.isSymbolicLink == false, attrs.isRegularFile == true, attrs.fileSize == size else {
            throw URLError(.cannotDecodeContentData)
        }
        let data = try Data(contentsOf: file)
        try verify(data)
        return data
    }

    package func validateArchive(_ file: URL) async throws {
        _ = try validatedBytes(file)
        try quarantine(file)
    }

    // Archive Utility may move the archive after opening. Keep the verified cache intact.
    func manualCopy(_ file: URL, app: URL) async throws -> URL {
        let staged = try await prepare(zip: file, app: app, forManualCopy: true)
        defer { try? FileManager.default.removeItem(at: staged) }
        let bytes = try validatedBytes(staged.appendingPathComponent("update.zip"))
        try Task.checkCancellation()
        let folder = URL.downloadsDirectory.appendingPathComponent("Clio-\(version)-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent(url.lastPathComponent)
        try bytes.write(to: copy, options: .withoutOverwriting)
        try quarantine(copy)
        return copy
    }

    private func quarantine(_ file: URL) throws {
        var file = file
        var values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
                                       kLSQuarantineDataURLKey as String: url]
        try file.setResourceValues(values)
    }

    private func validateDownload(_ response: URLResponse) throws {
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              response.url?.scheme == "https", let host = response.url?.host,
              ["github.com", "release-assets.githubusercontent.com"].contains(host) else {
            throw URLError(.badServerResponse)
        }
    }

    package enum InstallError: Error { case rejected, invalid, directoryNotWritable, launchFailed, rollbackFailed }

    package static func checkInstallation(assessment: Int32, writable: Bool) throws {
        guard assessment == 0 else { throw InstallError.rejected }
        guard writable else { throw InstallError.directoryNotWritable }
    }

    // Keep system assessment off the UI thread. A matching GitHub digest is not publisher authentication.
    func prepare(zip: URL, app: URL, forManualCopy: Bool = false) async throws -> URL {
        let fm = FileManager.default
        let bytes = try validatedBytes(zip)
        guard app.pathExtension == "app", try app.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              Bundle(url: app)?.bundleIdentifier == "com.clio.app" else { throw InstallError.invalid }
        // A read-only install must still pass the same checks, staged on a writable volume.
        let writable = fm.isWritableFile(atPath: app.deletingLastPathComponent().path)
        let destination = writable && !forManualCopy ? app : fm.temporaryDirectory
        let folder = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        var prepared = false
        defer { if !prepared { try? fm.removeItem(at: folder) } }
        let archive = folder.appendingPathComponent("update.zip")
        try bytes.write(to: archive)
        try quarantine(archive)
        try Task.checkCancellation()
        let unpack = Process()
        unpack.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unpack.arguments = ["-x", "-k", archive.path, folder.path]
        try unpack.run()
        unpack.waitUntilExit()
        let candidate = folder.appendingPathComponent("Clio.app")
        var code: SecStaticCode?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        guard unpack.terminationStatus == 0,
              try candidate.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              Bundle(url: candidate)?.bundleIdentifier == "com.clio.app",
              Bundle(url: candidate)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == version,
              SecStaticCodeCreateWithPath(candidate as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess else {
            throw InstallError.invalid
        }
        try quarantine(candidate)
        try Task.checkCancellation()
        // A valid code signature alone does not mean Gatekeeper will allow the next launch.
        let assessment = Process()
        assessment.executableURL = URL(fileURLWithPath: "/usr/sbin/spctl")
        assessment.arguments = ["--assess", "--type", "execute", candidate.path]
        try assessment.run()
        assessment.waitUntilExit()
        try Task.checkCancellation()
        try Self.checkInstallation(assessment: assessment.terminationStatus, writable: writable || forManualCopy)
        prepared = true
        return folder
    }

    @MainActor package static func replace(app: URL, folder: URL, current: String, launch: @MainActor () async throws -> Void) async throws {
        let candidate = folder.appendingPathComponent("Clio.app")
        // Check the on-disk version, not cached Bundle.main, in case of a manual upgrade.
        let info = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        let plist = try PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any]
        guard plist?["CFBundleShortVersionString"] as? String == current,
              plist?["CFBundleIdentifier"] as? String == "com.clio.app" else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard renamex_np(candidate.path, app.path, UInt32(RENAME_SWAP)) == 0 else {
            if errno == EACCES || errno == EROFS { throw InstallError.directoryNotWritable }
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            try await launch()
        } catch {
            guard renamex_np(candidate.path, app.path, UInt32(RENAME_SWAP)) == 0 else {
                throw InstallError.rollbackFailed
            }
            throw InstallError.launchFailed
        }
    }
}

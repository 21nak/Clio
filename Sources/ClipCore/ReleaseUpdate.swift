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

    private static let latestPage = URL(string: "https://github.com/21nak/Clio/releases/latest")!
    private static let tagPrefix = "https://github.com/21nak/Clio/releases/tag/"

    package static func latestRelease(current: String, session: URLSession) async throws -> (Self?, Data) {
        var headReq = URLRequest(url: latestPage, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        headReq.httpMethod = "HEAD"
        let (_, headResp) = try await session.data(for: headReq)
        guard let http = headResp as? HTTPURLResponse, http.statusCode == 200,
              let finalURL = headResp.url?.absoluteString, finalURL.hasPrefix(tagPrefix) else {
            throw URLError(.badServerResponse)
        }
        let tag = String(finalURL.dropFirst(tagPrefix.count)).components(separatedBy: CharacterSet(charactersIn: "/?#")).first ?? ""
        guard !tag.isEmpty else { throw URLError(.cannotParseResponse) }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard try isNewer(version, than: current) else { return (nil, Data()) }

        let name = assetName(for: tag)
        let sumsURL = URL(string: "https://github.com/21nak/Clio/releases/download/\(tag)/SHA256SUMS.txt")!
        let (sumsData, sumsResp) = try await session.data(for: URLRequest(url: sumsURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20))
        try validateDownload(sumsResp)
        guard let hex = parseChecksum(sumsData, assetName: name) else {
            throw URLError(.cannotParseResponse)
        }

        let assetURL = URL(string: "https://github.com/21nak/Clio/releases/download/\(tag)/\(name)")!
        var sizeReq = URLRequest(url: assetURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        sizeReq.httpMethod = "HEAD"
        let (_, sizeResp) = try await session.data(for: sizeReq)
        try validateDownload(sizeResp)
        let size = Int(sizeResp.expectedContentLength)
        guard (1...64 * 1024 * 1024).contains(size) else { throw URLError(.cannotParseResponse) }

        let canonical = """
        {"tag_name":"\(tag)","draft":false,"prerelease":false,"assets":[{"name":"\(name)","size":\(size),"digest":"sha256:\(hex)","browser_download_url":"\(assetURL.absoluteString)"}]}
        """
        let data = Data(canonical.utf8)
        return (try parse(data, current: current), data)
    }

    private static func assetName(for tag: String) -> String {
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        return "Clio-\(tag)-macos-\(arch).zip"
    }

    private static func isNewer(_ version: String, than current: String) throws -> Bool {
        func parts(_ text: String) throws -> [Int] {
            let components = text.components(separatedBy: ".")
            guard components.count == 3 else { throw URLError(.cannotParseResponse) }
            return try components.map {
                guard let n = Int($0), n >= 0, String(n) == $0 else { throw URLError(.cannotParseResponse) }
                return n
            }
        }
        return try parts(current).lexicographicallyPrecedes(parts(version))
    }

    package static func parseChecksum(_ data: Data, assetName: String) -> String? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count >= 2, fields[1] == assetName || fields[1] == "*\(assetName)" else { continue }
            let hex = String(fields[0]).lowercased()
            if hex.count == 64 && hex.allSatisfy(\.isHexDigit) { return hex }
        }
        return nil
    }

    package static func parse(_ data: Data, current: String) throws -> Self? {
        let release = try JSONDecoder().decode(Release.self, from: data)
        guard !release.draft, !release.prerelease else { return nil }
        let tag = release.tag_name
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        guard try isNewer(version, than: current) else { return nil }
        let name = assetName(for: tag)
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
        try Self.validateDownload(response)
        let archive = try validatedBytes(file)
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try archive.write(to: zip, options: .atomic)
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
    }

    // Archive Utility may move the archive after opening. Keep the verified cache intact.
    func manualCopy(_ file: URL) async throws -> URL {
        let bytes = try validatedBytes(file)
        let folder = URL.downloadsDirectory.appendingPathComponent("Clio-\(version)-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent(url.lastPathComponent)
        try bytes.write(to: copy, options: .withoutOverwriting)
        return copy
    }

    private static func validateDownload(_ response: URLResponse) throws {
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              response.url?.scheme == "https", let host = response.url?.host,
              ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(host) else {
            throw URLError(.badServerResponse)
        }
    }

    package enum InstallError: Error { case invalid, rollbackFailed }

    // Unpack and verify bundle identity, version, and strict code signature integrity without self-quarantining.
    package func prepare(zip: URL, app: URL) async throws -> URL {
        let fm = FileManager.default
        guard app.pathExtension == "app", try app.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              Bundle(url: app)?.bundleIdentifier == "com.clio.app" else { throw CocoaError(.fileWriteNoPermission) }
        let folder = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        var prepared = false
        defer { if !prepared { try? fm.removeItem(at: folder) } }
        let archive = folder.appendingPathComponent("update.zip")
        try validatedBytes(zip).write(to: archive)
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
        try Task.checkCancellation()
        prepared = true
        return folder
    }

    @MainActor package static func replace(app: URL, folder: URL, current: String, launch: @MainActor () async throws -> Void) async throws {
        let candidate = folder.appendingPathComponent("Clio.app")
        // Check the on-disk version, not cached Bundle.main, in case of a manual upgrade.
        let info = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        let plist = try PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any]
        guard plist?["CFBundleShortVersionString"] as? String == current,
              plist?["CFBundleIdentifier"] as? String == "com.clio.app",
              renamex_np(candidate.path, app.path, UInt32(RENAME_SWAP)) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            try await launch()
        } catch {
            guard renamex_np(candidate.path, app.path, UInt32(RENAME_SWAP)) == 0 else {
                throw InstallError.rollbackFailed
            }
            throw error
        }
    }
}

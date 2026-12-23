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
    let url: URL
    private let size: Int
    private let digest: String

    private static let latest = URL(string: "https://api.github.com/repos/21nak/Clio/releases/latest")!

    package static func check(current: String, session: URLSession) async throws -> Self? {
        let request = URLRequest(url: latest, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        let (data, response) = try await session.data(for: request)
        guard response.url == latest, (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try parse(data, current: current)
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
              let digest = asset.digest, digest.hasPrefix("sha256:") else {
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

    package func fetch(session: URLSession, publicKey: Data?) async throws -> SignedUpdate {
        let (file, response) = try await session.download(from: url)
        defer { try? FileManager.default.removeItem(at: file) }
        try validateDownload(response)
        guard try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == size else {
            throw URLError(.cannotDecodeContentData)
        }
        let archive = try Data(contentsOf: file)
        try verify(archive)
        try Task.checkCancellation()
        guard let publicKey else { throw URLError(.userAuthenticationRequired) }
        let (signature, signatureResponse) = try await session.data(from: url.appendingPathExtension("sig"))
        try validateDownload(signatureResponse)
        let key = try P256.Signing.PublicKey(x963Representation: publicKey)
        guard let signed = try? P256.Signing.ECDSASignature(derRepresentation: signature),
              key.isValidSignature(signed, for: archive) else {
            throw URLError(.noPermissionsToReadFile)
        }
        return SignedUpdate(version: version, archive: archive, publicKey: publicKey)
    }

    private func validateDownload(_ response: URLResponse) throws {
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              response.url?.scheme == "https", let host = response.url?.host,
              ["github.com", "release-assets.githubusercontent.com"].contains(host) else {
            throw URLError(.badServerResponse)
        }
    }
}

// Keep only authenticated bytes in memory. No mutable staged app survives until quit.
package struct SignedUpdate: Sendable {
    fileprivate let version: String
    fileprivate let archive: Data
    fileprivate let publicKey: Data

    func install(over app: URL, current: String) throws {
        let fm = FileManager.default
        guard app.pathExtension == "app", try app.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              Bundle(url: app)?.bundleIdentifier == "com.clio.app" else { throw CocoaError(.fileWriteNoPermission) }
        let folder = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        defer { try? fm.removeItem(at: folder) }
        let zip = folder.appendingPathComponent("update.zip")
        try archive.write(to: zip)
        let unpack = Process()
        unpack.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unpack.arguments = ["-x", "-k", zip.path, folder.path]
        try unpack.run()
        unpack.waitUntilExit()
        let candidate = folder.appendingPathComponent("Clio.app")
        var code: SecStaticCode?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
        guard unpack.terminationStatus == 0,
              try candidate.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              Bundle(url: candidate)?.bundleIdentifier == "com.clio.app",
              Bundle(url: candidate)?.object(forInfoDictionaryKey: "ClioUpdatePublicKey") as? String == publicKey.base64EncodedString(),
              Bundle(url: candidate)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == version,
              SecStaticCodeCreateWithPath(candidate as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess else {
            throw CocoaError(.fileReadCorruptFile)
        }
        // Check the on-disk version, not cached Bundle.main, in case of a manual upgrade.
        let info = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        let plist = try PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any]
        guard plist?["CFBundleShortVersionString"] as? String == current,
              plist?["CFBundleIdentifier"] as? String == "com.clio.app",
              plist?["ClioUpdatePublicKey"] as? String == publicKey.base64EncodedString(),
              renamex_np(candidate.path, app.path, UInt32(RENAME_SWAP)) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

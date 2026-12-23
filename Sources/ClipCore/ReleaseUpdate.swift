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

    package func fetch(session: URLSession) async throws -> DownloadedUpdate {
        let (file, response) = try await session.download(from: url)
        defer { try? FileManager.default.removeItem(at: file) }
        try validateDownload(response)
        guard try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == size else {
            throw URLError(.cannotDecodeContentData)
        }
        let archive = try Data(contentsOf: file)
        try verify(archive)
        try Task.checkCancellation()
        return DownloadedUpdate(version: version, archive: archive, source: url)
    }

    private func validateDownload(_ response: URLResponse) throws {
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              response.url?.scheme == "https", let host = response.url?.host,
              ["github.com", "release-assets.githubusercontent.com"].contains(host) else {
            throw URLError(.badServerResponse)
        }
    }
}

// The release digest checks integrity, not publisher identity. Keep the download quarantined.
package struct DownloadedUpdate: Sendable {
    fileprivate let version: String
    fileprivate let archive: Data
    fileprivate let source: URL

    func install(over app: URL, current: String) throws {
        let fm = FileManager.default
        guard app.pathExtension == "app", try app.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              Bundle(url: app)?.bundleIdentifier == "com.clio.app" else { throw CocoaError(.fileWriteNoPermission) }
        let folder = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        defer { try? fm.removeItem(at: folder) }
        var zip = folder.appendingPathComponent("update.zip")
        try archive.write(to: zip)
        var quarantine = URLResourceValues()
        quarantine.quarantineProperties = [
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
            kLSQuarantineDataURLKey as String: source
        ]
        try zip.setResourceValues(quarantine)
        let unpack = Process()
        unpack.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unpack.arguments = ["-x", "-k", zip.path, folder.path]
        try unpack.run()
        unpack.waitUntilExit()
        var candidate = folder.appendingPathComponent("Clio.app")
        var code: SecStaticCode?
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        guard unpack.terminationStatus == 0,
              try candidate.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false,
              Bundle(url: candidate)?.bundleIdentifier == "com.clio.app",
              Bundle(url: candidate)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == version,
              SecStaticCodeCreateWithPath(candidate as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if try candidate.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties == nil {
            try candidate.setResourceValues(quarantine)
        }
        // A valid code signature alone does not mean Gatekeeper will allow the next launch.
        let assessment = Process()
        assessment.executableURL = URL(fileURLWithPath: "/usr/sbin/spctl")
        assessment.arguments = ["--assess", "--type", "execute", candidate.path]
        try assessment.run()
        assessment.waitUntilExit()
        guard assessment.terminationStatus == 0 else { throw CocoaError(.fileReadNoPermission) }
        // Check the on-disk version, not cached Bundle.main, in case of a manual upgrade.
        let info = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        let plist = try PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any]
        guard plist?["CFBundleShortVersionString"] as? String == current,
              plist?["CFBundleIdentifier"] as? String == "com.clio.app",
              renamex_np(candidate.path, app.path, UInt32(RENAME_SWAP)) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

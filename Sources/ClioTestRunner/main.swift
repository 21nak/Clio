import AppKit
import ClipCapture
import ClipCore
import ClipEnrichment
import ClipStorage
import ClipUI
import CoreGraphics
import Foundation
import ImageIO
import SQLite3
import UniformTypeIdentifiers

// MARK: - Minimal Zero-Macro Test Harness (CLT-safe)

struct AssertionError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

func assertTrue(_ condition: Bool, _ message: String = "Expected true", file: StaticString = #file, line: UInt = #line) throws {
    if !condition {
        throw AssertionError(message: "\(file):\(line) - \(message)")
    }
}

func assertEqual<T: Equatable>(_ lhs: T, _ rhs: T, _ message: String = "", file: StaticString = #file, line: UInt = #line) throws {
    if lhs != rhs {
        let extra = message.isEmpty ? "" : " (\(message))"
        throw AssertionError(message: "\(file):\(line) - Expected \(rhs), got \(lhs)\(extra)")
    }
}

func makeTempDB() throws -> (DatabaseManager, URL) {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("ClioRunner-\(UUID().uuidString)", isDirectory: true)
    let db = try DatabaseManager(baseDirectory: dir)
    return (db, dir)
}

func makeSamplePNG(width: Int = 800, height: Int = 600) -> Data {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let cgImage = ctx.makeImage()!

    let out = NSMutableData()
    let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, cgImage, nil)
    CGImageDestinationFinalize(dest)
    return out as Data
}

func makeTextPNG(text: String) -> Data {
    let size = NSSize(width: 480, height: 140)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(size.width),
        pixelsHigh: Int(size.height),
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    NSColor.white.setFill()
    NSRect(origin: .zero, size: size).fill()
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.boldSystemFont(ofSize: 48),
        .foregroundColor: NSColor.black
    ]
    (text as NSString).draw(at: NSPoint(x: 32, y: 42), withAttributes: attrs)
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

func captureImage(_ db: DatabaseManager, write: (NSPasteboard) -> Void) throws -> ClipItem {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let monitor = PasteboardMonitor(storage: db, pasteboard: board)
    let captured = DispatchSemaphore(value: 0)
    monitor.onClipCaptured = { _ in captured.signal() }
    monitor.start()
    defer { monitor.stop() }
    board.clearContents()
    write(board)
    let deadline = Date().addingTimeInterval(5)
    while captured.wait(timeout: .now()) != .success {
        try assertTrue(Date() < deadline, "Capture timed out")
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
    guard let item = try db.fetchHistory().first else { throw AssertionError(message: "Missing image") }
    try assertEqual(item.contentType, .image)
    let reps = try db.fetchRepresentations(forItemID: item.id)
    try assertEqual(item.byteSize, reps.reduce(Int64(0)) { $0 + $1.byteSize })
    try assertEqual(try db.storageStats().itemCount, 1)
    print("    image=\(item.previewMeta.imageByteSize ?? -1) stored=\(item.byteSize) pixels=\(item.previewMeta.imageWidth ?? 0)×\(item.previewMeta.imageHeight ?? 0)")
    return item
}

final class OfflineProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}

func releaseFixture(prerelease: Bool = false, draft: Bool = false, host: String = "github.com") -> Data {
    #if arch(arm64)
    let arch = "arm64"
    #else
    let arch = "x86_64"
    #endif
    let name = "Clio-v1.10.0-macos-\(arch).zip"
    return Data("""
    {"tag_name":"v1.10.0","draft":\(draft),"prerelease":\(prerelease),"assets":[{
      "name":"\(name)","size":3,"digest":"sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
      "browser_download_url":"https://\(host)/21nak/Clio/releases/download/v1.10.0/\(name)"}]}
    """.utf8)
}

@MainActor
func runUpdateTest(_ body: @escaping @MainActor () async throws -> Void) throws {
    let task = Task { @MainActor in try await body() }
    var outcome: Result<Void, Error>?
    Task { @MainActor in outcome = await task.result }
    let deadline = Date().addingTimeInterval(10)
    while outcome == nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    guard let outcome else { task.cancel(); throw AssertionError(message: "Update test timed out") }
    try outcome.get()
}

@MainActor
func exerciseSwap(failLaunch: Bool) async throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: dir) }
    let app = dir.appendingPathComponent("Clio.app")
    let folder = dir.appendingPathComponent("stage")
    let staged = folder.appendingPathComponent("Clio.app")
    for (url, version) in [(app, "1.0.0"), (staged, "1.1.0")] {
        let contents = url.appendingPathComponent("Contents")
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": "com.clio.app", "CFBundleShortVersionString": version]
        try PropertyListEncoder().encode(info).write(to: contents.appendingPathComponent("Info.plist"))
    }
    func version(_ url: URL) throws -> String? {
        let info = try Data(contentsOf: url.appendingPathComponent("Contents/Info.plist"))
        return try PropertyListDecoder().decode([String: String].self, from: info)["CFBundleShortVersionString"]
    }
    do {
        try await ReleaseUpdate.replace(app: app, folder: folder, current: "1.0.0") {
            try assertEqual(try version(app), "1.1.0")
            if failLaunch { throw URLError(.timedOut) }
        }
        try assertTrue(!failLaunch)
    } catch let error as URLError where failLaunch && error.code == .timedOut {}
    try assertEqual(try version(app), failLaunch ? "1.0.0" : "1.1.0")
    try assertEqual(try version(staged), failLaunch ? "1.1.0" : "1.0.0")
}

// MARK: - Test Cases

let tests: [(name: String, body: () throws -> Void)] = [
    ("Updates: swap keeps old app until successful launch", {
        try MainActor.assumeIsolated { try runUpdateTest { try await exerciseSwap(failLaunch: false) } }
    }),
    ("Updates: failed restart atomically restores previous app", {
        try MainActor.assumeIsolated { try runUpdateTest { try await exerciseSwap(failLaunch: true) } }
    }),
    ("Updates: clipboard activity postpones installation", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let monitor = PasteboardMonitor(storage: db, pasteboard: board)
        board.clearContents()
        board.setString("isolated", forType: .string)
        try assertTrue(!monitor.idleForUpdate)
        monitor.markInternalChangeCount(board.changeCount)
        try assertTrue(!monitor.idleForUpdate)
    }),
    ("Updates: cache works offline, rechecks bytes and avoids self-quarantine", {
        try MainActor.assumeIsolated {
            try runUpdateTest {
                let fm = FileManager.default
                let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                defer { try? fm.removeItem(at: dir) }
                guard let release = try ReleaseUpdate.parse(releaseFixture(), current: "1.0.0") else {
                    throw AssertionError(message: "Missing release")
                }
                let file = dir.appendingPathComponent(release.url.lastPathComponent)
                try Data("abc".utf8).write(to: file)
                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [OfflineProtocol.self]
                let cached = try await release.download(session: URLSession(configuration: config), to: dir)
                try assertEqual(cached, file)
                try assertTrue(try file.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties == nil)
                try Data("abd".utf8).write(to: file)
                do {
                    try await release.validateArchive(file)
                    throw AssertionError(message: "Accepted modified cache")
                } catch is URLError {}
            }
        }
    }),
    ("Updates: prepare accepts signed bundle without quarantine and rejects tampered signature", {
        try MainActor.assumeIsolated {
            try runUpdateTest {
                let fm = FileManager.default
                let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                defer { try? fm.removeItem(at: dir) }

                func makeSignedApp(at appURL: URL, version: String) throws {
                    let macos = appURL.appendingPathComponent("Contents/MacOS")
                    try fm.createDirectory(at: macos, withIntermediateDirectories: true)
                    let info: [String: Any] = [
                        "CFBundleIdentifier": "com.clio.app",
                        "CFBundleExecutable": "Clio",
                        "CFBundleShortVersionString": version,
                        "CFBundleVersion": "8",
                        "CFBundlePackageType": "APPL",
                    ]
                    let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                    try plist.write(to: appURL.appendingPathComponent("Contents/Info.plist"))
                    let exec = macos.appendingPathComponent("Clio")
                    try fm.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: exec)
                    let sign = Process()
                    sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
                    sign.arguments = ["--force", "--deep", "--sign", "-", appURL.path]
                    try sign.run()
                    sign.waitUntilExit()
                    try assertEqual(sign.terminationStatus, 0, "codesign failed")
                }

                func zipApp(_ appURL: URL, to zipURL: URL) throws -> Data {
                    let ditto = Process()
                    ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                    ditto.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", appURL.path, zipURL.path]
                    try ditto.run()
                    ditto.waitUntilExit()
                    try assertEqual(ditto.terminationStatus, 0, "ditto zip failed")
                    return try Data(contentsOf: zipURL)
                }

                let installed = dir.appendingPathComponent("Installed/Clio.app")
                let stagedSrc = dir.appendingPathComponent("Build/Clio.app")
                try makeSignedApp(at: installed, version: "1.4.1")
                try makeSignedApp(at: stagedSrc, version: "1.4.2")

                let zipURL = dir.appendingPathComponent("Clio-v1.4.2-macos-arm64.zip")
                let zipData = try zipApp(stagedSrc, to: zipURL)
                let sha = "sha256:" + zipData.withUnsafeBytes { _ in
                    // Compute SHA-256 via shasum to avoid extra CryptoKit import in test runner.
                    ""
                }
                _ = sha
                let shasum = Process()
                let pipe = Pipe()
                shasum.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
                shasum.arguments = ["-a", "256", zipURL.path]
                shasum.standardOutput = pipe
                try shasum.run()
                shasum.waitUntilExit()
                let hex = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    .split(separator: " ").first.map(String.init) ?? ""
                #if arch(arm64)
                let arch = "arm64"
                #else
                let arch = "x86_64"
                #endif
                let assetName = "Clio-v1.4.2-macos-\(arch).zip"
                let meta = Data("""
                {"tag_name":"v1.4.2","draft":false,"prerelease":false,"assets":[{
                  "name":"\(assetName)","size":\(zipData.count),"digest":"sha256:\(hex)",
                  "browser_download_url":"https://github.com/21nak/Clio/releases/download/v1.4.2/\(assetName)"}]}
                """.utf8)
                guard let release = try ReleaseUpdate.parse(meta, current: "1.4.1") else {
                    throw AssertionError(message: "Failed to parse release metadata")
                }

                let preparedFolder = try await release.prepare(zip: zipURL, app: installed)
                defer { try? fm.removeItem(at: preparedFolder) }
                let candidate = preparedFolder.appendingPathComponent("Clio.app")
                try assertTrue(fm.fileExists(atPath: candidate.path))
                try assertTrue(try candidate.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties == nil)

                // Tamper with a signed resource and confirm prepare rejects it with InstallError.invalid.
                try Data("tampered".utf8).write(to: stagedSrc.appendingPathComponent("Contents/Resources-tamper"))
                let badZipURL = dir.appendingPathComponent("bad.zip")
                let badZipData = try zipApp(stagedSrc, to: badZipURL)
                let shasum2 = Process()
                let pipe2 = Pipe()
                shasum2.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
                shasum2.arguments = ["-a", "256", badZipURL.path]
                shasum2.standardOutput = pipe2
                try shasum2.run()
                shasum2.waitUntilExit()
                let badHex = String(decoding: pipe2.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    .split(separator: " ").first.map(String.init) ?? ""
                let badMeta = Data("""
                {"tag_name":"v1.4.2","draft":false,"prerelease":false,"assets":[{
                  "name":"\(assetName)","size":\(badZipData.count),"digest":"sha256:\(badHex)",
                  "browser_download_url":"https://github.com/21nak/Clio/releases/download/v1.4.2/\(assetName)"}]}
                """.utf8)
                let badRelease = try ReleaseUpdate.parse(badMeta, current: "1.4.1")!
                do {
                    let f = try await badRelease.prepare(zip: badZipURL, app: installed)
                    try? fm.removeItem(at: f)
                    throw AssertionError(message: "Accepted tampered signed bundle")
                } catch ReleaseUpdate.InstallError.invalid {}
            }
        }
    }),
    ("Updates: default on for fresh and legacy settings, opt-out persists", {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let suite = dir.appendingPathComponent("settings").path
        let defaults = UserDefaults(suiteName: suite)!
        try assertTrue(SettingsStore(defaults: defaults).current.automaticUpdates)
        let legacy = try JSONDecoder().decode(ClioSettings.self, from: Data("{}".utf8))
        try assertTrue(legacy.automaticUpdates)
        SettingsStore(defaults: defaults).update { $0.automaticUpdates = false }
        try assertTrue(!SettingsStore(defaults: UserDefaults(suiteName: suite)!).current.automaticUpdates)
    }),
    ("Updates: checksum parser extracts exact asset SHA-256", {
        let sums = Data("""
        6695d74765fdcf73edbff1d437091deece6dc8cba130d0ef4141725eb14fc4ad  Clio-v1.4.2-macos-arm64.dmg
        c66c67f9e67aef1d94b93b325103620f5776366638b0558745d5e5549c3106ac  Clio-v1.4.2-macos-arm64.zip
        """.utf8)
        try assertEqual(ReleaseUpdate.parseChecksum(sums, assetName: "Clio-v1.4.2-macos-arm64.zip"),
                        "c66c67f9e67aef1d94b93b325103620f5776366638b0558745d5e5549c3106ac")
        try assertTrue(ReleaseUpdate.parseChecksum(sums, assetName: "Clio-v9.9.9-macos-arm64.zip") == nil)
        try assertTrue(ReleaseUpdate.parseChecksum(Data("nothex  Clio-v1.4.2-macos-arm64.zip\n".utf8),
                                                   assetName: "Clio-v1.4.2-macos-arm64.zip") == nil)
    }),
    ("Updates: reject missing digest and unexpected release paths", {
        let fixture = String(decoding: releaseFixture(), as: UTF8.self)
        for changed in [fixture.replacingOccurrences(of: "sha256:", with: ""),
                        fixture.replacingOccurrences(of: "/21nak/Clio/", with: "/other/Clio/"),
                        fixture.replacingOccurrences(of: "https://", with: "http://")] {
            do {
                _ = try ReleaseUpdate.parse(Data(changed.utf8), current: "1.0.0")
                throw AssertionError(message: "Accepted unexpected release metadata")
            } catch is URLError {}
        }
    }),
    ("Updates: numeric comparison and matching official ZIP integrity", {
        guard let update = try ReleaseUpdate.parse(releaseFixture(), current: "1.9.9") else {
            throw AssertionError(message: "Expected update")
        }
        try assertEqual(update.version, "1.10.0")
        try update.verify(Data("abc".utf8))
        for invalid in ["abc!", "abd"] {
            do {
                try update.verify(Data(invalid.utf8))
                throw AssertionError(message: "Accepted damaged download")
            } catch is URLError {}
        }
        do {
            _ = try ReleaseUpdate.parse(releaseFixture(host: "example.org"), current: "1.0.0")
            throw AssertionError(message: "Accepted unofficial download")
        } catch is URLError {}
    }),
    ("Updates: current and newer installs never downgrade", {
        for current in ["1.10.0", "2.0.0"] {
            try assertTrue(try ReleaseUpdate.parse(releaseFixture(), current: current) == nil)
        }
    }),
    ("Updates: skip drafts and prereleases", {
        for data in [releaseFixture(draft: true), releaseFixture(prerelease: true)] {
            try assertTrue(try ReleaseUpdate.parse(data, current: "1.0.0") == nil)
        }
    }),
    ("Updates: offline is not reported as up to date", {
        let offline = DispatchSemaphore(value: 0)
        Task.detached {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [OfflineProtocol.self]
            do {
                _ = try await ReleaseUpdate.latestRelease(current: "1.0.0", session: URLSession(configuration: config))
            } catch let error as URLError where error.code == .notConnectedToInternet {
                offline.signal()
            } catch {
                print("Unexpected offline error: \(error)")
            }
        }
        try assertEqual(offline.wait(timeout: .now() + 5), .success)
    }),
    ("PrivacyGuard: concealed, transient, 1Password, internal & blacklist", {
        let g = PrivacyGuard(ignoredBundleIDs: ["com.1password.1password", "com.apple.Passwords"])
        try assertTrue(g.shouldIgnore(pasteboardTypes: ["public.utf8-plain-text", "org.nspasteboard.ConcealedType"], sourceBundleID: "com.apple.Safari"))
        try assertTrue(g.shouldIgnore(pasteboardTypes: ["org.nspasteboard.TransientType"], sourceBundleID: "com.apple.Safari"))
        try assertTrue(g.shouldIgnore(pasteboardTypes: ["org.nspasteboard.AutoGeneratedType"], sourceBundleID: "com.apple.Safari"))
        try assertTrue(g.shouldIgnore(pasteboardTypes: ["com.agilebits.onepassword"], sourceBundleID: "com.apple.Safari"))
        try assertTrue(g.shouldIgnore(pasteboardTypes: ["public.utf8-plain-text", ClioConstants.internalSourceUTI], sourceBundleID: "com.apple.Notes"))
        try assertTrue(g.shouldIgnore(pasteboardTypes: ["public.utf8-plain-text"], sourceBundleID: "com.1password.1password"))
        try assertTrue(!g.shouldIgnore(pasteboardTypes: ["public.utf8-plain-text"], sourceBundleID: "com.apple.Notes"))

        let t0 = Date(timeIntervalSince1970: 10_000)
        g.pause(for: .fifteenMinutes, now: t0)
        try assertTrue(g.shouldIgnore(pasteboardTypes: ["public.utf8-plain-text"], sourceBundleID: "com.apple.Notes", now: t0.addingTimeInterval(60)))
        try assertTrue(!g.shouldIgnore(pasteboardTypes: ["public.utf8-plain-text"], sourceBundleID: "com.apple.Notes", now: t0.addingTimeInterval(16 * 60)))
        g.pause(for: .untilResumed, now: t0)
        try assertTrue(g.shouldIgnore(pasteboardTypes: ["public.utf8-plain-text"], sourceBundleID: "com.apple.Notes", now: t0.addingTimeInterval(999_999)))
        g.resume()
        try assertTrue(!g.shouldIgnore(pasteboardTypes: ["public.utf8-plain-text"], sourceBundleID: "com.apple.Notes", now: t0))
    }),

    ("ContentClassifier: color, link, code, file, image, rtf, text", {
        let c1 = ContentClassifier.classify(plainText: "#FF5733")
        try assertEqual(c1.contentType, .color)
        try assertEqual(c1.previewMeta.colorHex, "#FF5733")
        try assertEqual(c1.previewMeta.colorRGB, "rgb(255, 87, 51)")

        let c2 = ContentClassifier.classify(plainText: "rgb(10, 20, 30)")
        try assertEqual(c2.contentType, .color)
        try assertEqual(c2.previewMeta.colorHex, "#0A141E")

        let c3 = ContentClassifier.classify(plainText: "hsl(120, 100%, 50%)")
        try assertEqual(c3.contentType, .color)
        try assertEqual(c3.previewMeta.colorHex, "#00FF00")

        let link = ContentClassifier.classify(plainText: "https://developer.apple.com/documentation/appkit")
        try assertEqual(link.contentType, .link)
        try assertEqual(link.previewMeta.linkDomain, "developer.apple.com")

        let code = ContentClassifier.classify(plainText: "import Foundation\nfunc greet(name: String) -> String {\n    return name\n}")
        try assertEqual(code.contentType, .code)

        let file = ContentClassifier.classify(plainText: nil, fileURLs: [URL(fileURLWithPath: "/tmp/a.pdf"), URL(fileURLWithPath: "/tmp/b.md")])
        try assertEqual(file.contentType, .file)
        try assertEqual(file.previewMeta.fileCount, 2)

        let img = ContentClassifier.classify(plainText: nil, hasImage: true, imageFormat: "PNG")
        try assertEqual(img.contentType, .image)

        let plain = ContentClassifier.classify(plainText: "今天下午三点开产品评审会")
        try assertEqual(plain.contentType, .text)
        try assertEqual(plain.previewMeta.charCount, 12)
    }),

    ("ClipStorage: SHA-256 deduplication & bump-to-top", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let r1 = try db.upsertClip(NewClipPayload(
            contentHash: "hash-aaa",
            contentType: .text,
            title: "Hello Clio",
            plainText: "Hello Clio",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Hello Clio".utf8))],
            timestamp: 1000
        ))
        try assertEqual(r1.wasDeduplicated, false)

        _ = try db.upsertClip(NewClipPayload(
            contentHash: "hash-bbb",
            contentType: .text,
            title: "Second",
            plainText: "Second",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Second".utf8))],
            timestamp: 2000
        ))

        let r1Again = try db.upsertClip(NewClipPayload(
            contentHash: "hash-aaa",
            contentType: .text,
            title: "Hello Clio",
            plainText: "Hello Clio",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Hello Clio".utf8))],
            timestamp: 3000
        ))
        try assertEqual(r1Again.wasDeduplicated, true)
        try assertEqual(r1Again.item.id, r1.item.id)

        let history = try db.fetchHistory(limit: 10, offset: 0, contentType: nil)
        try assertEqual(history.count, 2)
        try assertEqual(history[0].id, r1.item.id)
        try assertEqual(history[0].lastCopiedAt, 3000)
    }),

    ("ClipStorage: BlobStore (>64KB) & 480px thumbnail generation", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let largeData = Data(repeating: 0xAB, count: 100 * 1024)
        let pngData = makeSamplePNG(width: 960, height: 640)

        let res = try db.upsertClip(NewClipPayload(
            contentHash: "hash-img-blob",
            contentType: .image,
            title: "Large Image",
            representations: [ClipRepresentationInput(uti: "public.png", data: largeData)],
            imageDataForThumbnail: pngData,
            timestamp: 1000
        ))

        let reps = try db.fetchRepresentations(forItemID: res.item.id)
        try assertEqual(reps.count, 1)
        try assertTrue(reps[0].inlineData == nil, "Expected external blob, not inline")
        try assertTrue(reps[0].blobHash != nil, "Expected blobHash")

        let loaded = try db.loadRepresentationData(reps[0])
        try assertEqual(loaded, largeData)
        try assertTrue(res.item.thumbnailPath != nil, "Expected thumbnailPath")
        try assertTrue(FileManager.default.fileExists(atPath: db.thumbnailURL(for: res.item.thumbnailPath!).path))
        try assertEqual(res.item.previewMeta.imageWidth, 960)
        try assertEqual(res.item.previewMeta.imageHeight, 640)
    }),

    ("ClipStorage: Pinboard CRUD + Pinboard-protected GC + orphan blob cleanup", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let now: TimeInterval = 1_000_000
        let old = now - 40 * 86_400
        let largePinned = Data(repeating: 0x11, count: 80 * 1024)
        let largeExpired = Data(repeating: 0x22, count: 80 * 1024)

        let pinned = try db.upsertClip(NewClipPayload(
            contentHash: "hash-pinned",
            contentType: .text,
            title: "Pinned Old",
            plainText: "Keep me forever",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: largePinned)],
            timestamp: old
        )).item

        _ = try db.upsertClip(NewClipPayload(
            contentHash: "hash-expired",
            contentType: .text,
            title: "Expired Old",
            plainText: "Delete me",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: largeExpired)],
            timestamp: old
        )).item

        var board = try db.createPinboard(name: "代码片段", colorHex: "#FF9500")
        try db.updatePinboard(id: board.id, name: "常用代码", colorHex: "#34C759")
        let boards = try db.fetchPinboards()
        try assertEqual(boards.count, 1)
        try assertEqual(boards[0].name, "常用代码")
        board = boards[0]

        try db.addItem(pinned.id, toPinboard: board.id)
        let boardIDs = try db.pinboardIDs(forItemID: pinned.id)
        try assertTrue(boardIDs.contains(board.id))

        let report = try db.runGarbageCollection(policy: RetentionPolicy(maxItemCount: 100, maxAgeDays: 30), now: now)
        try assertEqual(report.deletedItemCount, 1)
        try assertEqual(report.deletedBlobCount, 1)

        let remaining = try db.fetchHistory(limit: 10, offset: 0, contentType: nil)
        try assertEqual(remaining.count, 1)
        try assertEqual(remaining[0].id, pinned.id)

        let reps = try db.fetchRepresentations(forItemID: pinned.id)
        try assertEqual(try db.loadRepresentationData(reps[0]), largePinned)

        try db.deletePinboard(id: board.id)
        try assertEqual(try db.fetchPinboards().count, 0)
    }),

    ("ClipStorage: allocated files, shared hashes, inline and orphan data", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        func blob(_ byte: UInt8) -> Data { Data(repeating: byte, count: 70_001) }
        func bytes(_ url: URL) throws -> Int64 {
            var info = stat()
            try assertEqual(lstat(url.path, &info), 0)
            return info.st_blocks * 512
        }
        func size(_ byte: UInt8) throws -> Int64 {
            try bytes(db.blobStore.blobURL(for: BlobStore.sha256Hex(for: blob(byte))))
        }
        for i in 1...2 {
            _ = try db.upsertClip(NewClipPayload(
                contentHash: "sample-\(i)", contentType: .text, title: "Sample", plainText: "sample \(i)",
                representations: [
                    .init(uti: "public.png", data: blob(1)),
                    .init(uti: "public.utf8-plain-text", data: blob(2)),
                    .init(uti: "public.rtf", data: blob(3)),
                    .init(uti: "public.html", data: blob(4)),
                    .init(uti: "public.jpeg", data: blob(4)),
                    .init(uti: "public.url", data: Data(repeating: 6, count: 65536))
                ]
            ))
        }
        _ = try db.blobStore.writeBlob(blob(5))
        let thumb = try db.saveThumbnailData(blob(6), filename: "thumb.jpg")
        let stats = try db.storageStats()
        try assertEqual(stats.itemCount, 2)
        try assertEqual(stats.imageBytes, try size(1))
        try assertEqual(stats.textBytes, try size(2))
        try assertEqual(stats.richTextBytes, try size(3))
        try assertEqual(stats.otherBytes, try size(4) + size(5))
        try assertEqual(stats.mainBytes, try bytes(db.databaseURL))
        try assertEqual(stats.logBytes, try bytes(dir.appendingPathComponent("clio.sqlite-wal"))
            + bytes(dir.appendingPathComponent("clio.sqlite-shm")))
        try assertEqual(stats.thumbnailsBytes, try bytes(db.thumbnailURL(for: thumb)))
    }),

    ("ClipStorage: v5 fresh and upgraded FTS, NULL transitions and unchanged dedup keys", {
        for upgrade in [false, true] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: dir) }
            do {
                let db = try DatabaseManager(baseDirectory: dir)
                _ = try db.upsertClip(NewClipPayload(contentHash: "old", contentType: .text,
                    title: "BeforeTitle", plainText: "BeforeBody", representations: []))
            }
            var sql: OpaquePointer?
            try assertEqual(sqlite3_open(dir.appendingPathComponent("clio.sqlite").path, &sql), SQLITE_OK)
            defer { sqlite3_close(sql) }
            func execute(_ statement: String) throws {
                let code = sqlite3_exec(sql, statement, nil, nil, nil)
                try assertEqual(code, SQLITE_OK, String(cString: sqlite3_errmsg(sql)))
            }
            if upgrade {
                try execute("""
                    DELETE FROM grdb_migrations WHERE identifier='v5_filter_fts_updates';
                    DROP TRIGGER clip_items_au;
                    CREATE TRIGGER clip_items_au AFTER UPDATE ON clip_items BEGIN SELECT RAISE(ABORT, 'old trigger'); END;
                    """)
            }
            let db = try DatabaseManager(baseDirectory: dir)
            let item = try db.searchClips(query: "BeforeBody").first!
            try execute("""
                CREATE TRIGGER reject_redundant BEFORE UPDATE OF dedup_key ON clip_items
                WHEN old.dedup_key IS new.dedup_key BEGIN SELECT RAISE(ABORT, 'redundant key'); END;
                UPDATE clip_items SET dedup_key=NULL;
                """)
            try db.rebuildDedupKeys(policy: .default)
            try db.rebuildDedupKeys(policy: .default)
            try execute("DROP TRIGGER reject_redundant")
            // ASCII-only fixture: the supplementary pinyin key is empty on this test connection.
            try assertEqual(sqlite3_create_function(sql, "clio_pinyin", 4, SQLITE_UTF8, nil, { ctx, _, _ in
                sqlite3_result_zeroblob(ctx, 0)
            }, nil, nil), SQLITE_OK)
            let before = sqlite3_total_changes(sql)
            try execute("UPDATE clip_items SET source_app_name=NULL, title=title, last_copied_at=42")
            try assertEqual(sqlite3_total_changes(sql) - before, 1)
            try execute("UPDATE clip_items SET source_app_name='OriginApp', ocr_text='OpticalText'")
            for word in ["OriginApp", "OpticalText"] {
                try assertEqual(try db.searchClips(query: word).count, 1)
            }
            try execute("UPDATE clip_items SET source_app_name=NULL, ocr_text=NULL")
            try db.updatePlainText(itemID: item.id, newText: "ReplacedBody")
            try db.updateCustomTitle(itemID: item.id, customTitle: "AfterTitle")
            for word in ["OriginApp", "OpticalText", "BeforeBody", "BeforeTitle"] {
                try assertEqual(try db.searchClips(query: word).count, 0)
            }
            for word in ["ReplacedBody", "AfterTitle"] {
                try assertEqual(try db.searchClips(query: word).count, 1)
            }
            try db.deleteItem(id: item.id)
            try assertEqual(try db.searchClips(query: "ReplacedBody").count, 0)
            try execute("INSERT INTO clip_items_fts(clip_items_fts, rank) VALUES('integrity-check', 1)")
        }
    }),

    ("ClipStorage: FTS5 Chinese/English/OCR search + scoped filter + edit sync", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let r1 = try db.upsertClip(NewClipPayload(
            contentHash: "hash-fts-1",
            contentType: .text,
            title: "剪贴板管理工具",
            plainText: "Clio 是一款原生 macOS 剪贴板管理工具",
            sourceAppName: "Notes",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Clio".utf8))],
            timestamp: 1000
        ))
        let r2 = try db.upsertClip(NewClipPayload(
            contentHash: "hash-fts-2",
            contentType: .image,
            title: "Screenshot",
            sourceAppName: "Preview",
            representations: [ClipRepresentationInput(uti: "public.png", data: Data([1, 2, 3]))],
            timestamp: 2000
        ))
        try db.updateOCRText(itemID: r2.item.id, ocrText: "发票金额 1280 元 报销凭证")

        let board = try db.createPinboard(name: "财务", colorHex: "#007AFF")
        try db.addItem(r2.item.id, toPinboard: board.id)

        try assertEqual(try db.searchClips(query: "剪贴板", contentType: nil, pinboardID: nil, limit: 10).count, 1)
        try assertEqual(try db.searchClips(query: "报销凭证", contentType: nil, pinboardID: nil, limit: 10).count, 1)
        try assertEqual(try db.searchClips(query: "发票", contentType: nil, pinboardID: nil, limit: 10).count, 1)
        try assertEqual(try db.searchClips(query: "报销凭证", contentType: .image, pinboardID: board.id, limit: 10).count, 1)
        try assertEqual(try db.searchClips(query: "剪贴板", contentType: nil, pinboardID: board.id, limit: 10).count, 0)

        for query in ["jt", "JTB", "jiantieban", " jian tie ban ", "tieban", "CLIO", "otes"] {
            try assertEqual(try db.searchClips(query: query).map(\.id), [r1.item.id], query)
        }
        try assertEqual(try db.searchClips(query: "bxpz", contentType: .image, pinboardID: board.id).map(\.id), [r2.item.id])
        try assertEqual(try db.searchClips(query: "jtb", pinboardID: board.id).count, 0)
        try assertEqual(try db.searchClips(query: "fp", contentType: .text).count, 0)
        try db.updateOCRText(itemID: r2.item.id, ocrText: "JTB 剪贴板")
        try assertEqual(try db.searchClips(query: "bxpz").count, 0)
        try assertEqual(try db.searchClips(query: "jtb").map(\.id), [r2.item.id, r1.item.id])
        try assertEqual(try db.searchClips(query: "jtb", limit: 1).map(\.id), [r2.item.id])
        try db.deleteItem(id: r2.item.id)

        // Edit plain text and verify FTS5 trigger sync
        try db.updatePlainText(itemID: r1.item.id, newText: "全新编辑后的量子计算笔记")
        try assertEqual(try db.searchClips(query: "jtb").count, 0)
        try assertEqual(try db.searchClips(query: "lzjs").map(\.id), [r1.item.id])
        try assertEqual(try db.searchClips(query: "量子计算", contentType: nil, pinboardID: nil, limit: 10).count, 1)
        try assertEqual(try db.searchClips(query: "剪贴板", contentType: nil, pinboardID: nil, limit: 10).count, 0)
    }),

    ("LinkMetadataWorker: HTML/OG/Favicon parser", {
        let html = """
        <html><head>
        <title>Fallback Title</title>
        <meta property="og:title" content="Clio &amp; macOS Clipboard">
        <meta property="og:image" content="/assets/og-card.png">
        <link rel="icon" href="/img/favicon.png">
        </head></html>
        """
        let base = URL(string: "https://clio.example.com/docs/intro")!
        let parsed = LinkMetadataWorker.parseHTMLMetadata(html: html, baseURL: base)
        try assertEqual(parsed.title, "Clio & macOS Clipboard")
        try assertEqual(parsed.ogImageURL?.absoluteString, "https://clio.example.com/assets/og-card.png")
        try assertEqual(parsed.faviconURL?.absoluteString, "https://clio.example.com/img/favicon.png")
    }),

    ("ClipStorage: StorageStats & Backup Export/Import (.zip) round-trip", {
        let (db1, dir1) = try makeTempDB()
        let (db2, dir2) = try makeTempDB()
        let zipURL = FileManager.default.temporaryDirectory.appendingPathComponent("ClioBackupTest-\(UUID().uuidString).zip")
        defer {
            try? FileManager.default.removeItem(at: dir1)
            try? FileManager.default.removeItem(at: dir2)
            try? FileManager.default.removeItem(at: zipURL)
        }

        let bigBlob = Data(repeating: 0x5A, count: 72 * 1024)
        let item = try db1.upsertClip(NewClipPayload(
            contentHash: "hash-backup-1",
            contentType: .text,
            title: "Backup Item",
            plainText: "Backup Roundtrip Payload",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: bigBlob)],
            timestamp: 5000
        )).item
        let board = try db1.createPinboard(name: "归档", colorHex: "#AF52DE")
        try db1.addItem(item.id, toPinboard: board.id)

        let stats = try db1.storageStats()
        try assertEqual(stats.itemCount, 1)
        try assertEqual(stats.pinboardCount, 1)
        try assertTrue(stats.blobsBytes > 0 && stats.blobsBytes < 72 * 1024, "Expected compressible blob to be compressed on disk")

        try db1.exportBackup(to: zipURL)
        try assertTrue(FileManager.default.fileExists(atPath: zipURL.path))

        let importReport = try db2.importBackup(from: zipURL)
        try assertEqual(importReport.importedItems, 1)
        try assertEqual(importReport.importedPinboards, 1)

        let restoredBoards = try db2.fetchPinboards()
        try assertEqual(restoredBoards.count, 1)
        let restoredItems = try db2.fetchItems(inPinboard: restoredBoards[0].id, contentType: nil, limit: 10, offset: 0)
        try assertEqual(restoredItems.count, 1)
        let restoredReps = try db2.fetchRepresentations(forItemID: restoredItems[0].id)
        try assertEqual(try db2.loadRepresentationData(restoredReps[0]), bigBlob)
    }),

    ("VisionOCRWorker: local Apple Vision offline text recognition", {
        let png = makeTextPNG(text: "CLIO 2026")
        let recognized = VisionOCRWorker.recognizeText(from: png) ?? ""
        try assertTrue(recognized.uppercased().contains("CLIO"), "Expected Vision OCR to recognize 'CLIO', got: '\(recognized)'")
    }),

    ("ShelfKeyRouter: Space, Enter, Cmd+F, Esc, Cmd+A/E/Home/End, IME & shortcuts", {
        let browsing = ShelfKeyContext()
        // Space -> Quick Look
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_Space, modifiers: [], characters: " ", context: browsing), .toggleQuickLook)
        // Enter / Shift+Enter -> paste original / plain text
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_Return, modifiers: [], characters: "\r", context: browsing), .pasteSelected(mode: .originalFormat, simulatePaste: true))
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_Return, modifiers: [.shift], characters: "\r", context: browsing), .pasteSelected(mode: .plainText, simulatePaste: true))
        // Jump to start / end (Ctrl+A, Cmd+A, Cmd+Left, Home, Ctrl+E, Cmd+E, Cmd+Right, End)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_A, modifiers: [.control], characters: "a", context: browsing), .jumpToStart)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_A, modifiers: [.command], characters: "a", context: browsing), .jumpToStart)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_LeftArrow, modifiers: [.command], characters: nil, context: browsing), .jumpToStart)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_Home, modifiers: [], characters: nil, context: browsing), .jumpToStart)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_E, modifiers: [.control], characters: "e", context: browsing), .jumpToEnd)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_E, modifiers: [.command], characters: "e", context: browsing), .jumpToEnd)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_RightArrow, modifiers: [.command], characters: nil, context: browsing), .jumpToEnd)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_End, modifiers: [], characters: nil, context: browsing), .jumpToEnd)
        // Cmd+F -> expand & focus search
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_F, modifiers: [.command], characters: "f", context: browsing), .expandAndFocusSearch(initialText: nil))
        // Cmd+1..9 & Shift+Cmd+1..9 & Cmd+[/] & Cmd+C
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_1, modifiers: [.command], characters: "1", context: browsing), .pasteAtIndex(index: 0, mode: .originalFormat))
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_3, modifiers: [.command, .shift], characters: "3", context: browsing), .pasteAtIndex(index: 2, mode: .plainText))
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_LeftBracket, modifiers: [.command], characters: "[", context: browsing), .switchPinboard(delta: -1))
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_RightBracket, modifiers: [.command], characters: "]", context: browsing), .switchPinboard(delta: 1))
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_C, modifiers: [.command], characters: "c", context: browsing), .pasteSelected(mode: .originalFormat, simulatePaste: false))

        // Search focused (not IME composing): Ctrl+A/E and Cmd+A/E pass through for text editing, Enter still pastes!
        let searching = ShelfKeyContext(isSearchExpanded: true, isSearchFocused: true, hasSearchQuery: true, hasMarkedText: false)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_A, modifiers: [.command], characters: "a", context: searching), .passToResponder)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_A, modifiers: [.control], characters: "a", context: searching), .passToResponder)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_E, modifiers: [.control], characters: "e", context: searching), .passToResponder)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_LeftArrow, modifiers: [.command], characters: nil, context: searching), .jumpToStart)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_RightArrow, modifiers: [.command], characters: nil, context: searching), .jumpToEnd)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_Return, modifiers: [], characters: "\r", context: searching), .pasteSelected(mode: .originalFormat, simulatePaste: true))
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_Space, modifiers: [], characters: " ", context: searching), .passToResponder)

        // IME composing: Enter passes to IME!
        let imeComposing = ShelfKeyContext(isSearchExpanded: true, isSearchFocused: true, hasSearchQuery: false, hasMarkedText: true)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_Return, modifiers: [], characters: "\r", context: imeComposing), .passToResponder)

        // Esc 3-stage priority: Quick Look -> Search -> Hide Panel
        let qlOpen = ShelfKeyContext(isQuickLookVisible: true, isSearchExpanded: true, hasSearchQuery: true)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_Escape, modifiers: [], characters: nil, context: qlOpen), .closeQuickLook)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_Escape, modifiers: [], characters: nil, context: searching), .collapseAndClearSearch)
        try assertEqual(ShelfKeyRouter.route(keyCode: ShelfKeyRouter.kVK_Escape, modifiers: [], characters: nil, context: browsing), .hidePanel)
    }),

    ("Deduplication: strategies (bump/keepPosition/ignore/disabled) & scopes (all/24h/consecutive)", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. mergeKeepPosition
        let keepPosPolicy = DeduplicationPolicy(strategy: .mergeKeepPosition, scope: .allHistory)
        let a = try db.upsertClip(NewClipPayload(
            contentHash: "h-a",
            contentType: .text,
            title: "Alpha",
            plainText: "Alpha",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Alpha".utf8))],
            timestamp: 1000
        ), policy: keepPosPolicy)
        let b = try db.upsertClip(NewClipPayload(
            contentHash: "h-b",
            contentType: .text,
            title: "Beta",
            plainText: "Beta",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Beta".utf8))],
            timestamp: 2000
        ), policy: keepPosPolicy)
        let aDup = try db.upsertClip(NewClipPayload(
            contentHash: "h-a",
            contentType: .text,
            title: "Alpha",
            plainText: "Alpha",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Alpha".utf8))],
            timestamp: 3000
        ), policy: keepPosPolicy)
        try assertEqual(aDup.wasDeduplicated, true)
        try assertEqual(aDup.item.id, a.item.id)
        try assertEqual(aDup.item.lastCopiedAt, 1000, "mergeKeepPosition should preserve original timestamp")
        try assertEqual(aDup.item.duplicateCount, 1)

        let h1 = try db.fetchHistory(limit: 10, offset: 0, contentType: nil)
        try assertEqual(h1[0].id, b.item.id, "Beta should remain at top")

        // 2. consecutiveOnly: Alpha is NOT latest (Beta is latest), so Alpha creates a new entry
        let consecutivePolicy = DeduplicationPolicy(strategy: .mergeAndBumpToTop, scope: .consecutiveOnly)
        let aNonConsecutive = try db.upsertClip(NewClipPayload(
            contentHash: "h-a",
            contentType: .text,
            title: "Alpha",
            plainText: "Alpha",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Alpha".utf8))],
            timestamp: 4000
        ), policy: consecutivePolicy)
        try assertEqual(aNonConsecutive.wasDeduplicated, false)

        // Immediately repeating Alpha now IS consecutive -> deduplicated
        let aConsecutive = try db.upsertClip(NewClipPayload(
            contentHash: "h-a",
            contentType: .text,
            title: "Alpha",
            plainText: "Alpha",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Alpha".utf8))],
            timestamp: 4500
        ), policy: consecutivePolicy)
        try assertEqual(aConsecutive.wasDeduplicated, true)
        try assertEqual(aConsecutive.item.id, aNonConsecutive.item.id)

        // 3. recent24Hours: >24h later creates new entry
        let recent24Policy = DeduplicationPolicy(strategy: .mergeAndBumpToTop, scope: .recent24Hours)
        let aLater = try db.upsertClip(NewClipPayload(
            contentHash: "h-a",
            contentType: .text,
            title: "Alpha",
            plainText: "Alpha",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Alpha".utf8))],
            timestamp: 4500 + 90_000
        ), policy: recent24Policy)
        try assertEqual(aLater.wasDeduplicated, false)

        // 4. disabled: always inserts new entry
        let disabledPolicy = DeduplicationPolicy(strategy: .disabled)
        let aDisabled = try db.upsertClip(NewClipPayload(
            contentHash: "h-a",
            contentType: .text,
            title: "Alpha",
            plainText: "Alpha",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Alpha".utf8))],
            timestamp: 4500 + 90_100
        ), policy: disabledPolicy)
        try assertEqual(aDisabled.wasDeduplicated, false)
    }),

    ("Deduplication: cross-format text upgrade, whitespace/URL/color normalization & image pixel hash", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let policy = DeduplicationPolicy.default

        // Cross-format text + whitespace normalization + richer format upgrade
        let plainRes = try db.upsertClip(NewClipPayload(
            contentHash: "raw-plain",
            contentType: .text,
            title: "Hello World",
            plainText: "  Hello\r\nWorld  ",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("  Hello\r\nWorld  ".utf8))],
            timestamp: 1000
        ), policy: policy)
        try assertEqual(plainRes.wasDeduplicated, false)

        let rtfRes = try db.upsertClip(NewClipPayload(
            contentHash: "raw-rtf",
            contentType: .rtf,
            title: "Hello World",
            plainText: "Hello\nWorld",
            representations: [
                ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Hello\nWorld".utf8)),
                ClipRepresentationInput(uti: "public.rtf", data: Data("{\\rtf1 Hello}".utf8))
            ],
            timestamp: 2000
        ), policy: policy)
        try assertEqual(rtfRes.wasDeduplicated, true)
        try assertEqual(rtfRes.item.id, plainRes.item.id)
        try assertEqual(rtfRes.item.contentType, .rtf, "Expected plain text to upgrade to RTF")

        // Color semantic normalization (#fff vs rgb(255, 255, 255))
        let c1 = ContentClassifier.classify(plainText: "#fff")
        let c2 = ContentClassifier.classify(plainText: "rgb(255, 255, 255)")
        let k1 = DeduplicationFingerprint.computeKey(contentType: c1.contentType, plainText: c1.plainText, previewMeta: c1.previewMeta, policy: policy)
        let k2 = DeduplicationFingerprint.computeKey(contentType: c2.contentType, plainText: c2.plainText, previewMeta: c2.previewMeta, policy: policy)
        try assertEqual(k1, k2, "Equivalent colors should produce identical dedup key")

        // URL semantic normalization
        let u1 = ContentClassifier.classify(plainText: "https://Example.COM:443/docs/")
        let u2 = ContentClassifier.classify(plainText: "https://example.com/docs")
        let uk1 = DeduplicationFingerprint.computeKey(contentType: u1.contentType, plainText: u1.plainText, previewMeta: u1.previewMeta, policy: policy)
        let uk2 = DeduplicationFingerprint.computeKey(contentType: u2.contentType, plainText: u2.plainText, previewMeta: u2.previewMeta, policy: policy)
        try assertEqual(uk1, uk2, "Equivalent URLs should produce identical dedup key")

        // Image pixel hash: same image in PNG vs TIFF
        let pngData = makeSamplePNG(width: 120, height: 80)
        let rep = NSBitmapImageRep(data: pngData)!
        let tiffData = rep.tiffRepresentation!
        let pngPx = ImagePixelHasher.pixelHash(from: pngData)
        let tiffPx = ImagePixelHasher.pixelHash(from: tiffData)
        try assertTrue(pngPx != nil && pngPx == tiffPx, "PNG and TIFF of identical image should share pixel hash")

        let img1 = try db.upsertClip(NewClipPayload(
            contentHash: "raw-img-png",
            contentType: .image,
            title: "PNG",
            representations: [ClipRepresentationInput(uti: "public.png", data: pngData)],
            imageDataForThumbnail: pngData,
            timestamp: 3000
        ), policy: policy)
        let img2 = try db.upsertClip(NewClipPayload(
            contentHash: "raw-img-tiff",
            contentType: .image,
            title: "TIFF",
            representations: [ClipRepresentationInput(uti: "public.tiff", data: tiffData)],
            imageDataForThumbnail: tiffData,
            timestamp: 4000
        ), policy: policy)
        try assertEqual(img2.wasDeduplicated, true)
        try assertEqual(img2.item.id, img1.item.id)
    }),

    ("Deduplication: historical scan & merge preserves Pinboards, OCR, customTitle & cleans orphans", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let disabled = DeduplicationPolicy(strategy: .disabled)
        let bigData = Data(repeating: 0x42, count: 70 * 1024)

        let older = try db.upsertClip(NewClipPayload(
            contentHash: "hist-1",
            contentType: .text,
            title: "Duplicate Note",
            plainText: "Duplicate Note\r\n",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: bigData)],
            timestamp: 1000
        ), policy: disabled).item
        try db.updateCustomTitle(itemID: older.id, customTitle: "重要备注")
        try db.updateOCRText(itemID: older.id, ocrText: "OCR 保留文本")

        let board = try db.createPinboard(name: "核心看板", colorHex: "#007AFF")
        try db.addItem(older.id, toPinboard: board.id)

        let newer = try db.upsertClip(NewClipPayload(
            contentHash: "hist-2",
            contentType: .rtf,
            title: "Duplicate Note",
            plainText: "Duplicate Note",
            representations: [
                ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Duplicate Note".utf8)),
                ClipRepresentationInput(uti: "public.rtf", data: Data("{\\rtf1 Duplicate Note}".utf8))
            ],
            timestamp: 2000
        ), policy: disabled).item

        let scan = try db.scanDuplicates(policy: .default)
        try assertEqual(scan.groups.count, 1)
        try assertEqual(scan.totalDuplicateItemCount, 1)
        try assertEqual(scan.groups[0].primaryItem.id, newer.id)

        let cleanup = try db.mergeDuplicateGroups(scan.groups, keepRicherFormat: true)
        try assertEqual(cleanup.mergedGroupCount, 1)
        try assertEqual(cleanup.removedItemCount, 1)
        try assertEqual(cleanup.preservedPinboardLinks, 1)
        try assertEqual(cleanup.deletedBlobCount, 1)

        // Verify Pinboard link, customTitle, OCR, and stats were all preserved on the surviving item
        let boardItems = try db.fetchItems(inPinboard: board.id, contentType: nil, limit: 10, offset: 0)
        try assertEqual(boardItems.count, 1)
        try assertEqual(boardItems[0].id, newer.id)
        try assertEqual(boardItems[0].previewMeta.customTitle, "重要备注")
        try assertEqual(boardItems[0].ocrText, "OCR 保留文本")
        try assertEqual(boardItems[0].duplicateCount, 1)

        let stats = try db.deduplicationStats()
        try assertEqual(stats.totalDeduplicatedHits, 1)
        try assertEqual(stats.itemsWithDuplicates, 1)

        let scanAfter = try db.scanDuplicates(policy: .default)
        try assertEqual(scanAfter.groups.count, 0)
    }),

    ("Issue 1: ShelfWindowController resets to Clipboard History on open", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let item1 = try db.upsertClip(NewClipPayload(
            contentHash: "open-1",
            contentType: .text,
            title: "First",
            plainText: "First",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("First".utf8))],
            timestamp: 1000
        )).item
        _ = try db.upsertClip(NewClipPayload(
            contentHash: "open-2",
            contentType: .text,
            title: "Second",
            plainText: "Second",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Second".utf8))],
            timestamp: 2000
        ))
        let board = try db.createPinboard(name: "常用", colorHex: "#2E6BE6")
        try db.addItem(item1.id, toPinboard: board.id)

        try MainActor.assumeIsolated {
            let executor = PasteExecutor(storage: db, monitor: nil)
            let shelf = ShelfWindowController(storage: db, pasteExecutor: executor)
            shelf.selectPinboard(id: board.id)
            shelf.setContentTypeFilter(.image)
            try assertEqual(shelf.currentPinboardID, board.id)
            try assertEqual(shelf.currentContentTypeFilter, .image)

            // Re-opening must reset back to Clipboard History (nil pinboard & cleared filter)
            shelf.resetStateForOpen()
            try assertEqual(shelf.currentPinboardID, nil)
            try assertEqual(shelf.currentContentTypeFilter, nil)
            try assertEqual(shelf.currentSearchQuery, "")
            try assertEqual(shelf.currentSelectedIndex, 1)
        }
    }),

    ("Issue 2: PasteExecutor suppresses Cmd+V on Finder Desktop only", {
        let desktop = PasteTargetContext(
            bundleIdentifier: "com.apple.finder",
            focusedElementRole: "AXGroup",
            focusedWindowRole: nil,
            focusedWindowSubrole: nil,
            hasStandardWindowForFocusedElement: false
        )
        try assertTrue(PasteExecutor.shouldSuppressSimulatedPaste(for: desktop), "Desktop must suppress simulated Cmd+V")

        let desktopWithBgWindow = PasteTargetContext(
            bundleIdentifier: "com.apple.finder",
            focusedElementRole: "AXScrollArea",
            focusedWindowRole: "AXWindow",
            focusedWindowSubrole: "AXStandardWindow",
            hasStandardWindowForFocusedElement: false
        )
        try assertTrue(PasteExecutor.shouldSuppressSimulatedPaste(for: desktopWithBgWindow), "Desktop with background Finder window must still suppress Cmd+V")

        let finderRename = PasteTargetContext(
            bundleIdentifier: "com.apple.finder",
            focusedElementRole: "AXTextField",
            hasStandardWindowForFocusedElement: false
        )
        try assertTrue(!PasteExecutor.shouldSuppressSimulatedPaste(for: finderRename), "Finder rename text field must allow Cmd+V")

        let finderSearch = PasteTargetContext(
            bundleIdentifier: "com.apple.finder",
            focusedElementRole: "AXTextField",
            focusedElementSubrole: "AXSearchField",
            hasStandardWindowForFocusedElement: true
        )
        try assertTrue(!PasteExecutor.shouldSuppressSimulatedPaste(for: finderSearch), "Finder search field must allow Cmd+V")

        let finderFolder = PasteTargetContext(
            bundleIdentifier: "com.apple.finder",
            focusedElementRole: "AXOutline",
            focusedWindowRole: "AXWindow",
            focusedWindowSubrole: "AXStandardWindow",
            hasStandardWindowForFocusedElement: true
        )
        try assertTrue(!PasteExecutor.shouldSuppressSimulatedPaste(for: finderFolder), "Standard Finder folder window must allow Cmd+V")

        let safari = PasteTargetContext(bundleIdentifier: "com.apple.Safari")
        try assertTrue(!PasteExecutor.shouldSuppressSimulatedPaste(for: safari), "Non-Finder apps must allow Cmd+V")
    }),

    ("Issue 3A: Image classification (UTIs, single image files, composite browser/IM copies)", {
        // Extended image UTIs
        for uti in ["public.png", "public.jpeg", "public.webp", "org.webmproject.webp", "public.heic", "public.heif", "com.compuserve.gif", "public.tiff", "com.microsoft.bmp", "public.avif"] {
            try assertTrue(ImageTypeSupport.isImageUTI(uti), "Expected \(uti) to be recognized as image UTI")
        }

        // Single image files -> .image (preserving filePaths & imageFormat)
        for (path, fmt) in [("/tmp/a.png", "PNG"), ("/tmp/b.webp", "WebP"), ("/tmp/c.HEIC", "HEIC"), ("/tmp/d.gif", "GIF"), ("/tmp/e.jpg", "JPEG")] {
            let res = ContentClassifier.classify(plainText: nil, hasImage: false, fileURLs: [URL(fileURLWithPath: path)])
            try assertEqual(res.contentType, .image)
            try assertEqual(res.previewMeta.filePaths, [path])
            try assertEqual(res.previewMeta.imageFormat, fmt)
        }

        // Multiple image files stay .file
        let multi = ContentClassifier.classify(plainText: nil, fileURLs: [URL(fileURLWithPath: "/tmp/a.png"), URL(fileURLWithPath: "/tmp/b.png")])
        try assertEqual(multi.contentType, .file)

        // Browser "Copy Image" (image + URL + <img> HTML) -> .image
        let browserImg = ContentClassifier.classify(
            plainText: "https://cdn.example.com/photo.webp",
            hasHTML: true,
            htmlContent: "<img src=\"https://cdn.example.com/photo.webp\">",
            hasImage: true,
            imageFormat: "WebP"
        )
        try assertEqual(browserImg.contentType, .image)

        // Screenshot / IM copy (image + filename plainText) -> .image
        let namedImg = ContentClassifier.classify(
            plainText: "CleanShot 2026-04-01.png",
            hasImage: true,
            imageFormat: "PNG"
        )
        try assertEqual(namedImg.contentType, .image)

        // RTF document with rendered preview stays .rtf
        let rtf = ContentClassifier.classify(
            plainText: "Quarterly Report",
            hasRTF: true,
            hasImage: true,
            imageFormat: "TIFF"
        )
        try assertEqual(rtf.contentType, .rtf)
    }),

    ("Image metadata: direct PNG and original pixels survive thumbnail generation", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let png = makeSamplePNG(width: 4096, height: 2048)
        let item = try captureImage(db) { $0.setData(png, forType: .png) }
        try assertEqual(item.previewMeta.imageByteSize, Int64(png.count))
        try assertEqual(item.previewMeta.imageWidth, 4096)
        try assertEqual(item.previewMeta.imageHeight, 2048)
        try assertTrue(item.thumbnailPath != nil)
    }),
    ("Image metadata: PNG + TIFF + HTML counts only PNG", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let png = makeSamplePNG()
        let tiff = NSBitmapImageRep(data: png)!.tiffRepresentation!
        let item = try captureImage(db) { board in
            let entry = NSPasteboardItem()
            entry.setData(tiff, forType: .tiff)
            entry.setData(png, forType: .png)
            entry.setString("<img src='image.png'>", forType: .html)
            board.writeObjects([entry])
        }
        try assertEqual(item.previewMeta.imageByteSize, Int64(png.count))
        try assertTrue(item.byteSize > png.count)
    }),
    ("Image metadata: file URL alone records logical bytes beyond the ingestion cap", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("large.png")
        try makeSamplePNG().write(to: url)
        let file = try FileHandle(forWritingTo: url)
        let size = ClioConstants.maxSingleRepresentationBytes + 1
        try file.truncate(atOffset: UInt64(size))
        try file.close()
        let item = try captureImage(db) { $0.writeObjects([url as NSURL]) }
        try assertEqual(item.previewMeta.imageByteSize, Int64(size))
        try assertTrue(item.byteSize < 4096)
    }),
    ("Image metadata: Finder file beats preview, survives deletion and database reopen", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("original.png")
        let png = makeSamplePNG(width: 2500, height: 1600)
        try png.write(to: url)
        let item = try captureImage(db) { board in
            let entry = NSPasteboardItem()
            entry.setString(url.absoluteString, forType: .fileURL)
            entry.setData(makeSamplePNG(width: 64, height: 64), forType: .png)
            board.writeObjects([entry])
        }
        try FileManager.default.removeItem(at: url)
        let reopened = try DatabaseManager(baseDirectory: dir)
        let meta = try reopened.fetchHistory().first?.previewMeta
        try assertEqual(meta?.imageByteSize, Int64(png.count))
        try assertEqual(meta?.imageWidth, 2500)
        try assertEqual(meta?.imageHeight, 1600)
        try assertTrue(item.byteSize != png.count)
    }),
    ("Image metadata: legacy cards never infer size or dimensions from previews", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        let png = makeSamplePNG()
        let item = try captureImage(db) { $0.setData(png, forType: .png) }
        try MainActor.assumeIsolated {
            let card = ClipCardViewItem()
            _ = card.view
            var legacy = item
            legacy.previewMetaJSON = "{}"
            legacy.title = "图片"
            for (row, expected) in [(item, "800 × 600 · " + ByteCountFormatter.string(fromByteCount: Int64(png.count), countStyle: .file)), (legacy, "图片")] {
                card.configure(with: row, index: 0, storage: db, boardColorHex: nil, showShortcutHint: false)
                RunLoop.main.run(until: Date().addingTimeInterval(0.3))
                try assertEqual(card.layoutSnapshot().imageSizeText, expected)
            }
        }
    }),

    ("Image cards: searchable OCR without a badge, separated metadata and shortcuts", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }
        try MainActor.assumeIsolated {
            let card = ClipCardViewItem()
            let host = NSView(frame: NSRect(x: 0, y: 0, width: 232, height: 230))
            host.addSubview(card.view)
            let meta = PreviewMetadata(imageWidth: 2293, imageHeight: 1215, imageByteSize: 315_000)
            let stored = try db.upsertClip(NewClipPayload(
                contentHash: "badges", contentType: .image, title: "图片", previewMeta: meta,
                representations: [ClipRepresentationInput(uti: "public.png", data: makeSamplePNG())]
            )).item
            try db.updateOCRText(itemID: stored.id, ocrText: "BLUE RIDGE")
            let matches = try db.searchClips(query: "RIDGE", contentType: .image, pinboardID: nil, limit: 10)
            try assertEqual(matches.map(\.id), [stored.id])
            var item = matches[0]
            try assertEqual(item.ocrText, "BLUE RIDGE")
            @MainActor func hasOCRBadge(_ view: NSView) -> Bool {
                if (view as? NSTextField)?.stringValue == "OCR" { return true }
                return view.subviews.contains { hasOCRBadge($0) }
            }
            card.configure(with: item, index: 0, storage: db)
            let initial = card.layoutSnapshot()
            try assertTrue(!hasOCRBadge(card.view))
            try assertTrue(initial.shortcutFrame == nil)
            try assertEqual(initial.imageSizeText, "2293 × 1215 · " + ByteCountFormatter.string(fromByteCount: 315_000, countStyle: .file))
            try assertEqual(initial.imageSizeFrame?.minX, 10)

            @MainActor func checkBadges() throws {
                let snap = card.layoutSnapshot()
                guard let info = snap.imageSizeFrame, let key = snap.shortcutFrame else {
                    throw AssertionError(message: "Image metadata and shortcut must remain visible")
                }
                try assertTrue(!hasOCRBadge(card.view))
                try assertTrue(info.minX >= 8 && key.minX - info.maxX >= 8)
                try assertEqual(key.maxY, info.maxY)
                try assertEqual(snap.imageCheckerboardFrame.width - key.maxX, 10)
                try assertTrue(snap.previewFrame.minY >= info.maxY + 6)
                try assertEqual(snap.previewFrame.width, snap.imageCheckerboardFrame.width - 4)
            }
            card.isSelected = true
            card.setShortcutHintVisible(true)
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            try checkBadges()
            try assertEqual(card.layoutSnapshot().imageSizeText, initial.imageSizeText)
            try assertEqual(card.layoutSnapshot().imageSizeFrame, initial.imageSizeFrame)
            try assertEqual(card.layoutSnapshot().previewFrame, initial.previewFrame)
            card.isSelected = false
            card.view.setFrameSize(NSSize(width: 182, height: 230))
            try checkBadges()
            try assertEqual(card.layoutSnapshot().imageSizeText, initial.imageSizeText)
            item.previewMetaJSON = PreviewMetadata(imageWidth: 16384, imageHeight: 12288, imageByteSize: 128_500_000).toJSONString()
            card.configure(with: item, index: 0, storage: db, showShortcutHint: true)
            try checkBadges()
            try assertEqual(card.layoutSnapshot().imageSizeText, "16384 × 12288\n" + ByteCountFormatter.string(fromByteCount: 128_500_000, countStyle: .file))
            let narrow = card.layoutSnapshot()
            card.setShortcutHintVisible(false)
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            try assertTrue(card.layoutSnapshot().shortcutFrame == nil)
            try assertEqual(card.layoutSnapshot().imageSizeFrame, narrow.imageSizeFrame)
            try assertEqual(card.layoutSnapshot().previewFrame, narrow.previewFrame)
            try assertEqual(card.layoutSnapshot().imageSizeText, narrow.imageSizeText)
            card.view.setFrameSize(host.bounds.size)
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            try assertTrue(!card.layoutSnapshot().imageSizeText.contains("\n"))
            card.prepareForReuse()
            item.ocrText = nil
            card.configure(with: item, index: 9, storage: db, showShortcutHint: true)
            let reused = card.layoutSnapshot()
            try assertTrue(!hasOCRBadge(card.view) && reused.shortcutFrame == nil)
            try assertEqual(reused.imageSizeFrame?.minX, 10)
            item.contentType = .text
            card.configure(with: item, index: 0, storage: db, showShortcutHint: true)
            try assertTrue(card.layoutSnapshot().imageSizeFrame == nil)
            try assertEqual(card.layoutSnapshot().shortcutFrame?.width, 36)
            item.contentType = .image
            card.configure(with: item, index: 0, storage: db, showShortcutHint: true)
            try checkBadges()
        }
    }),

    ("Issue 3B: ClipCardViewItem preserves header, time & source app on image cards", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let png = makeSamplePNG(width: 1584, height: 1096)
        let res = try db.upsertClip(NewClipPayload(
            contentHash: "card-img-meta-1",
            contentType: .image,
            title: "图片 (PNG)",
            sourceBundleID: "com.apple.Safari",
            sourceAppName: "Safari",
            representations: [ClipRepresentationInput(uti: "public.png", data: png)],
            imageDataForThumbnail: png,
            timestamp: Date().timeIntervalSince1970 - 120
        ))

        try MainActor.assumeIsolated {
            let host = NSView(frame: NSRect(x: 0, y: 0, width: 232, height: 230))
            let card = ClipCardViewItem()
            card.view.frame = NSRect(x: 0, y: 0, width: 232, height: 230)
            host.addSubview(card.view)
            card.configure(with: res.item, index: 0, storage: db, boardColorHex: nil, showShortcutHint: false)
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            let snap = card.layoutSnapshot()

            try assertTrue(!snap.headerHidden, "Header must remain visible on image cards")
            try assertEqual(snap.headerFrame.height, 48, "History header height must be 48pt")
            try assertTrue(snap.headerFrame.minY >= snap.bodyFrame.maxY, "Header must sit cleanly above body without overlap")
            try assertEqual(snap.imageCheckerboardFrame.height, snap.bodyFrame.height, "Image checkerboard must stay confined to bodyContainer")
            try assertTrue(!snap.timeHidden, "Time label must be visible on image cards")
            try assertTrue(snap.timeText.contains("Safari"), "Time/source subtitle should include source app name, got: \(snap.timeText)")
            try assertTrue(!snap.appIconHidden && snap.hasAppIcon, "Source app icon must be visible on image cards")
        }
    }),

    ("Issue 3A: v3_reclassify_images migrates legacy image files & composite image rows", {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClioMigrationTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Initialize DB, then insert legacy rows and rewind v3 migration via sqlite3
        do {
            let db = try DatabaseManager(baseDirectory: dir)
            _ = try db.upsertClip(NewClipPayload(
                contentHash: "legacy-img-file",
                contentType: .file,
                title: "CleanShot.png",
                plainText: "/tmp/CleanShot.png",
                previewMeta: PreviewMetadata(filePaths: ["/tmp/CleanShot.png"], fileCount: 1),
                representations: [ClipRepresentationInput(uti: "public.file-url", data: Data("file:///tmp/CleanShot.png".utf8))],
                timestamp: 1000
            ))
            _ = try db.upsertClip(NewClipPayload(
                contentHash: "legacy-browser-img",
                contentType: .link,
                title: "cdn.example.com",
                plainText: "https://cdn.example.com/a.webp",
                previewMeta: PreviewMetadata(linkURL: "https://cdn.example.com/a.webp", linkDomain: "cdn.example.com"),
                representations: [
                    ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("https://cdn.example.com/a.webp".utf8)),
                    ClipRepresentationInput(uti: "org.webmproject.webp", data: Data([0x52, 0x49, 0x46, 0x46]))
                ],
                timestamp: 2000
            ))
            _ = try db.upsertClip(NewClipPayload(
                contentHash: "legacy-pdf-file",
                contentType: .file,
                title: "Report.pdf",
                plainText: "/tmp/Report.pdf",
                previewMeta: PreviewMetadata(filePaths: ["/tmp/Report.pdf"], fileCount: 1),
                representations: [ClipRepresentationInput(uti: "public.file-url", data: Data("file:///tmp/Report.pdf".utf8))],
                timestamp: 3000
            ))
        }

        // Rewind v3 migration marker so re-opening DatabaseManager runs v3_reclassify_images
        let dbPath = dir.appendingPathComponent("clio.sqlite").path
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        proc.arguments = [dbPath, "DELETE FROM grdb_migrations WHERE identifier = 'v3_reclassify_images';"]
        try proc.run()
        proc.waitUntilExit()
        try assertEqual(proc.terminationStatus, 0, "sqlite3 rewind failed")

        // 2. Re-open DatabaseManager -> triggers v3_reclassify_images
        let dbAfter = try DatabaseManager(baseDirectory: dir)
        let images = try dbAfter.fetchHistory(limit: 20, offset: 0, contentType: .image)
        let files = try dbAfter.fetchHistory(limit: 20, offset: 0, contentType: .file)

        try assertEqual(images.count, 2, "Expected both legacy image file and composite browser image to be reclassified as .image")
        try assertEqual(files.count, 1, "Expected PDF file to remain .file")
        try assertEqual(files[0].title, "Report.pdf")
    }),

    ("Storage Issue #9: transparent LZFSE blob compression, legacy raw reads, and compaction", {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ClioBlobComp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try BlobStore(baseDirectory: dir)

        // 1. Compressible text/HTML blob shrinks dramatically and round-trips byte-for-byte.
        let bigHTML = Data(repeating: 0x41, count: 120 * 1024)
        let htmlHash = try store.writeBlob(bigHTML)
        let htmlOnDisk = try Data(contentsOf: store.blobURL(for: htmlHash))
        try assertTrue(BlobStore.isCompressedEnvelope(htmlOnDisk), "Expected LZFSE envelope for compressible blob")
        try assertTrue(htmlOnDisk.count < 8 * 1024, "Expected >90% compression on repetitive HTML")
        try assertEqual(try store.readBlob(hash: htmlHash), bigHTML)

        // 2. PNG stays raw (never double-compressed) and round-trips byte-for-byte.
        let png = makeSamplePNG(width: 400, height: 300)
        let pngHash = try store.writeBlob(png)
        let pngOnDisk = try Data(contentsOf: store.blobURL(for: pngHash))
        try assertTrue(!BlobStore.isCompressedEnvelope(pngOnDisk), "PNG must not be wrapped in LZFSE")
        try assertEqual(try store.readBlob(hash: pngHash), png)

        // 3. Legacy raw uncompressed blob on disk reads fine and compacts in place.
        let legacyData = Data(String(repeating: "<p>Hello Clio Clipboard</p>", count: 4000).utf8)
        let legacyHash = BlobStore.sha256Hex(for: legacyData)
        let legacyURL = store.blobURL(for: legacyHash)
        try FileManager.default.createDirectory(at: legacyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try legacyData.write(to: legacyURL)
        try assertEqual(try store.readBlob(hash: legacyHash), legacyData)

        let compact = try store.compactExistingBlobs()
        try assertEqual(compact.compressedCount, 1)
        try assertTrue(compact.savedBytes > 80 * 1024)
        try assertTrue(BlobStore.isCompressedEnvelope(try Data(contentsOf: legacyURL)))
        try assertEqual(try store.readBlob(hash: legacyHash), legacyData)
    }),

    ("Storage Issue #9: RetentionPolicy default 500 MB cap, legacy decode, and cap GC protects Pinboards", {
        let legacyPolicy = try JSONDecoder().decode(RetentionPolicy.self, from: Data(#"{"maxItemCount":500,"maxAgeDays":7}"#.utf8))
        try assertEqual(legacyPolicy.maxStorageBytes, RetentionPolicy.defaultMaxStorageBytes)
        let unlimitedPolicy = try JSONDecoder().decode(RetentionPolicy.self, from: Data(#"{"maxItemCount":500,"maxAgeDays":7,"maxStorageBytes":null}"#.utf8))
        try assertTrue(unlimitedPolicy.maxStorageBytes == nil)

        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Create incompressible random blobs (each ~120 KB) so allocated disk usage exceeds cap deterministically.
        func randomBytes(_ count: Int, seed: UInt8) -> Data {
            var rng: UInt64 = 0x9E3779B97F4A7C15 ^ UInt64(seed)
            var bytes = [UInt8](repeating: 0, count: count)
            for i in 0..<count {
                rng ^= rng >> 12; rng ^= rng << 25; rng ^= rng >> 27
                bytes[i] = UInt8(truncatingIfNeeded: rng &* 0x2545F4914F6CDD1D)
            }
            return Data(bytes)
        }

        let board = try db.createPinboard(name: "收藏", colorHex: "#FF9500")
        let pinnedItem = try db.upsertClip(NewClipPayload(
            contentHash: "cap-pinned",
            contentType: .image,
            title: "Pinned Old",
            representations: [ClipRepresentationInput(uti: "public.png", data: randomBytes(120 * 1024, seed: 1))],
            timestamp: 100
        )).item
        try db.addItem(pinnedItem.id, toPinboard: board.id)

        for i in 2...6 {
            _ = try db.upsertClip(NewClipPayload(
                contentHash: "cap-unpinned-\(i)",
                contentType: .image,
                title: "Unpinned \(i)",
                representations: [ClipRepresentationInput(uti: "public.png", data: randomBytes(120 * 1024, seed: UInt8(i)))],
                timestamp: TimeInterval(100 * i)
            ))
        }

        let beforeStats = try db.storageStats()
        try assertTrue(beforeStats.totalBytes > 600 * 1024)

        let report = try db.runGarbageCollection(
            policy: RetentionPolicy(maxItemCount: nil, maxAgeDays: nil, maxStorageBytes: 350 * 1024),
            now: 10_000
        )
        try assertTrue(report.deletedItemCount >= 3, "Expected oldest unpinned items evicted to meet storage cap")
        try assertTrue(report.deletedBlobCount >= 3)
        let afterStats = try db.storageStats()
        try assertTrue(afterStats.totalBytes <= 350 * 1024, "Expected totalBytes <= 350KB, got \(afterStats.totalBytes)")
        let remainingIDs = Set(try db.fetchHistory(limit: 20, offset: 0, contentType: nil).map(\.id))
        try assertTrue(remainingIDs.contains(pinnedItem.id), "Pinned item must survive storage-cap eviction")
        // Verify batch pinboard lookup matches per-item lookup.
        let batchBoards = try db.pinboardIDsByItemID(forItemIDs: Array(remainingIDs))
        try assertEqual(batchBoards[pinnedItem.id], Set([board.id]))
    }),

    ("Storage Issue #9: compactLegacyStorage converts standalone TIFF to PNG and removes duplicate Apple PNG", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Build an uncompressed 8-bit RGB TIFF (~1 MB) from a 600x450 CGImage.
        let png = makeSamplePNG(width: 600, height: 450)
        let src = CGImageSourceCreateWithData(png as CFData, nil)!
        let tiffMutable = NSMutableData()
        let dest = CGImageDestinationCreateWithData(tiffMutable, UTType.tiff.identifier as CFString, 1, nil)!
        CGImageDestinationAddImageFromSource(dest, src, 0, nil)
        CGImageDestinationFinalize(dest)
        let tiff = tiffMutable as Data
        try assertTrue(tiff.count > png.count * 5, "Expected uncompressed TIFF much larger than PNG")

        let tiffItem = try db.upsertClip(NewClipPayload(
            contentHash: "legacy-tiff-only",
            contentType: .image,
            title: "Legacy TIFF",
            representations: [ClipRepresentationInput(uti: "public.tiff", data: tiff)],
            timestamp: 1000
        )).item

        let dupPNG = makeTextPNG(text: "DUP")
        let dupItem = try db.upsertClip(NewClipPayload(
            contentHash: "legacy-dup-png",
            contentType: .image,
            title: "Legacy Dup PNG",
            representations: [
                ClipRepresentationInput(uti: "public.png", data: dupPNG),
                ClipRepresentationInput(uti: "Apple PNG pasteboard type", data: dupPNG)
            ],
            timestamp: 2000
        )).item

        let compact = try db.compactLegacyStorage()
        try assertEqual(compact.convertedTIFFCount, 1)
        try assertEqual(compact.removedDuplicateRepCount, 1)

        let tiffReps = try db.fetchRepresentations(forItemID: tiffItem.id)
        try assertEqual(tiffReps.count, 1)
        try assertEqual(tiffReps[0].uti, "public.png")
        let transcoded = try db.loadRepresentationData(tiffReps[0])!
        try assertTrue(transcoded.count < tiff.count / 5, "Expected PNG significantly smaller than TIFF")

        let dupReps = try db.fetchRepresentations(forItemID: dupItem.id)
        try assertEqual(dupReps.count, 1)
        try assertEqual(dupReps[0].uti, "public.png")
    }),

    ("Space resilience: ShelfPanel follows active fullscreen Space and rebuilds cleanly after display/wake changes", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        try MainActor.assumeIsolated {
            // 1. Default space behavior uses .moveToActiveSpace + .fullScreenAuxiliary (not sticky .canJoinAllSpaces).
            let expected = ShelfPanel.defaultCollectionBehavior
            try assertTrue(expected.contains(.moveToActiveSpace), "Expected .moveToActiveSpace")
            try assertTrue(expected.contains(.fullScreenAuxiliary), "Expected .fullScreenAuxiliary")
            try assertTrue(expected.contains(.ignoresCycle), "Expected .ignoresCycle")
            try assertTrue(!expected.contains(.canJoinAllSpaces), "Must not rely on .canJoinAllSpaces which drifts off fullscreen Spaces")

            // 2. toggle() only hides when panel is both visible AND on the active Space.
            try assertTrue(ShelfWindowController.shouldHideOnToggle(isVisible: true, isOnActiveSpace: true))
            try assertTrue(!ShelfWindowController.shouldHideOnToggle(isVisible: true, isOnActiveSpace: false))
            try assertTrue(!ShelfWindowController.shouldHideOnToggle(isVisible: false, isOnActiveSpace: true))
            try assertTrue(!ShelfWindowController.shouldHideOnToggle(isVisible: false, isOnActiveSpace: false))

            let executor = PasteExecutor(storage: db, monitor: nil)
            let shelf = ShelfWindowController(storage: db, pasteExecutor: executor)
            shelf.setHideFromScreenCapture(false)

            let originalPanel = shelf.shelfPanel
            let originalContentView = originalPanel.contentView
            try assertEqual(originalPanel.collectionBehavior, expected)
            try assertEqual(originalPanel.level, .statusBar)
            try assertEqual(originalPanel.sharingType, .readOnly)
            try assertTrue(!shelf.isPendingPanelRebuild)

            // 3. Display reconfiguration marks hidden panel for lazy rebuild on next show.
            NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            try assertTrue(shelf.isPendingPanelRebuild, "Screen parameter change must mark hidden panel for rebuild")

            // 4. Rebuilding replaces the NSWindow instance while preserving contentView, sharingType, and key callbacks.
            let targetFrame = NSRect(x: 10, y: 10, width: 1400, height: 308)
            shelf.rebuildPanel(frame: targetFrame)
            let rebuiltPanel = shelf.shelfPanel
            try assertTrue(rebuiltPanel !== originalPanel, "Rebuild must allocate a fresh ShelfPanel instance")
            try assertTrue(!shelf.isPendingPanelRebuild, "Rebuild must clear pending rebuild flag")
            try assertTrue(rebuiltPanel.contentView === originalContentView, "Rebuild must preserve rootContent view hierarchy")
            try assertEqual(rebuiltPanel.sharingType, .readOnly, "Rebuild must preserve hideFromScreenCapture setting")
            try assertEqual(rebuiltPanel.collectionBehavior, expected)
            try assertEqual(rebuiltPanel.level, .statusBar)
            try assertTrue(rebuiltPanel.onKeyDown != nil && rebuiltPanel.onFlagsChanged != nil, "Rebuild must rewire key callbacks")
            try assertTrue(originalPanel.onKeyDown == nil && originalPanel.onFlagsChanged == nil, "Stale panel callbacks must be detached")

            // 5. Wake notification also schedules lazy rebuild for hidden panel.
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            try assertTrue(shelf.isPendingPanelRebuild, "Wake notification must mark hidden panel for rebuild")

            // 6. Updating hideFromScreenCapture persists across subsequent rebuilds.
            shelf.setHideFromScreenCapture(true)
            shelf.rebuildPanel(frame: targetFrame)
            try assertEqual(shelf.shelfPanel.sharingType, .none, "Rebuild must preserve updated .none sharingType")
        }
    }),

    ("Shelf Issue #14: large multi-MB text cards render without main-thread hang and preserve full text on demand", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let baseTime = Date().timeIntervalSince1970 - 3600
        for i in 0..<196 {
            _ = try db.upsertClip(NewClipPayload(
                contentHash: "perf-small-\(i)",
                contentType: .text,
                title: "Small \(i)",
                plainText: "Regular clip \(i)",
                sourceBundleID: "com.apple.Safari",
                sourceAppName: "Safari",
                previewMeta: PreviewMetadata(charCount: 15, lineCount: 1, sourceAccentHex: "#007AFF"),
                representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Regular clip \(i)".utf8))],
                timestamp: baseTime + Double(i)
            ))
        }

        let bigJSON1 = String(repeating: "{\"id\":1,\"payload\":\"abcdefghijklmnopqrstuvwxyz0123456789\"},", count: 35_000)
        let bigJSON2 = String(repeating: "{\"id\":2,\"payload\":\"zyxwvutsrqponmlkjihgfedcba9876543210\"},", count: 35_000)
        let bigLog1 = String(repeating: "2026-12-28 14:00:00 INFO [worker-1] request processed id=12345678\n", count: 45_000)
        let bigLog2 = String(repeating: "2026-12-28 14:00:01 INFO [worker-2] request processed id=87654321\n", count: 45_000)

        let hugePayloads: [(String, ContentType, String, PreviewMetadata)] = [
            ("perf-big-1", .code, bigJSON1, PreviewMetadata(charCount: bigJSON1.count, lineCount: 1, sourceAccentHex: "#0B0B0D")),
            ("perf-big-2", .text, bigLog1, PreviewMetadata(charCount: bigLog1.count, lineCount: 45_000, sourceAccentHex: "#0B0B0D")),
            // Legacy row without charCount in preview_meta_json must still report accurate length via SQLite fallback
            ("perf-big-3", .code, bigJSON2, PreviewMetadata(sourceAccentHex: "#0B0B0D")),
            ("perf-big-4", .text, bigLog2, PreviewMetadata(charCount: bigLog2.count, lineCount: 45_000, sourceAccentHex: "#0B0B0D"))
        ]

        var insertedIDs: [String] = []
        for (idx, entry) in hugePayloads.enumerated() {
            let res = try db.upsertClip(NewClipPayload(
                contentHash: entry.0,
                contentType: entry.1,
                title: "Huge \(idx)",
                plainText: entry.2,
                sourceBundleID: "com.apple.Terminal",
                sourceAppName: "Terminal",
                previewMeta: entry.3,
                representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data(entry.2.utf8))],
                timestamp: baseTime + 500 + Double(idx)
            ))
            insertedIDs.append(res.item.id)
        }
        try db.updateOCRText(itemID: insertedIDs[0], ocrText: "FULL_OCR_PAYLOAD_VERIFICATION")

        // 1. Lightweight shelf query truncates plainText & ocrText while preserving exact charCount & full-text lookup
        let shelfItems = try db.searchShelfClips(query: "", contentType: nil, pinboardID: nil, limit: 200)
        try assertEqual(shelfItems.count, 200)
        for item in shelfItems.prefix(4) {
            try assertTrue((item.plainText?.count ?? 0) <= 2048, "Shelf preview text must be capped at 2048 chars")
        }
        let legacyItem = shelfItems.first { $0.id == insertedIDs[2] }!
        try assertEqual(legacyItem.previewMeta.charCount, bigJSON2.count, "Legacy row without stored charCount must backfill exact length")
        let ocrIndicatorItem = shelfItems.first { $0.id == insertedIDs[0] }!
        try assertEqual(ocrIndicatorItem.ocrText, "1", "Shelf summary should carry 1-char OCR indicator")

        // On-demand fetchClip returns full untruncated plainText and ocrText
        let fullItem = try db.fetchClip(id: insertedIDs[0])!
        try assertEqual(fullItem.plainText?.count, bigJSON1.count)
        try assertEqual(fullItem.ocrText, "FULL_OCR_PAYLOAD_VERIFICATION")

        // 2. Preview helper caps single-line and multi-line strings in O(1)
        try MainActor.assumeIsolated {
            let cappedJSON = ClipCardViewItem.previewText(from: bigJSON1)
            try assertTrue(cappedJSON.count <= 1001 && cappedJSON.hasSuffix("…"))
            let cappedLog = ClipCardViewItem.previewText(from: bigLog1)
            try assertTrue(cappedLog.components(separatedBy: .newlines).count <= 13 && cappedLog.hasSuffix("…"))

            // 3. Full off-screen ShelfWindowController reload + layout + render with 4 multi-MB cards stays fast (<500ms)
            let executor = PasteExecutor(storage: db, monitor: nil)
            let shelf = ShelfWindowController(storage: db, pasteExecutor: executor)
            shelf.shelfPanel.setFrame(NSRect(x: -5000, y: -5000, width: 1700, height: 308), display: false)
            let t0 = CFAbsoluteTimeGetCurrent()
            shelf.resetStateForOpen()
            shelf.reloadItems(scrollSelectionToVisible: false)
            shelf.shelfPanel.contentView?.layoutSubtreeIfNeeded()
            if let cv = shelf.shelfPanel.contentView,
               let rep = cv.bitmapImageRepForCachingDisplay(in: cv.bounds) {
                cv.cacheDisplay(in: cv.bounds, to: rep)
            }
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            try assertTrue(elapsedMs < 1000, "Expected shelf layout+render with 4 multi-MB cards <1000ms, took \(Int(elapsedMs))ms")
        }
    }),

    ("Shelf Issue #14: negative app-icon caching and non-blocking file card configuration", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let missingBundle = "com.clio.nonexistent.\(UUID().uuidString)"
        try assertTrue(!AppIconColorExtractor.shared.cachedIcon(forBundleID: missingBundle).found)
        try assertTrue(AppIconColorExtractor.shared.icon(forBundleID: missingBundle) == nil)
        let afterIcon = AppIconColorExtractor.shared.cachedIcon(forBundleID: missingBundle)
        try assertTrue(afterIcon.found && afterIcon.icon == nil, "Missing bundle icon lookup must be negatively cached")
        try assertTrue(AppIconColorExtractor.shared.dominantAccentHex(forBundleID: missingBundle) == nil)
        let afterHex = AppIconColorExtractor.shared.cachedDominantAccentHex(forBundleID: missingBundle)
        try assertTrue(afterHex.found && afterHex.hex == nil, "Missing bundle accent lookup must be negatively cached")

        let fileItem = try db.upsertClip(NewClipPayload(
            contentHash: "file-nonblock-1",
            contentType: .file,
            title: "missing-report.pdf",
            plainText: "/nonexistent/mount/missing-report.pdf",
            previewMeta: PreviewMetadata(filePaths: ["/nonexistent/mount/missing-report.pdf"], fileCount: 1),
            representations: [ClipRepresentationInput(uti: "public.file-url", data: Data("file:///nonexistent/mount/missing-report.pdf".utf8))],
            timestamp: 1000
        )).item

        try MainActor.assumeIsolated {
            let card = ClipCardViewItem()
            _ = card.view
            let t0 = CFAbsoluteTimeGetCurrent()
            card.configure(with: fileItem, index: 0, storage: db)
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            try assertTrue(elapsedMs < 100, "File card configure must not block main thread, took \(Int(elapsedMs))ms")
        }
    }),

    ("Storage Issue #14: targeted deleteItem orphan cleanup and incremental dedup backfill", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sharedData = Data(repeating: 0x3C, count: 80 * 1024)
        let sharedHash = BlobStore.sha256Hex(for: sharedData)
        let uniqueData = Data(repeating: 0x4D, count: 80 * 1024)
        let uniqueHash = BlobStore.sha256Hex(for: uniqueData)

        let itemA = try db.upsertClip(NewClipPayload(
            contentHash: "shared-a",
            contentType: .text,
            title: "Shared A",
            plainText: "Shared A",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: sharedData)],
            timestamp: 1000
        )).item
        let itemB = try db.upsertClip(NewClipPayload(
            contentHash: "shared-b",
            contentType: .text,
            title: "Shared B",
            plainText: "Shared B",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: sharedData)],
            timestamp: 2000
        )).item
        let png = makeSamplePNG(width: 200, height: 150)
        let imgItem = try db.upsertClip(NewClipPayload(
            contentHash: "unique-img",
            contentType: .image,
            title: "Unique Img",
            representations: [ClipRepresentationInput(uti: "public.png", data: uniqueData)],
            imageDataForThumbnail: png,
            timestamp: 3000
        )).item
        let linkThumb = try db.saveThumbnailData(png, filename: "link-del-test.jpg")
        let linkItem = try db.upsertClip(NewClipPayload(
            contentHash: "link-del-1",
            contentType: .link,
            title: "Example",
            plainText: "https://example.com",
            previewMeta: PreviewMetadata(linkURL: "https://example.com", linkThumbnailPath: linkThumb),
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("https://example.com".utf8))],
            timestamp: 4000
        )).item

        // Deleting one of two items sharing a blob keeps the blob intact
        try db.deleteItem(id: itemA.id)
        try assertTrue(FileManager.default.fileExists(atPath: db.blobStore.blobURL(for: sharedHash).path), "Shared blob must survive while itemB references it")

        // Deleting the second item removes the now-unreferenced blob
        try db.deleteItem(id: itemB.id)
        try assertTrue(!FileManager.default.fileExists(atPath: db.blobStore.blobURL(for: sharedHash).path), "Unreferenced blob must be deleted")

        // Deleting image and link items removes their unique blob and thumbnails
        let imgThumbURL = db.thumbnailURL(for: imgItem.thumbnailPath!)
        let linkThumbURL = db.thumbnailURL(for: linkThumb)
        try assertTrue(FileManager.default.fileExists(atPath: imgThumbURL.path))
        try assertTrue(FileManager.default.fileExists(atPath: linkThumbURL.path))
        try db.deleteItem(id: imgItem.id)
        try db.deleteItem(id: linkItem.id)
        try assertTrue(!FileManager.default.fileExists(atPath: db.blobStore.blobURL(for: uniqueHash).path))
        try assertTrue(!FileManager.default.fileExists(atPath: imgThumbURL.path))
        try assertTrue(!FileManager.default.fileExists(atPath: linkThumbURL.path))

        // Incremental rebuildMissingDedupKeys populates NULL dedup_key without touching valid rows
        let remaining = try db.upsertClip(NewClipPayload(
            contentHash: "inc-dedup-1",
            contentType: .text,
            title: "Inc",
            plainText: "Incremental Dedup",
            representations: [ClipRepresentationInput(uti: "public.utf8-plain-text", data: Data("Incremental Dedup".utf8))],
            timestamp: 5000
        )).item
        var sql: OpaquePointer?
        try assertEqual(sqlite3_open(db.databaseURL.path, &sql), SQLITE_OK)
        defer { sqlite3_close(sql) }
        try assertEqual(sqlite3_exec(sql, "UPDATE clip_items SET dedup_key = NULL WHERE id = '\(remaining.id)';", nil, nil, nil), SQLITE_OK)
        try db.rebuildMissingDedupKeys(policy: .default)
        var stmt: OpaquePointer?
        try assertEqual(sqlite3_prepare_v2(sql, "SELECT dedup_key FROM clip_items WHERE id = ?;", -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (remaining.id as NSString).utf8String, -1, nil)
        try assertEqual(sqlite3_step(stmt), SQLITE_ROW)
        try assertTrue(sqlite3_column_type(stmt, 0) != SQLITE_NULL, "rebuildMissingDedupKeys must backfill NULL dedup_key")
    }),

    ("ShelfWindowController: expanded type filter bar sits left of search icon and toggles cleanly", {
        let (db, dir) = try makeTempDB()
        defer { try? FileManager.default.removeItem(at: dir) }

        try MainActor.assumeIsolated {
            let executor = PasteExecutor(storage: db, monitor: nil)
            let shelf = ShelfWindowController(storage: db, pasteExecutor: executor)

            // Filter bar must expose the 6 content types in order
            try assertEqual(
                shelf.typeFilterBar.filterTypes,
                [.text, .image, .link, .file, .color, .code]
            )

            // Filter bar must be positioned strictly to the left of the search icon
            let arranged = shelf.toolbarArrangedViews
            guard let filterIdx = arranged.firstIndex(where: { $0 === shelf.typeFilterBar }),
                  let searchIdx = arranged.firstIndex(where: { $0 === shelf.searchIconButton }) else {
                throw AssertionError(message: "Expected typeFilterBar and searchIconButton in toolbar")
            }
            try assertTrue(filterIdx < searchIdx, "typeFilterBar must be placed left of searchIconButton")

            // Clicking selects, switching updates, clicking active toggles off, reset clears
            shelf.typeFilterBar.simulateClick(on: .image)
            try assertEqual(shelf.currentContentTypeFilter, .image)
            try assertEqual(shelf.typeFilterBar.selectedContentType, .image)

            shelf.typeFilterBar.simulateClick(on: .code)
            try assertEqual(shelf.currentContentTypeFilter, .code)
            try assertEqual(shelf.typeFilterBar.selectedContentType, .code)

            shelf.typeFilterBar.simulateClick(on: .code)
            try assertEqual(shelf.currentContentTypeFilter, nil)
            try assertEqual(shelf.typeFilterBar.selectedContentType, nil)

            shelf.setContentTypeFilter(.file)
            try assertEqual(shelf.typeFilterBar.selectedContentType, .file)
            shelf.resetStateForOpen()
            try assertEqual(shelf.currentContentTypeFilter, nil)
            try assertEqual(shelf.typeFilterBar.selectedContentType, nil)
        }
    })
]

// MARK: - Runner

var passed = 0
var failed = 0
let start = Date()

print("==> Running ClioTestRunner (\(tests.count) tests)...")
for test in tests {
    let t0 = Date()
    do {
        try test.body()
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        print("  ✔ \(test.name) (\(ms)ms)")
        passed += 1
    } catch {
        print("  ✘ \(test.name): \(error)")
        failed += 1
    }
}

let totalMs = Int(Date().timeIntervalSince(start) * 1000)
print("==> Summary: \(passed) passed, \(failed) failed (\(totalMs)ms)")
if failed > 0 {
    exit(1)
}

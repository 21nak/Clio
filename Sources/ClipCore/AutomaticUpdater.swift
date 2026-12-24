import AppKit
import Combine

@MainActor
package final class AutomaticUpdater: ObservableObject {
    private let bundle: Bundle
    private let session: URLSession
    private let cache: URL
    package private(set) var restarting = false
    private var worker: Task<Void, Never>?
    private var manual: (release: ReleaseUpdate, file: URL, metadata: Data)?
    private var opening: Task<Void, Never>?
    @Published package private(set) var status = "正在检查更新…"
    @Published package private(set) var canOpen = false
    package var isIdle: () -> Bool = { false }
    package var launch: (@MainActor () async throws -> Void)?

    package init(bundle: Bundle = .main, session: URLSession = URLSession(configuration: .ephemeral),
                 cache: URL = URL.cachesDirectory.appendingPathComponent("com.clio.app/Updates")) {
        self.bundle = bundle
        self.session = session
        self.cache = cache
    }

    private var failure: URL { cache.appendingPathComponent("manual.json") }

    package func setEnabled(_ enabled: Bool) {
        guard enabled else {
            worker?.cancel()
            worker = nil
            opening?.cancel()
            opening = nil
            manual = nil
            canOpen = false
            status = "已关闭自动更新"
            return
        }
        guard worker == nil, let current = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else { return }
        worker = Task { [weak self] in
            while !Task.isCancelled {
                await self?.check(current: current)
                do { try await Task.sleep(for: .seconds(86400)) } catch { return }
            }
        }
    }

    package func check(current: String) async {
        status = "正在检查更新…"
        manual = nil
        canOpen = false
        var previous: ReleaseUpdate?
        if let data = try? Data(contentsOf: failure),
           let saved = try? JSONDecoder().decode(Attempt.self, from: data),
           let release = try? ReleaseUpdate.parse(saved.metadata, current: current) {
            previous = release
            status = "\(release.version) · \(saved.message)"
            if saved.outcome == .directoryNotWritable {
                let file = cache.appendingPathComponent(release.url.lastPathComponent)
                do {
                    let staged = try await release.prepare(zip: file, app: bundle.bundleURL, forManualCopy: true)
                    defer { try? FileManager.default.removeItem(at: staged) }
                    try Task.checkCancellation()
                    showManual(release, file: file, metadata: saved.metadata)
                } catch {
                    if Task.isCancelled { return }
                    record(Outcome(error, manual: true), release: release, metadata: saved.metadata)
                }
            }
        }
        do {
            try Task.checkCancellation()
            let (release, metadata) = try await ReleaseUpdate.latestRelease(current: current, session: session)
            try Task.checkCancellation()
            guard let release else {
                manual = nil
                canOpen = false
                status = "当前版本 \(current) 已是最新版本"
                return
            }
            // A terminal result belongs to the release, not to the lifetime of its cached ZIP.
            if previous?.version == release.version && previous?.digest == release.digest { return }
            previous = nil
            canOpen = false
            manual = nil
            status = "正在下载并校验 Clio \(release.version)…"
            let zip: URL
            do {
                zip = try await release.download(session: session, to: cache)
            } catch let error as URLError where error.code == .cannotDecodeContentData {
                if !Task.isCancelled { record(.invalid, release: release, metadata: metadata) }
                return
            }
            try Task.checkCancellation()
            status = "Clio \(release.version) 已下载，等待空闲时安装"
            do {
                let folder = try await prepareWhenIdle(release, zip: zip)
                var keepBackup = false
                defer { if !keepBackup { try? FileManager.default.removeItem(at: folder) } }
                try Task.checkCancellation()
                guard let launch else { return }
                try remember(Attempt(metadata: metadata, outcome: .interrupted))
                restarting = true
                do {
                    try await ReleaseUpdate.replace(app: bundle.bundleURL, folder: folder, current: current, launch: launch)
                } catch ReleaseUpdate.InstallError.rollbackFailed {
                    restarting = false
                    keepBackup = true
                    record(.rollbackFailed, release: release, metadata: metadata, detail: "恢复失败，旧版保存在 \(folder.path)")
                    return
                } catch {
                    restarting = false
                    throw error
                }
                restarting = false
                NSApp.terminate(nil)
            } catch {
                guard !Task.isCancelled else { return }
                let outcome = Outcome(error)
                record(outcome, release: release, metadata: metadata)
            }
        } catch {
            guard !Task.isCancelled else { return }
            if previous != nil {
                status += "（检查新版失败）"
            } else {
                status = "检查或下载失败，稍后重试"
            }
        }
    }

    private func prepareWhenIdle(_ release: ReleaseUpdate, zip: URL) async throws -> URL {
        while true {
            while !isIdle() { try await Task.sleep(for: .seconds(2)) }
            try Task.checkCancellation()
            let folder = try await release.prepare(zip: zip, app: bundle.bundleURL)
            if isIdle() { return folder }
            // Reassess rather than leave executable files unattended while the user is busy.
            try FileManager.default.removeItem(at: folder)
        }
    }

    package enum Outcome: String, Codable {
        case rejected, invalid, directoryNotWritable, interrupted, launchFailed, rollbackFailed, failed, manualFailed

        package init(_ error: Error, manual: Bool = false) {
            switch error {
            case ReleaseUpdate.InstallError.rejected: self = .rejected
            case ReleaseUpdate.InstallError.invalid: self = .invalid
            case let error as URLError where error.code == .cannotDecodeContentData: self = .invalid
            case ReleaseUpdate.InstallError.directoryNotWritable: self = .directoryNotWritable
            case ReleaseUpdate.InstallError.launchFailed: self = .launchFailed
            case ReleaseUpdate.InstallError.rollbackFailed: self = .rollbackFailed
            default: self = manual ? .manualFailed : .failed
            }
        }

        var message: String {
            switch self {
            case .rejected: return "macOS 安全检查未通过，已保留当前版本"
            case .invalid: return "更新包损坏或签名、版本校验失败，已停止安装"
            case .directoryNotWritable: return "安装目录不可写，可手动安装"
            case .interrupted: return "上次更新未完成，已停止自动重试"
            case .launchFailed: return "新版启动失败，已恢复旧版"
            case .rollbackFailed: return "新版启动及恢复旧版均失败"
            case .manualFailed: return "安装包丢失或复核失败，未打开"
            case .failed: return "自动安装失败，已停止重试"
            }
        }
    }

    private struct Attempt: Codable {
        let metadata: Data
        let outcome: Outcome?
        var reason: String?

        var message: String {
            if let outcome { return outcome == .rollbackFailed ? reason ?? outcome.message : outcome.message }
            // v1.4.x stored a display string, never proof of a successful security check.
            if reason == "macOS 未允许自动安装，请手动升级" { return Outcome.rejected.message }
            if let reason, reason.hasPrefix("恢复失败，旧版保存在 ") { return reason }
            return Outcome.interrupted.message
        }
    }

    private func remember(_ attempt: Attempt) throws {
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try JSONEncoder().encode(attempt).write(to: failure, options: .atomic)
    }

    package func record(_ outcome: Outcome, release: ReleaseUpdate, metadata: Data, detail: String? = nil) {
        manual = nil
        canOpen = false
        let attempt = Attempt(metadata: metadata, outcome: outcome, reason: detail)
        status = "\(release.version) · \(attempt.message)"
        do {
            try remember(attempt)
            if outcome == .directoryNotWritable {
                showManual(release, file: cache.appendingPathComponent(release.url.lastPathComponent), metadata: metadata)
            }
        } catch {
            status += "（未能保存更新状态）"
        }
    }

    private func showManual(_ release: ReleaseUpdate, file: URL, metadata: Data) {
        manual = (release, file, metadata)
        status = "\(release.version) · \(Outcome.directoryNotWritable.message)"
        canOpen = true
    }

    package static let updateLaunch = "--clio-update-launch"

    package static func relaunch(_ app: URL) async throws {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.activates = false
        config.promptsUserIfNeeded = false
        config.arguments = [updateLaunch]
        let child = try await NSWorkspace.shared.openApplication(at: app, configuration: config)
        guard child.processIdentifier != ProcessInfo.processInfo.processIdentifier else { throw CocoaError(.executableNotLoadable) }
        do {
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(100))
                if child.isTerminated { throw CocoaError(.executableNotLoadable) }
                if child.isFinishedLaunching {
                    try await Task.sleep(for: .seconds(1))
                    guard !child.isTerminated else { throw CocoaError(.executableNotLoadable) }
                    return
                }
            }
            throw CocoaError(.executableNotLoadable)
        } catch {
            if !child.isTerminated { child.terminate() }
            throw error
        }
    }

    package func openPackage() {
        guard canOpen, let (release, file, metadata) = manual else { return }
        canOpen = false
        opening = Task {
            do {
                let copy = try await release.manualCopy(file, app: bundle.bundleURL)
                guard !Task.isCancelled, manual?.release.digest == release.digest else { return }
                canOpen = true
                if !NSWorkspace.shared.open(copy) {
                    status = "无法打开安装包，已在访达中显示"
                    NSWorkspace.shared.activateFileViewerSelecting([copy])
                }
            } catch {
                guard !Task.isCancelled, manual?.release.digest == release.digest else { return }
                record(Outcome(error, manual: true), release: release, metadata: metadata)
            }
        }
    }
}

import AppKit
import Combine

@MainActor
package final class AutomaticUpdater: ObservableObject {
    private let bundle: Bundle
    private let session: URLSession
    private let cache: URL
    package private(set) var restarting = false
    private var worker: Task<Void, Never>?
    private var manual: (ReleaseUpdate, URL)?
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
            manual = nil
            canOpen = false
            status = "已关闭自动更新"
            return
        }
        guard bundle.bundleIdentifier == ClioConstants.bundleIdentifier else {
            status = "开发构建不安装正式版更新"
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

    private func check(current: String) async {
        status = "正在检查更新…"
        manual = nil
        canOpen = false
        var declined: (ReleaseUpdate, String)?
        if let data = try? Data(contentsOf: failure),
           let saved = try? JSONDecoder().decode(ManualUpdate.self, from: data),
           let release = try? ReleaseUpdate.parse(saved.metadata, current: current) {
            declined = (release, saved.reason)
            let file = cache.appendingPathComponent(release.url.lastPathComponent)
            if (try? await release.validateArchive(file)) != nil, !Task.isCancelled {
                showManual(release, file: file, reason: saved.reason)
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
            if let (saved, _) = manual, saved.version == release.version, saved.digest == release.digest { return }
            canOpen = false
            manual = nil
            status = "正在下载并校验 Clio \(release.version)…"
            let zip = try await release.download(session: session, to: cache)
            try Task.checkCancellation()
            if let (prior, reason) = declined, prior.version == release.version, prior.digest == release.digest {
                showManual(release, file: zip, reason: reason)
                return
            }
            status = "Clio \(release.version) 已下载，等待空闲时安装"
            var reason = "无法自动安装，请手动升级"
            do {
                let folder = try await prepareWhenIdle(release, zip: zip)
                var keepBackup = false
                defer { if !keepBackup { try? FileManager.default.removeItem(at: folder) } }
                try Task.checkCancellation()
                guard let launch else { return }
                reason = "自动更新未完成，已保留旧版"
                try remember(metadata, reason: reason)
                restarting = true
                do {
                    try await ReleaseUpdate.replace(app: bundle.bundleURL, folder: folder, current: current, launch: launch)
                } catch ReleaseUpdate.InstallError.rollbackFailed {
                    restarting = false
                    keepBackup = true
                    reason = "恢复失败，旧版保存在 \(folder.path)"
                    throw ReleaseUpdate.InstallError.rollbackFailed
                } catch {
                    restarting = false
                    throw error
                }
                restarting = false
                NSApp.terminate(nil)
                return
            } catch ReleaseUpdate.InstallError.rejected {
                reason = "macOS 未允许自动安装，已保留当前版本"
            } catch ReleaseUpdate.InstallError.invalid {
                status = "更新包身份或公证校验失败，已保留当前版本"
                return
            } catch {
                try Task.checkCancellation()
            }
            try Task.checkCancellation()
            try remember(metadata, reason: reason)
            showManual(release, file: zip, reason: reason)
        } catch {
            if !Task.isCancelled && manual == nil { status = "检查、下载或校验失败，已保留当前版本" }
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

    private struct ManualUpdate: Codable {
        let metadata: Data
        let reason: String
    }

    private func remember(_ metadata: Data, reason: String) throws {
        try JSONEncoder().encode(ManualUpdate(metadata: metadata, reason: reason)).write(to: failure, options: .atomic)
    }

    private func showManual(_ release: ReleaseUpdate, file: URL, reason: String) {
        manual = (release, file)
        status = "\(release.version) · \(reason)"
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
        guard let (release, file) = manual else { return }
        canOpen = false
        Task {
            do {
                let copy = try await release.manualCopy(file, app: bundle.bundleURL)
                guard manual?.0.digest == release.digest else { return }
                canOpen = true
                if !NSWorkspace.shared.open(copy) {
                    status = "无法打开安装包，已在访达中显示"
                    NSWorkspace.shared.activateFileViewerSelecting([copy])
                }
            } catch {
                guard manual?.0.digest == release.digest else { return }
                manual = nil
                status = "安装包或系统安全检查未通过，未打开"
            }
        }
    }
}

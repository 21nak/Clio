import Foundation
import OSLog

@MainActor
package final class AutomaticUpdater {
    private let bundle: Bundle
    private let session: URLSession
    private var worker: Task<Void, Never>?
    private var pending: SignedUpdate?
    private let log = Logger(subsystem: "com.clio.app", category: "updates")

    package init(bundle: Bundle = .main, session: URLSession = URLSession(configuration: .ephemeral)) {
        self.bundle = bundle
        self.session = session
    }

    private var current: String? {
        bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    package func setEnabled(_ enabled: Bool) {
        guard enabled else {
            worker?.cancel()
            worker = nil
            pending = nil
            return
        }
        guard worker == nil, let current else { return }
        let key = (bundle.object(forInfoDictionaryKey: "ClioUpdatePublicKey") as? String).flatMap { Data(base64Encoded: $0) }
        worker = Task { [weak self, session, log] in
            while !Task.isCancelled {
                do {
                    if let release = try await ReleaseUpdate.check(current: current, session: session) {
                        try Task.checkCancellation()
                        let update = try await release.fetch(session: session, publicKey: key)
                        try Task.checkCancellation()
                        self?.pending = update
                        return
                    }
                } catch {
                    if Task.isCancelled { return }
                    log.info("Background update not staged: \(error.localizedDescription, privacy: .private)")
                }
                do { try await Task.sleep(for: .seconds(86400)) } catch { return }
            }
        }
    }

    package func finishOnQuit(enabled: Bool) {
        let update = pending
        setEnabled(false)
        guard enabled, let update, let current else { return }
        do {
            try update.install(over: bundle.bundleURL, current: current)
        } catch {
            log.error("Update not installed: \(error.localizedDescription, privacy: .private)")
        }
    }
}

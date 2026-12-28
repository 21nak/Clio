import AppKit
import ClipCapture
import ClipCore
import ClipEnrichment
import ClipStorage
import ClipUI
import Foundation
import os

@MainActor
final class DependencyContainer {
    private static let logger = Logger(subsystem: "com.clio.app", category: "App")
    private nonisolated static let lastRebuiltDedupPolicyKey = "com.clio.lastRebuiltDedupPolicy.v1"
    let settingsStore: SettingsStore
    let storage: DatabaseManager
    let privacyGuard: PrivacyGuard
    let ocrWorker: VisionOCRWorker
    let linkWorker: LinkMetadataWorker
    let monitor: PasteboardMonitor
    let pasteExecutor: PasteExecutor
    let shelfController: ShelfWindowController
    let settingsWindowController: SettingsWindowController
    let hotKeyManager: GlobalHotKeyManager
    let statusBarController: StatusBarController

    private let updater = AutomaticUpdater()
    var restarting: Bool { updater.restarting }
    private var gcTimer: Timer?
    private var registeredHotKey: HotKeyCombo
    private var activeDeduplicationPolicy: DeduplicationPolicy

    init() throws {
        self.settingsStore = SettingsStore()
        let initialSettings = settingsStore.current
        self.registeredHotKey = initialSettings.toggleShelfHotKey
        self.activeDeduplicationPolicy = initialSettings.deduplicationPolicy

        self.storage = try DatabaseManager()
        self.privacyGuard = PrivacyGuard(ignoredBundleIDs: initialSettings.ignoredBundleIDs)
        self.ocrWorker = VisionOCRWorker(storage: storage)
        self.linkWorker = LinkMetadataWorker(storage: storage)

        let storeRef = self.settingsStore
        self.monitor = PasteboardMonitor(
            storage: storage,
            privacyGuard: privacyGuard,
            ocrService: ocrWorker,
            linkService: linkWorker,
            recordImagesProvider: { storeRef.current.recordImages },
            deduplicationPolicyProvider: {
                storeRef.current.deduplicationPolicy
            }
        )

        self.pasteExecutor = PasteExecutor(
            storage: storage,
            monitor: monitor,
            pasteDelayMilliseconds: initialSettings.pasteDelayMilliseconds,
            moveToTopOnPaste: initialSettings.moveToTopOnPaste
        )

        self.shelfController = ShelfWindowController(
            storage: storage,
            pasteExecutor: pasteExecutor
        )
        self.shelfController.setHideFromScreenCapture(initialSettings.hideFromScreenCapture)

        let shelf = self.shelfController
        self.settingsWindowController = SettingsWindowController(
            updater: updater,
            settingsStore: settingsStore,
            storage: storage,
            onDataChanged: { [weak shelf] in
                shelf?.reloadIfVisible()
            }
        )

        self.hotKeyManager = GlobalHotKeyManager()

        let settingsWin = self.settingsWindowController
        self.statusBarController = StatusBarController(
            privacyGuard: privacyGuard,
            storage: storage,
            onToggleShelf: { [weak shelf] in
                shelf?.toggle()
            },
            onOpenSettings: { [weak settingsWin] in
                settingsWin?.show()
            },
            onHistoryCleared: { [weak shelf] in
                shelf?.reloadIfVisible()
            }
        )

        let guardEngine = self.privacyGuard
        let statusBar = self.statusBarController
        self.shelfController.onOpenSettings = { [weak settingsWin] in
            settingsWin?.show()
        }
        self.shelfController.isMonitoringPaused = {
            guardEngine.isPaused
        }
        self.shelfController.onTogglePause = { [weak statusBar] in
            if guardEngine.isPaused {
                guardEngine.resume()
                ToastHUD.shared.show(message: "已恢复剪贴板监听", duration: 1.5)
            } else {
                guardEngine.pause(for: .untilResumed)
                ToastHUD.shared.show(message: "已暂停剪贴板监听（需手动恢复）", duration: 1.8)
            }
            statusBar?.updateIcon()
        }

        // Live refresh shelf when clipboard, OCR, or link metadata updates
        self.monitor.onClipCaptured = { [weak shelf] _ in
            Task { @MainActor in
                shelf?.reloadIfVisible()
            }
        }
        self.ocrWorker.onOCRCompleted = { [weak shelf] _, _ in
            Task { @MainActor in
                shelf?.reloadIfVisible()
            }
        }
        self.linkWorker.onMetadataUpdated = { [weak shelf] _ in
            Task { @MainActor in
                shelf?.reloadIfVisible()
            }
        }

        // Propagate live settings changes to services
        let executor = self.pasteExecutor
        let storageRef = self.storage
        self.settingsStore.onChange = { [weak self, weak shelf] updated in
            guardEngine.setIgnoredBundleIDs(updated.ignoredBundleIDs)
            executor.pasteDelayMilliseconds = updated.pasteDelayMilliseconds
            executor.moveToTopOnPaste = updated.moveToTopOnPaste
            let newHotKey = updated.toggleShelfHotKey
            let newDedupPolicy = updated.deduplicationPolicy
            Task { @MainActor in
                shelf?.setHideFromScreenCapture(updated.hideFromScreenCapture)
                guard let self else { return }
                self.updater.setEnabled(self.settingsStore.current.automaticUpdates)
                if self.activeDeduplicationPolicy != newDedupPolicy {
                    self.activeDeduplicationPolicy = newDedupPolicy
                    let policyData = try? JSONEncoder().encode(newDedupPolicy)
                    DispatchQueue.global(qos: .utility).async {
                        if (try? storageRef.rebuildDedupKeys(policy: newDedupPolicy)) != nil,
                           let policyData {
                            UserDefaults.standard.set(policyData, forKey: Self.lastRebuiltDedupPolicyKey)
                        }
                    }
                }
                guard self.registeredHotKey != newHotKey else { return }
                self.registeredHotKey = newHotKey
                self.registerHotKey()
            }
        }
    }

    private func registerHotKey() {
        let combo = settingsStore.current.toggleShelfHotKey
        let registered = hotKeyManager.register(keyCode: combo.keyCode, modifiers: combo.carbonModifiers) { [weak shelfController] in
            shelfController?.toggle()
        }
        if !registered {
            Self.logger.error("Failed to register global hotkey \(combo.displayString, privacy: .public) (keyCode=\(combo.keyCode), modifiers=0x\(String(combo.carbonModifiers, radix: 16), privacy: .public))")
        }
    }

    private var idleForUpdate: Bool {
        settingsStore.current.automaticUpdates && !shelfController.isVisible && !settingsWindowController.isVisible
            && !statusBarController.menuOpen && NSApp.modalWindow == nil && !pasteExecutor.isPasting
            && monitor.idleForUpdate
            && CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: UInt32.max)!) >= 10
    }

    func startServices() {
        monitor.start()
        registerHotKey()
        updater.isIdle = { [weak self] in self?.idleForUpdate == true }
        updater.launch = { [weak self] in
            guard let self else { throw CancellationError() }
            self.hotKeyManager.unregister()
            do {
                try await AutomaticUpdater.relaunch(Bundle.main.bundleURL)
            } catch {
                self.registerHotKey()
                throw error
            }
        }
        updater.setEnabled(settingsStore.current.automaticUpdates)

        let storageRef = self.storage
        let initialDedupPolicy = settingsStore.current.deduplicationPolicy
        let currentPolicyData = try? JSONEncoder().encode(initialDedupPolicy)
        let lastPolicy = UserDefaults.standard.data(forKey: Self.lastRebuiltDedupPolicyKey)
            .flatMap { try? JSONDecoder().decode(DeduplicationPolicy.self, from: $0) }
        let needsFullDedupRebuild = (lastPolicy != initialDedupPolicy)
        DispatchQueue.global(qos: .background).async {
            _ = try? storageRef.compactLegacyStorage()
            if needsFullDedupRebuild {
                if (try? storageRef.rebuildDedupKeys(policy: initialDedupPolicy)) != nil,
                   let currentPolicyData {
                    UserDefaults.standard.set(currentPolicyData, forKey: Self.lastRebuiltDedupPolicyKey)
                }
            } else {
                try? storageRef.rebuildMissingDedupKeys(policy: initialDedupPolicy)
            }
        }

        runRetentionGC()
        gcTimer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.runRetentionGC()
            }
        }
    }

    func stopServices() {
        gcTimer?.invalidate()
        gcTimer = nil
        monitor.stop()
        hotKeyManager.unregister()
        updater.setEnabled(false)
    }

    private func runRetentionGC() {
        let storage = self.storage
        let policy = self.settingsStore.current.retentionPolicy
        DispatchQueue.global(qos: .background).async {
            _ = try? storage.runGarbageCollection(policy: policy, now: Date().timeIntervalSince1970)
        }
    }
}

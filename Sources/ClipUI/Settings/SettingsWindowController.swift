import AppKit
import ClipCore
import SwiftUI

@MainActor
public final class SettingsWindowController {
    private let settingsStore: SettingsStore
    private let storage: any ClipStorageProtocol
    private let onDataChanged: () -> Void
    private var window: NSWindow?

    package var isVisible: Bool { window?.isVisible == true }
    private let updater: AutomaticUpdater

    package init(
        updater: AutomaticUpdater,
        settingsStore: SettingsStore,
        storage: any ClipStorageProtocol,
        onDataChanged: @escaping () -> Void
    ) {
        self.updater = updater
        self.settingsStore = settingsStore
        self.storage = storage
        self.onDataChanged = onDataChanged
    }

    public func show() {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
            return
        }

        let vm = SettingsViewModel(
            settingsStore: settingsStore,
            storage: storage,
            onDataChanged: onDataChanged
        )
        let hosting = NSHostingController(rootView: SettingsView(viewModel: vm, updater: updater))
        let win = NSWindow(contentViewController: hosting)
        win.title = "Clio 偏好设置"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.styleMask = [.titled, .closable, .miniaturizable, .fullSizeContentView]
        win.isMovableByWindowBackground = true
        win.backgroundColor = .clear
        win.isOpaque = false
        win.isReleasedWhenClosed = false
        win.setContentSize(NSSize(width: 680, height: 540))
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        self.window = win
    }
}

import AppKit
@preconcurrency import ApplicationServices
import Carbon.HIToolbox
import ClipCore
import Foundation

public final class PasteExecutor: @unchecked Sendable {
    private let storage: any ClipStorageProtocol
    private weak var monitor: PasteboardMonitor?
    public var pasteDelayMilliseconds: Int
    public var moveToTopOnPaste: Bool

    public init(
        storage: any ClipStorageProtocol,
        monitor: PasteboardMonitor?,
        pasteDelayMilliseconds: Int = 70,
        moveToTopOnPaste: Bool = true
    ) {
        self.storage = storage
        self.monitor = monitor
        self.pasteDelayMilliseconds = pasteDelayMilliseconds
        self.moveToTopOnPaste = moveToTopOnPaste
    }

    public static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        if prompt {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        return AXIsProcessTrusted()
    }

    public static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @MainActor
    public func execute(
        item: ClipItem,
        mode: PasteMode,
        simulatePaste: Bool,
        targetApplication: NSRunningApplication?,
        completion: (@MainActor (PasteResult) -> Void)? = nil
    ) {
        do {
            try writeToPasteboard(item: item, mode: mode)
            if moveToTopOnPaste {
                try? storage.touchItem(id: item.id, at: Date().timeIntervalSince1970)
            }
        } catch {
            completion?(.failed(error.localizedDescription))
            return
        }

        // Release Clio activation immediately so the target app regains keyboard focus cleanly
        if NSApplication.shared.isActive {
            NSApplication.shared.deactivate()
        }
        if let targetApplication,
           targetApplication.bundleIdentifier != Bundle.main.bundleIdentifier {
            targetApplication.activate(options: [])
        }

        guard simulatePaste else {
            completion?(.copiedOnly)
            return
        }

        guard Self.isAccessibilityTrusted(prompt: false) else {
            completion?(.copiedOnlyAccessibilityDenied)
            return
        }

        let delayMs = max(30, min(pasteDelayMilliseconds, 250))
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs)) {
            let success = Self.postCommandV()
            completion?(success ? .pasted : .failed("CGEvent 模拟粘贴失败"))
        }
    }

    @MainActor
    private func writeToPasteboard(item: ClipItem, mode: PasteMode) throws {
        let pb = NSPasteboard.general
        pb.clearContents()

        let internalType = NSPasteboard.PasteboardType(ClioConstants.internalSourceUTI)

        switch mode {
        case .plainText:
            let text = item.plainText ?? item.title
            pb.setString(text, forType: .string)
            pb.setData(Data([1]), forType: internalType)

        case .originalFormat:
            let reps = try storage.fetchRepresentations(forItemID: item.id)

            if item.contentType == .file, let paths = item.previewMeta.filePaths, !paths.isEmpty {
                let urls = paths.map { URL(fileURLWithPath: $0) as NSURL }
                pb.writeObjects(urls)
                pb.setData(Data([1]), forType: internalType)
            } else if !reps.isEmpty {
                let pbItem = NSPasteboardItem()
                var wroteAny = false
                for rep in reps {
                    if let data = try storage.loadRepresentationData(rep) {
                        pbItem.setData(data, forType: NSPasteboard.PasteboardType(rep.uti))
                        wroteAny = true
                    }
                }
                pbItem.setData(Data([1]), forType: internalType)
                if wroteAny {
                    pb.writeObjects([pbItem])
                } else if let text = item.plainText {
                    pb.setString(text, forType: .string)
                    pb.setData(Data([1]), forType: internalType)
                }
            } else if let text = item.plainText {
                pb.setString(text, forType: .string)
                pb.setData(Data([1]), forType: internalType)
            }
        }

        monitor?.markInternalChangeCount(pb.changeCount)
    }

    /// Maccy-verified HID tap Cmd+V injection (reliable across browsers, Electron, terminals & native inputs).
    private static func postCommandV() -> Bool {
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            return false
        }
        source.localEventsSuppressionInterval = 0.0

        let vKeyCode = CGKeyCode(kVK_ANSI_V)
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: false) else {
            return false
        }

        // Explicitly clean modifier flags to .maskCommand so Shift/Option from Shift+Enter never leak
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand

        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        return true
    }
}

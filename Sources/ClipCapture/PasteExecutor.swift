import AppKit
@preconcurrency import ApplicationServices
import Carbon.HIToolbox
import ClipCore
import Foundation

public struct PasteTargetContext: Sendable, Equatable {
    public let bundleIdentifier: String?
    public let focusedElementRole: String?
    public let focusedElementSubrole: String?
    public let focusedWindowRole: String?
    public let focusedWindowSubrole: String?
    public let hasStandardWindowForFocusedElement: Bool

    public init(
        bundleIdentifier: String?,
        focusedElementRole: String? = nil,
        focusedElementSubrole: String? = nil,
        focusedWindowRole: String? = nil,
        focusedWindowSubrole: String? = nil,
        hasStandardWindowForFocusedElement: Bool = false
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.focusedElementRole = focusedElementRole
        self.focusedElementSubrole = focusedElementSubrole
        self.focusedWindowRole = focusedWindowRole
        self.focusedWindowSubrole = focusedWindowSubrole
        self.hasStandardWindowForFocusedElement = hasStandardWindowForFocusedElement
    }
}

public final class PasteExecutor: @unchecked Sendable {
    private static let finderBundleID = "com.apple.finder"
    private static let textInputAXRoles: Set<String> = [
        "AXTextField",
        "AXTextArea",
        "AXSearchField",
        "AXComboBox",
        "AXWebArea"
    ]

    private let storage: any ClipStorageProtocol
    private weak var monitor: PasteboardMonitor?
    @MainActor private var pendingPastes = 0
    @MainActor package var isPasting: Bool { pendingPastes > 0 }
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

    /// Suppresses simulated Cmd+V when the target is macOS Desktop (Finder without an active text field
    /// or standard Finder folder window), preventing Finder from pasting files/clippings onto the Desktop.
    public static func shouldSuppressSimulatedPaste(for target: PasteTargetContext) -> Bool {
        guard target.bundleIdentifier?.lowercased() == finderBundleID else {
            return false
        }

        if let role = target.focusedElementRole, textInputAXRoles.contains(role) {
            return false
        }
        if target.focusedElementSubrole == "AXSearchField" {
            return false
        }

        // In a regular Finder folder window, both the focused window and the focused element's window
        // are AXStandardWindow. On Desktop, there is no focused AXStandardWindow.
        let inStandardFinderWindow = target.hasStandardWindowForFocusedElement
            && target.focusedWindowSubrole == "AXStandardWindow"
        return !inStandardFinderWindow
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
                let storageRef = self.storage
                let itemID = item.id
                let now = Date().timeIntervalSince1970
                DispatchQueue.global(qos: .utility).async {
                    try? storageRef.touchItem(id: itemID, at: now)
                }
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
        pendingPastes += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs)) {
            defer { self.pendingPastes -= 1 }
            let activeTarget = NSWorkspace.shared.frontmostApplication ?? targetApplication
            let targetContext = Self.inspectTargetContext(for: activeTarget)
            if Self.shouldSuppressSimulatedPaste(for: targetContext) {
                completion?(.copiedOnly)
                return
            }

            let success = Self.postCommandV()
            completion?(success ? .pasted : .failed("CGEvent 模拟粘贴失败"))
        }
    }

    @MainActor
    private static func inspectTargetContext(for app: NSRunningApplication?) -> PasteTargetContext {
        let bundleID = app?.bundleIdentifier
        guard bundleID?.lowercased() == finderBundleID, let pid = app?.processIdentifier else {
            return PasteTargetContext(bundleIdentifier: bundleID)
        }

        let appElement = AXUIElementCreateApplication(pid)

        var focusedUIValue: CFTypeRef?
        let focusedUIElement: AXUIElement? = {
            guard AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &focusedUIValue) == .success,
                  let ref = focusedUIValue,
                  CFGetTypeID(ref) == AXUIElementGetTypeID() else {
                return nil
            }
            return (ref as! AXUIElement)
        }()

        let focusedRole = focusedUIElement.flatMap { copyStringAttribute($0, kAXRoleAttribute as CFString) }
        let focusedSubrole = focusedUIElement.flatMap { copyStringAttribute($0, kAXSubroleAttribute as CFString) }

        var hasStandardWindowForElement = false
        if let focusedUIElement {
            var elemWinValue: CFTypeRef?
            if AXUIElementCopyAttributeValue(focusedUIElement, kAXWindowAttribute as CFString, &elemWinValue) == .success,
               let ref = elemWinValue,
               CFGetTypeID(ref) == AXUIElementGetTypeID() {
                let winElem = (ref as! AXUIElement)
                let winSubrole = copyStringAttribute(winElem, kAXSubroleAttribute as CFString)
                hasStandardWindowForElement = (winSubrole == "AXStandardWindow")
            }
        }

        var focusedWindowValue: CFTypeRef?
        let focusedWindow: AXUIElement? = {
            guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedWindowValue) == .success,
                  let ref = focusedWindowValue,
                  CFGetTypeID(ref) == AXUIElementGetTypeID() else {
                return nil
            }
            return (ref as! AXUIElement)
        }()

        let windowRole = focusedWindow.flatMap { copyStringAttribute($0, kAXRoleAttribute as CFString) }
        let windowSubrole = focusedWindow.flatMap { copyStringAttribute($0, kAXSubroleAttribute as CFString) }

        return PasteTargetContext(
            bundleIdentifier: bundleID,
            focusedElementRole: focusedRole,
            focusedElementSubrole: focusedSubrole,
            focusedWindowRole: windowRole,
            focusedWindowSubrole: windowSubrole,
            hasStandardWindowForFocusedElement: hasStandardWindowForElement
        )
    }

    private static func copyStringAttribute(_ element: AXUIElement, _ attribute: CFString) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
            return nil
        }
        return value as? String
    }

    @MainActor
    private func writeToPasteboard(item: ClipItem, mode: PasteMode) throws {
        let pb = NSPasteboard.general
        pb.clearContents()

        let internalType = NSPasteboard.PasteboardType(ClioConstants.internalSourceUTI)

        switch mode {
        case .plainText:
            let fullText = (try? storage.fetchClip(id: item.id))?.plainText ?? item.plainText ?? item.title
            pb.setString(fullText, forType: .string)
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
                var wroteRasterImage = false
                for rep in reps {
                    if let data = try storage.loadRepresentationData(rep) {
                        pbItem.setData(data, forType: NSPasteboard.PasteboardType(rep.uti))
                        wroteAny = true
                        if ImageTypeSupport.isImageUTI(rep.uti) {
                            wroteRasterImage = true
                        }
                    }
                }
                // For single-image-file items classified as .image, also provide raster image bytes if available
                if item.contentType == .image,
                   !wroteRasterImage,
                   let path = item.previewMeta.filePaths?.first,
                   FileManager.default.fileExists(atPath: path),
                   let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
                    let ext = URL(fileURLWithPath: path).pathExtension
                    let uti = ImageTypeSupport.uti(forFileExtension: ext) ?? "public.png"
                    pbItem.setData(data, forType: NSPasteboard.PasteboardType(uti))
                    wroteAny = true
                }
                pbItem.setData(Data([1]), forType: internalType)
                if wroteAny {
                    ClipboardImage.offerTIFF(on: pbItem)
                    pb.writeObjects([pbItem])
                } else if let text = (try? storage.fetchClip(id: item.id))?.plainText ?? item.plainText {
                    pb.setString(text, forType: .string)
                    pb.setData(Data([1]), forType: internalType)
                }
            } else if item.contentType == .image,
                      let path = item.previewMeta.filePaths?.first,
                      FileManager.default.fileExists(atPath: path) {
                let url = URL(fileURLWithPath: path)
                let pbItem = NSPasteboardItem()
                pbItem.setString(url.absoluteString, forType: .fileURL)
                if let data = try? Data(contentsOf: url) {
                    let uti = ImageTypeSupport.uti(forFileExtension: url.pathExtension) ?? "public.png"
                    pbItem.setData(data, forType: NSPasteboard.PasteboardType(uti))
                }
                pbItem.setData(Data([1]), forType: internalType)
                pb.writeObjects([pbItem])
            } else if let text = (try? storage.fetchClip(id: item.id))?.plainText ?? item.plainText {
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

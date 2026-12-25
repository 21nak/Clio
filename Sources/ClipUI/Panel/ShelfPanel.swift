import AppKit

public final class ShelfPanel: NSPanel {
    public static let defaultCollectionBehavior: NSWindow.CollectionBehavior = [
        .moveToActiveSpace,
        .fullScreenAuxiliary,
        .ignoresCycle
    ]

    public var onKeyDown: ((NSEvent) -> Bool)?
    public var onFlagsChanged: ((NSEvent.ModifierFlags) -> Void)?

    private var lastHandledKeyTimestamp: TimeInterval = -1

    public init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        applySpaceConfiguration()
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isMovable = false
        isReleasedWhenClosed = false
        // Hide shelf from screen recording and screen sharing
        sharingType = .none
    }

    public func applySpaceConfiguration() {
        level = .statusBar
        collectionBehavior = Self.defaultCollectionBehavior
    }

    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    public override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown {
            if event.timestamp != lastHandledKeyTimestamp,
               let onKeyDown, onKeyDown(event) {
                lastHandledKeyTimestamp = event.timestamp
                return
            }
        } else if event.type == .flagsChanged {
            onFlagsChanged?(event.modifierFlags.intersection(.deviceIndependentFlagsMask))
        }
        super.sendEvent(event)
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, event.timestamp != lastHandledKeyTimestamp {
            if let onKeyDown, onKeyDown(event) {
                lastHandledKeyTimestamp = event.timestamp
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    public override func keyDown(with event: NSEvent) {
        if event.timestamp != lastHandledKeyTimestamp,
           let onKeyDown, onKeyDown(event) {
            lastHandledKeyTimestamp = event.timestamp
            return
        }
        super.keyDown(with: event)
    }
}

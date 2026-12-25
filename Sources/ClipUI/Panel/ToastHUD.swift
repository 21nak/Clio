import AppKit
import os

@MainActor
public final class ToastHUD {
    public static let shared = ToastHUD()
    private static let logger = Logger(subsystem: "com.clio.app", category: "ToastHUD")

    private var panel: NSPanel?
    private var dismissWorkItem: DispatchWorkItem?

    private init() {}

    package var currentPanel: NSPanel? { panel }

    private static func makePanel(frame: NSRect) -> NSPanel {
        let hudPanel = NSPanel(
            contentRect: frame,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        hudPanel.isFloatingPanel = true
        hudPanel.level = .statusBar
        hudPanel.collectionBehavior = ShelfPanel.defaultCollectionBehavior
        hudPanel.isOpaque = false
        hudPanel.backgroundColor = .clear
        hudPanel.hasShadow = true
        hudPanel.ignoresMouseEvents = true
        hudPanel.sharingType = .none
        return hudPanel
    }

    public func show(message: String, duration: TimeInterval = 2.4) {
        dismissWorkItem?.cancel()

        let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screen else { return }

        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        let textSize = (message as NSString).size(withAttributes: [.font: font])
        let width = min(max(textSize.width + 40, 220), 560)
        let height: CGFloat = 40

        let originX = screen.frame.midX - width / 2
        let originY = screen.visibleFrame.minY + 60
        let frame = NSRect(x: originX, y: originY, width: width, height: height)

        var hudPanel: NSPanel
        if let existing = panel {
            hudPanel = existing
            hudPanel.setFrame(frame, display: true)
            hudPanel.level = .statusBar
            hudPanel.collectionBehavior = ShelfPanel.defaultCollectionBehavior
        } else {
            hudPanel = Self.makePanel(frame: frame)
            panel = hudPanel
        }

        let visualEffect = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
        visualEffect.material = .hudWindow
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active
        visualEffect.wantsLayer = true
        visualEffect.layer?.cornerRadius = height / 2
        visualEffect.layer?.masksToBounds = true

        let label = NSTextField(labelWithString: message)
        label.font = font
        label.textColor = .labelColor
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        visualEffect.addSubview(label)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor, constant: -16),
            label.centerYAnchor.constraint(equalTo: visualEffect.centerYAnchor)
        ])

        hudPanel.contentView = visualEffect
        hudPanel.alphaValue = 0
        hudPanel.orderFrontRegardless()

        if !hudPanel.isOnActiveSpace {
            Self.logger.warning("ToastHUD detached from active Space after orderFrontRegardless; rebuilding window")
            hudPanel.orderOut(nil)
            hudPanel.contentView = NSView()
            hudPanel.close()
            let fresh = Self.makePanel(frame: frame)
            fresh.contentView = visualEffect
            fresh.alphaValue = 0
            panel = fresh
            hudPanel = fresh
            hudPanel.orderFrontRegardless()
        }

        let activePanel = hudPanel
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            activePanel.animator().alphaValue = 1
        }

        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.panel === activePanel else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.25
                activePanel.animator().alphaValue = 0
            }, completionHandler: {
                Task { @MainActor in
                    guard self.panel === activePanel else { return }
                    activePanel.orderOut(nil)
                }
            })
        }
        dismissWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: workItem)
    }
}

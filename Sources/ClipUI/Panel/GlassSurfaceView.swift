import AppKit
import Foundation

public enum GlassVariant {
    case shelfClear
    case regularPill
    case interactiveControl
}

/// Outer shelf uses native macOS 26+ `NSGlassEffectView` (single layer, per Apple Liquid Glass HIG).
/// Inner pills and controls strictly use pure `CALayer` adaptive surfaces (never nested Glass-on-Glass).
@MainActor
public final class GlassSurfaceView: NSView {
    public let contentContainer = NSView()
    private let variant: GlassVariant
    private let cornerRadiusValue: CGFloat
    private let customTint: NSColor?
    private let surfaceLayerView = NSView()
    private var fallbackVisualEffect: NSVisualEffectView?

    public init(
        variant: GlassVariant,
        cornerRadius: CGFloat,
        tintColor: NSColor? = nil
    ) {
        self.variant = variant
        self.cornerRadiusValue = cornerRadius
        self.customTint = tintColor
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        setupBackdrop()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func setupBackdrop() {
        switch variant {
        case .shelfClear:
            // Only the outer shelf container uses NSGlassEffectView (zero nested glass inside)
            if #available(macOS 26.0, *) {
                let glass = NSGlassEffectView()
                glass.translatesAutoresizingMaskIntoConstraints = false
                glass.style = .regular
                glass.cornerRadius = cornerRadiusValue
                glass.tintColor = customTint ?? Self.defaultShelfTintColor
                glass.contentView = contentContainer
                addSubview(glass)
                NSLayoutConstraint.activate([
                    glass.topAnchor.constraint(equalTo: topAnchor),
                    glass.bottomAnchor.constraint(equalTo: bottomAnchor),
                    glass.leadingAnchor.constraint(equalTo: leadingAnchor),
                    glass.trailingAnchor.constraint(equalTo: trailingAnchor)
                ])
            } else {
                let vfx = NSVisualEffectView()
                vfx.translatesAutoresizingMaskIntoConstraints = false
                vfx.material = .hudWindow
                vfx.blendingMode = .behindWindow
                vfx.state = .active
                vfx.wantsLayer = true
                vfx.layer?.cornerRadius = cornerRadiusValue
                vfx.layer?.cornerCurve = .continuous
                vfx.layer?.masksToBounds = true
                fallbackVisualEffect = vfx

                addSubview(vfx)
                vfx.addSubview(contentContainer)
                NSLayoutConstraint.activate([
                    vfx.topAnchor.constraint(equalTo: topAnchor),
                    vfx.bottomAnchor.constraint(equalTo: bottomAnchor),
                    vfx.leadingAnchor.constraint(equalTo: leadingAnchor),
                    vfx.trailingAnchor.constraint(equalTo: trailingAnchor),

                    contentContainer.topAnchor.constraint(equalTo: vfx.topAnchor),
                    contentContainer.bottomAnchor.constraint(equalTo: vfx.bottomAnchor),
                    contentContainer.leadingAnchor.constraint(equalTo: vfx.leadingAnchor),
                    contentContainer.trailingAnchor.constraint(equalTo: vfx.trailingAnchor)
                ])
            }

            // Crisp 1px outer rim inside contentContainer
            surfaceLayerView.wantsLayer = true
            surfaceLayerView.layer?.cornerRadius = cornerRadiusValue
            surfaceLayerView.layer?.cornerCurve = .continuous
            surfaceLayerView.layer?.borderWidth = 1
            surfaceLayerView.translatesAutoresizingMaskIntoConstraints = false
            contentContainer.addSubview(surfaceLayerView)
            NSLayoutConstraint.activate([
                surfaceLayerView.topAnchor.constraint(equalTo: contentContainer.topAnchor),
                surfaceLayerView.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
                surfaceLayerView.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
                surfaceLayerView.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor)
            ])

        case .regularPill, .interactiveControl:
            // Pure high-performance CALayer surface (NO nested NSGlassEffectView)
            surfaceLayerView.wantsLayer = true
            surfaceLayerView.layer?.cornerRadius = cornerRadiusValue
            surfaceLayerView.layer?.cornerCurve = .continuous
            surfaceLayerView.layer?.masksToBounds = true
            surfaceLayerView.layer?.borderWidth = 1
            surfaceLayerView.translatesAutoresizingMaskIntoConstraints = false
            addSubview(surfaceLayerView)
            surfaceLayerView.addSubview(contentContainer)

            NSLayoutConstraint.activate([
                surfaceLayerView.topAnchor.constraint(equalTo: topAnchor),
                surfaceLayerView.bottomAnchor.constraint(equalTo: bottomAnchor),
                surfaceLayerView.leadingAnchor.constraint(equalTo: leadingAnchor),
                surfaceLayerView.trailingAnchor.constraint(equalTo: trailingAnchor),

                contentContainer.topAnchor.constraint(equalTo: surfaceLayerView.topAnchor),
                contentContainer.bottomAnchor.constraint(equalTo: surfaceLayerView.bottomAnchor),
                contentContainer.leadingAnchor.constraint(equalTo: surfaceLayerView.leadingAnchor),
                contentContainer.trailingAnchor.constraint(equalTo: surfaceLayerView.trailingAnchor)
            ])
        }

        updateAppearance()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        switch variant {
        case .shelfClear:
            surfaceLayerView.layer?.backgroundColor = NSColor.clear.cgColor
            surfaceLayerView.layer?.borderColor = isDark
                ? NSColor.white.withAlphaComponent(0.20).cgColor
                : NSColor.black.withAlphaComponent(0.12).cgColor

        case .regularPill:
            // High-contrast frosted pill (e.g. image dimensions badge)
            surfaceLayerView.layer?.backgroundColor = (customTint ?? (isDark
                ? NSColor(srgbRed: 0.14, green: 0.14, blue: 0.17, alpha: 0.84)
                : NSColor.white.withAlphaComponent(0.88))).cgColor
            surfaceLayerView.layer?.borderColor = isDark
                ? NSColor.white.withAlphaComponent(0.20).cgColor
                : NSColor.black.withAlphaComponent(0.12).cgColor

        case .interactiveControl:
            // High-contrast search capsule / active filter chip
            surfaceLayerView.layer?.backgroundColor = (customTint ?? (isDark
                ? NSColor.white.withAlphaComponent(0.14)
                : NSColor.white.withAlphaComponent(0.86))).cgColor
            surfaceLayerView.layer?.borderColor = isDark
                ? NSColor.white.withAlphaComponent(0.22).cgColor
                : NSColor.black.withAlphaComponent(0.12).cgColor
        }
    }

    private static let defaultShelfTintColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.10, green: 0.10, blue: 0.12, alpha: 0.38)
            : NSColor(srgbRed: 0.92, green: 0.93, blue: 0.95, alpha: 0.42)
    }
}

/// Lightweight plain NSView toolbar host (strictly avoids nested NSGlassEffectContainerView inside outer glass).
@MainActor
public final class GlassContainerHost: NSView {
    public let contentContainer = NSView()

    public init(spacing: CGFloat = 8) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(contentContainer)
        NSLayoutConstraint.activate([
            contentContainer.topAnchor.constraint(equalTo: topAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: bottomAnchor),
            contentContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: trailingAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}

/// High-contrast pure-CALayer circular icon button with crisp visibility on both white and dark backgrounds.
@MainActor
public final class GlassIconButton: NSView {
    private let imageView = NSImageView()
    private var trackingArea: NSTrackingArea?
    private var isHovered: Bool = false

    public var onClick: (() -> Void)?

    public init(symbolName: String, pointSize: CGFloat = 14, weight: NSFont.Weight = .medium, diameter: CGFloat = 28, toolTip: String? = nil) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = diameter / 2
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0
        translatesAutoresizingMaskIntoConstraints = false
        self.toolTip = toolTip

        let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
        let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: toolTip)?
            .withSymbolConfiguration(cfg)
        img?.isTemplate = true
        imageView.image = img
        imageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: diameter),
            heightAnchor.constraint(equalToConstant: diameter),
            imageView.centerXAnchor.constraint(equalTo: centerXAnchor),
            imageView.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])

        updateVisualState(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateVisualState(animated: false)
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    public override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateVisualState(animated: true)
    }

    public override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateVisualState(animated: true)
    }

    public override func mouseDown(with event: NSEvent) {
        animateScale(0.92, duration: 0.08)
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.backgroundColor = isDark
            ? NSColor.white.withAlphaComponent(0.26).cgColor
            : NSColor.black.withAlphaComponent(0.18).cgColor
    }

    public override func mouseUp(with event: NSEvent) {
        animateScale(1.0, duration: 0.14)
        updateVisualState(animated: true)
        let loc = convert(event.locationInWindow, from: nil)
        if bounds.contains(loc) {
            onClick?()
        }
    }

    private func updateVisualState(animated: Bool) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let iconTint = isDark
            ? NSColor.white
            : NSColor(srgbRed: 0.102, green: 0.102, blue: 0.118, alpha: 1.0) // #1A1A1E

        let apply = {
            if self.isHovered {
                self.layer?.backgroundColor = isDark
                    ? NSColor.white.withAlphaComponent(0.14).cgColor
                    : NSColor.black.withAlphaComponent(0.08).cgColor
            } else {
                self.layer?.backgroundColor = NSColor.clear.cgColor
            }
            self.imageView.contentTintColor = iconTint
        }

        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                ctx.allowsImplicitAnimation = true
                apply()
            }
        } else {
            apply()
        }
    }

    private func animateScale(_ scale: CGFloat, duration: TimeInterval) {
        guard let layer else { return }
        let midX = bounds.midX
        let midY = bounds.midY
        var t = CATransform3DIdentity
        t = CATransform3DTranslate(t, midX, midY, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        t = CATransform3DTranslate(t, -midX, -midY, 0)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = duration
            ctx.allowsImplicitAnimation = true
            layer.transform = t
        }
    }
}

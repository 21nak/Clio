import AppKit
import ClipCore
import Foundation
import QuartzCore

// MARK: - Hairline Toolbar Divider

@MainActor
final class ToolbarHairlineDivider: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 0.5
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 1),
            heightAnchor.constraint(equalToConstant: 16)
        ])
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.backgroundColor = isDark
            ? NSColor.white.withAlphaComponent(0.18).cgColor
            : NSColor.black.withAlphaComponent(0.12).cgColor
    }
}

// MARK: - Content Type Filter Pill Button

@MainActor
private final class ContentTypeFilterPillButton: NSView {
    let contentType: ContentType
    let title: String

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private var trackingArea: NSTrackingArea?

    var isSelectedFilter: Bool = false {
        didSet {
            if oldValue != isSelectedFilter {
                updateToolTip()
                updateAccessibility()
                updateAppearance(animated: true)
            }
        }
    }

    private var isHovered: Bool = false {
        didSet {
            if oldValue != isHovered {
                updateAppearance(animated: true)
            }
        }
    }

    var onClick: (() -> Void)?

    init(contentType: ContentType, title: String) {
        self.contentType = contentType
        self.title = title
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)

        let cfg = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .medium)
        iconView.image = NSImage(systemSymbolName: contentType.symbolName, accessibilityDescription: title)?
            .withSymbolConfiguration(cfg)
        iconView.image?.isTemplate = true
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
        titleLabel.lineBreakMode = .byClipping
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(titleLabel)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 13),
            iconView.heightAnchor.constraint(equalToConstant: 13),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 4),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 28)
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        updateToolTip()
        updateAccessibility()
        updateAppearance(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func updateToolTip() {
        toolTip = isSelectedFilter
            ? "再次点击取消「\(title)」筛选（显示全部）"
            : "筛选：\(title)"
    }

    private func updateAccessibility() {
        setAccessibilityLabel(title)
        setAccessibilityValue(isSelectedFilter ? 1 : 0)
    }

    override func updateTrackingAreas() {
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

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance(animated: false)
    }

    private func updateAppearance(animated: Bool) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let primaryInk = isDark
            ? NSColor.white.withAlphaComponent(0.98)
            : NSColor(srgbRed: 0.06, green: 0.06, blue: 0.08, alpha: 0.96)
        let secondaryInk = isDark
            ? NSColor.white.withAlphaComponent(0.62)
            : NSColor(srgbRed: 0.14, green: 0.14, blue: 0.18, alpha: 0.64)
        let activeInk = isDark ? NSColor.white : NSColor.controlAccentColor

        let apply = {
            if self.isSelectedFilter {
                // Active pill surface is drawn by selectionIndicatorView underneath
                self.layer?.backgroundColor = NSColor.clear.cgColor
                self.titleLabel.textColor = activeInk
                self.titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
                self.iconView.contentTintColor = activeInk
            } else if self.isHovered {
                self.layer?.backgroundColor = isDark
                    ? NSColor.white.withAlphaComponent(0.10).cgColor
                    : NSColor.black.withAlphaComponent(0.05).cgColor
                self.titleLabel.textColor = primaryInk
                self.titleLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
                self.iconView.contentTintColor = primaryInk
            } else {
                self.layer?.backgroundColor = NSColor.clear.cgColor
                self.titleLabel.textColor = secondaryInk
                self.titleLabel.font = .systemFont(ofSize: 12.5, weight: .medium)
                self.iconView.contentTintColor = secondaryInk
            }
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
}

// MARK: - Content Type Filter Bar View

@MainActor
public final class ContentTypeFilterBarView: NSView {
    public static let filterOptions: [(title: String, type: ContentType)] = [
        ("文本", .text),
        ("图片", .image),
        ("链接", .link),
        ("文件", .file),
        ("颜色", .color),
        ("代码", .code)
    ]

    private let selectionIndicatorView = NSView()
    private let stackView = NSStackView()
    private var pillButtons: [ContentTypeFilterPillButton] = []
    public private(set) var selectedContentType: ContentType? = nil
    private static let appleSlideCurve = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

    public var onSelectContentType: ((ContentType?) -> Void)?

    package var filterTypes: [ContentType] {
        pillButtons.map(\.contentType)
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)

        selectionIndicatorView.wantsLayer = true
        selectionIndicatorView.layer?.cornerRadius = 14
        selectionIndicatorView.layer?.cornerCurve = .continuous
        selectionIndicatorView.layer?.shadowOffset = CGSize(width: 0, height: -1)
        selectionIndicatorView.alphaValue = 0
        selectionIndicatorView.isHidden = true
        addSubview(selectionIndicatorView)

        stackView.orientation = .horizontal
        stackView.alignment = .centerY
        stackView.spacing = 2
        stackView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stackView)

        for option in Self.filterOptions {
            let button = ContentTypeFilterPillButton(contentType: option.type, title: option.title)
            button.onClick = { [weak self] in
                self?.handlePillClicked(option.type)
            }
            stackView.addArrangedSubview(button)
            pillButtons.append(button)
        }

        NSLayoutConstraint.activate([
            stackView.leadingAnchor.constraint(equalTo: leadingAnchor),
            stackView.trailingAnchor.constraint(equalTo: trailingAnchor),
            stackView.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 32)
        ])

        updateIndicatorAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateIndicatorAppearance()
    }

    public override func layout() {
        super.layout()
        moveSelectionIndicator(animated: false)
    }

    package func simulateClick(on type: ContentType) {
        handlePillClicked(type)
    }

    private func handlePillClicked(_ type: ContentType) {
        let next: ContentType? = (selectedContentType == type) ? nil : type
        onSelectContentType?(next)
    }

    public func updateSelection(selectedType: ContentType?, animated: Bool = true) {
        selectedContentType = selectedType
        for button in pillButtons {
            button.isSelectedFilter = (button.contentType == selectedType)
        }
        layoutSubtreeIfNeeded()
        moveSelectionIndicator(animated: animated)
    }

    private func updateIndicatorAppearance() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let accent = NSColor.controlAccentColor

        if isDark {
            selectionIndicatorView.layer?.backgroundColor = accent.withAlphaComponent(0.28).cgColor
            selectionIndicatorView.layer?.borderWidth = 1.0
            selectionIndicatorView.layer?.borderColor = accent.withAlphaComponent(0.68).cgColor
            selectionIndicatorView.layer?.shadowColor = accent.cgColor
            selectionIndicatorView.layer?.shadowOpacity = 0.28
            selectionIndicatorView.layer?.shadowRadius = 6
        } else {
            selectionIndicatorView.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.95).cgColor
            selectionIndicatorView.layer?.borderWidth = 1.2
            selectionIndicatorView.layer?.borderColor = accent.withAlphaComponent(0.55).cgColor
            selectionIndicatorView.layer?.shadowColor = accent.cgColor
            selectionIndicatorView.layer?.shadowOpacity = 0.18
            selectionIndicatorView.layer?.shadowRadius = 6
        }
    }

    private func moveSelectionIndicator(animated: Bool) {
        updateIndicatorAppearance()
        guard let selectedContentType,
              let targetBtn = pillButtons.first(where: { $0.contentType == selectedContentType }),
              targetBtn.bounds.width > 0 else {
            if animated && !selectionIndicatorView.isHidden {
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.16
                    ctx.timingFunction = Self.appleSlideCurve
                    ctx.allowsImplicitAnimation = true
                    selectionIndicatorView.animator().alphaValue = 0
                }, completionHandler: { [weak self] in
                    Task { @MainActor in
                        guard let self, self.selectedContentType == nil else { return }
                        self.selectionIndicatorView.isHidden = true
                    }
                })
            } else {
                selectionIndicatorView.alphaValue = 0
                selectionIndicatorView.isHidden = true
            }
            return
        }

        let targetFrame = convert(targetBtn.bounds, from: targetBtn)
        let wasHidden = selectionIndicatorView.isHidden || selectionIndicatorView.frame.width == 0
        selectionIndicatorView.isHidden = false

        if animated && !wasHidden {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = Self.appleSlideCurve
                ctx.allowsImplicitAnimation = true
                selectionIndicatorView.animator().frame = targetFrame
                selectionIndicatorView.animator().alphaValue = 1
            }
        } else if animated && wasHidden {
            selectionIndicatorView.frame = targetFrame
            selectionIndicatorView.alphaValue = 0
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = Self.appleSlideCurve
                ctx.allowsImplicitAnimation = true
                selectionIndicatorView.animator().alphaValue = 1
            }
        } else {
            selectionIndicatorView.frame = targetFrame
            selectionIndicatorView.alphaValue = 1
        }
    }
}

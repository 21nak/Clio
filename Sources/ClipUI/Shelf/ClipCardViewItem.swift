import AppKit
import ClipCapture
import ClipCore
import Foundation
import ImageIO

private final class CardRootView: NSView {
    var onContextMenu: ((NSEvent) -> NSMenu?)?
    var onHoverChanged: ((Bool) -> Void)?
    private var trackingArea: NSTrackingArea?

    override func menu(for event: NSEvent) -> NSMenu? {
        onContextMenu?(event)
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
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }
}

private final class CheckerboardView: NSView {
    var layoutBadges: (() -> Void)?

    override func layout() {
        super.layout()
        layoutBadges?()
    }

    override func draw(_ dirtyRect: NSRect) {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let lightTile = isDark
            ? NSColor(srgbRed: 0.17, green: 0.17, blue: 0.185, alpha: 1)
            : NSColor(srgbRed: 0.975, green: 0.975, blue: 0.985, alpha: 1)
        let darkTile = isDark
            ? NSColor(srgbRed: 0.13, green: 0.13, blue: 0.145, alpha: 1)
            : NSColor(srgbRed: 0.915, green: 0.915, blue: 0.93, alpha: 1)

        lightTile.setFill()
        dirtyRect.fill()

        darkTile.setFill()
        let tile: CGFloat = 10
        let startCol = Int(floor(dirtyRect.minX / tile))
        let endCol = Int(ceil(dirtyRect.maxX / tile))
        let startRow = Int(floor(dirtyRect.minY / tile))
        let endRow = Int(ceil(dirtyRect.maxY / tile))

        for row in startRow..<endRow {
            for col in startCol..<endCol where (row + col) % 2 == 1 {
                let rect = NSRect(x: CGFloat(col) * tile, y: CGFloat(row) * tile, width: tile, height: tile)
                rect.fill()
            }
        }
    }
}

public final class ClipCardViewItem: NSCollectionViewItem {
    public static let identifier = NSUserInterfaceItemIdentifier("ClipCardViewItem")

    private static let cardSurfaceColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.141, green: 0.141, blue: 0.149, alpha: 1.0) // #242426
            : NSColor.white
    }

    private static let linkPlaceholderSurfaceColor = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.11, green: 0.11, blue: 0.118, alpha: 1.0)
            : NSColor(srgbRed: 0.945, green: 0.95, blue: 0.96, alpha: 1.0)
    }

    private let shadowWrapper = NSView()
    private let cardContainer = NSView()
    private let selectionRingView = NSView()

    // Header (48pt in History, 42pt decoupled mode in Pinboards)
    private let headerView = NSView()
    private var headerHeightConstraint: NSLayoutConstraint?
    private var typeLabelTopConstraint: NSLayoutConstraint?
    private var typeLabelCenterYConstraint: NSLayoutConstraint?
    private var typeLabelTrailingHistoryConstraint: NSLayoutConstraint?
    private var typeLabelTrailingPinboardConstraint: NSLayoutConstraint?
    private let typeLabel = NSTextField(labelWithString: "")
    private let timeLabel = NSTextField(labelWithString: "")
    private let appIconBadge = NSView()
    private let appIconView = NSImageView()

    // Body container (below header)
    private let bodyContainer = NSView()

    // Text / Code
    private let textPreviewLabel = NSTextField(wrappingLabelWithString: "")
    private let bottomMetaLabel = NSTextField(labelWithString: "")

    // Image
    private let imageCheckerboard = CheckerboardView()
    private let imagePreviewView = NSImageView()
    private let imageSizePill = GlassSurfaceView(variant: .regularPill, cornerRadius: 8)
    private let imageSizeLabel = NSTextField(labelWithString: "")
    private var imageMetadata = ""
    private var stackedMetadata: String?
    private var metadataWidth: CGFloat = 0
    private let metadataInset: CGFloat = 9
    private let ocrBadge = NSView()
    private let ocrBadgeLabel = NSTextField(labelWithString: "OCR")

    // Color
    private let colorSwatchView = NSView()
    private let colorHexLabel = NSTextField(labelWithString: "")
    private let colorRGBLabel = NSTextField(labelWithString: "")

    // File (generic + image-file real thumbnail)
    private let fileIconView = NSImageView()
    private let fileImagePreviewView = NSImageView()
    private let fileNameLabel = NSTextField(wrappingLabelWithString: "")

    // Link (with OG)
    private let linkOGContainer = NSView()
    private let linkThumbView = NSImageView()
    private let linkBottomStrip = NSView()
    private let linkTitleLabel = NSTextField(labelWithString: "")
    private let linkURLLabel = NSTextField(labelWithString: "")

    // Link (no OG)
    private let linkFallbackContainer = NSView()
    private let linkFallbackTop = NSView()
    private let linkCompassIcon = NSImageView()
    private let linkFallbackBottom = NSView()
    private let linkFallbackURLLabel = NSTextField(labelWithString: "")

    // Shortcut hint overlay (visible only while holding Cmd)
    private let shortcutPillView = NSView()
    private let shortcutOverlay = NSTextField(labelWithString: "")

    private var currentItemID: String?
    private var currentIndex: Int = 0
    private var isHovered: Bool = false
    private var showsShortcutHint: Bool = false

    public var onDoubleClick: (() -> Void)?
    public var onContextMenu: ((NSEvent) -> NSMenu?)?

    public struct CardLayoutSnapshot: Sendable {
        public let cardFrame: NSRect
        public let headerFrame: NSRect
        public let bodyFrame: NSRect
        public let imageSizeText: String
        package let imageSizeFrame: NSRect?
        package let ocrFrame: NSRect?
        package let shortcutFrame: NSRect?
        package let previewFrame: NSRect
        public let imageCheckerboardFrame: NSRect
        public let headerHidden: Bool
        public let timeHidden: Bool
        public let appIconHidden: Bool
        public let typeText: String
        public let timeText: String
        public let hasAppIcon: Bool
    }

    public func layoutSnapshot() -> CardLayoutSnapshot {
        view.layoutSubtreeIfNeeded()
        return CardLayoutSnapshot(
            cardFrame: cardContainer.frame,
            headerFrame: headerView.frame,
            bodyFrame: bodyContainer.frame,
            imageSizeText: imageSizeLabel.stringValue,
            imageSizeFrame: imageSizePill.isHidden ? nil : imageSizePill.frame,
            ocrFrame: ocrBadge.isHidden ? nil : ocrBadge.frame,
            shortcutFrame: shortcutPillView.alphaValue == 0 ? nil : imageCheckerboard.convert(shortcutPillView.bounds, from: shortcutPillView),
            previewFrame: imagePreviewView.frame,
            imageCheckerboardFrame: imageCheckerboard.frame,
            headerHidden: headerView.isHidden,
            timeHidden: timeLabel.isHidden,
            appIconHidden: appIconBadge.isHidden,
            typeText: typeLabel.stringValue,
            timeText: timeLabel.stringValue,
            hasAppIcon: appIconView.image != nil
        )
    }

    public override func loadView() {
        let root = CardRootView(frame: NSRect(x: 0, y: 0, width: 232, height: 230))
        root.wantsLayer = true
        root.onContextMenu = { [weak self] event in
            self?.onContextMenu?(event)
        }
        root.onHoverChanged = { [weak self] hovered in
            self?.isHovered = hovered
            self?.updateSelectionAppearance(animated: true)
        }
        self.view = root
        setupHierarchy()
    }

    private func setupHierarchy() {
        // Outer shadow wrapper
        shadowWrapper.wantsLayer = true
        shadowWrapper.layer?.cornerRadius = 15
        shadowWrapper.layer?.cornerCurve = .continuous
        shadowWrapper.layer?.shadowColor = NSColor.black.cgColor
        shadowWrapper.layer?.shadowOpacity = 0.13
        shadowWrapper.layer?.shadowRadius = 7
        shadowWrapper.layer?.shadowOffset = CGSize(width: 0, height: -2)
        shadowWrapper.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(shadowWrapper)

        // Inner masked card container
        cardContainer.wantsLayer = true
        cardContainer.layer?.cornerRadius = 15
        cardContainer.layer?.cornerCurve = .continuous
        cardContainer.layer?.masksToBounds = true
        cardContainer.layer?.backgroundColor = Self.cardSurfaceColor.cgColor
        cardContainer.translatesAutoresizingMaskIntoConstraints = false
        shadowWrapper.addSubview(cardContainer)

        // Selection ring overlay (high-contrast double ring: crisp outer accent ring + inner white gap on card)
        selectionRingView.wantsLayer = true
        selectionRingView.layer?.cornerRadius = 17
        selectionRingView.layer?.cornerCurve = .continuous
        selectionRingView.layer?.borderWidth = 3
        selectionRingView.layer?.borderColor = NSColor.clear.cgColor
        selectionRingView.translatesAutoresizingMaskIntoConstraints = false
        shadowWrapper.addSubview(selectionRingView)

        NSLayoutConstraint.activate([
            shadowWrapper.topAnchor.constraint(equalTo: view.topAnchor, constant: 4),
            shadowWrapper.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -4),
            shadowWrapper.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 4),
            shadowWrapper.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -4),

            cardContainer.topAnchor.constraint(equalTo: shadowWrapper.topAnchor, constant: 2),
            cardContainer.bottomAnchor.constraint(equalTo: shadowWrapper.bottomAnchor, constant: -2),
            cardContainer.leadingAnchor.constraint(equalTo: shadowWrapper.leadingAnchor, constant: 2),
            cardContainer.trailingAnchor.constraint(equalTo: shadowWrapper.trailingAnchor, constant: -2),

            selectionRingView.topAnchor.constraint(equalTo: shadowWrapper.topAnchor),
            selectionRingView.bottomAnchor.constraint(equalTo: shadowWrapper.bottomAnchor),
            selectionRingView.leadingAnchor.constraint(equalTo: shadowWrapper.leadingAnchor),
            selectionRingView.trailingAnchor.constraint(equalTo: shadowWrapper.trailingAnchor)
        ])

        // MARK: Body container (added before headerView and strictly clipped so body/image views can never cover the header)
        bodyContainer.wantsLayer = true
        bodyContainer.layer?.masksToBounds = true
        bodyContainer.clipsToBounds = true
        bodyContainer.translatesAutoresizingMaskIntoConstraints = false
        cardContainer.addSubview(bodyContainer)

        // MARK: Header (History: 48pt with source App Logo + time; Pinboard: 42pt unified board-color decoupled header)
        headerView.wantsLayer = true
        headerView.layer?.masksToBounds = true
        headerView.clipsToBounds = true
        headerView.translatesAutoresizingMaskIntoConstraints = false
        cardContainer.addSubview(headerView)

        typeLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
        typeLabel.textColor = .white
        typeLabel.lineBreakMode = .byTruncatingTail
        typeLabel.translatesAutoresizingMaskIntoConstraints = false

        timeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        timeLabel.textColor = NSColor.white.withAlphaComponent(0.84)
        timeLabel.lineBreakMode = .byTruncatingTail
        timeLabel.translatesAutoresizingMaskIntoConstraints = false

        appIconBadge.wantsLayer = true
        appIconBadge.layer?.backgroundColor = NSColor.clear.cgColor
        appIconBadge.layer?.masksToBounds = false
        appIconBadge.translatesAutoresizingMaskIntoConstraints = false

        appIconView.imageScaling = .scaleProportionallyUpOrDown
        appIconView.imageAlignment = .alignCenter
        appIconView.translatesAutoresizingMaskIntoConstraints = false
        appIconBadge.addSubview(appIconView)

        headerView.addSubview(typeLabel)
        headerView.addSubview(timeLabel)
        headerView.addSubview(appIconBadge)

        // 1. Text / Code
        textPreviewLabel.maximumNumberOfLines = 8
        textPreviewLabel.lineBreakMode = .byTruncatingTail
        textPreviewLabel.cell?.truncatesLastVisibleLine = true
        textPreviewLabel.isSelectable = false
        textPreviewLabel.translatesAutoresizingMaskIntoConstraints = false
        bodyContainer.addSubview(textPreviewLabel)

        bottomMetaLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        bottomMetaLabel.textColor = NSColor.secondaryLabelColor.withAlphaComponent(0.75)
        bottomMetaLabel.alignment = .center
        bottomMetaLabel.lineBreakMode = .byTruncatingMiddle
        bottomMetaLabel.translatesAutoresizingMaskIntoConstraints = false
        bodyContainer.addSubview(bottomMetaLabel)

        // 2. Image with checkerboard + reliable aspect-fit NSImageView + dimension pill
        imageCheckerboard.wantsLayer = true
        imageCheckerboard.layer?.masksToBounds = true
        imageCheckerboard.clipsToBounds = true
        imageCheckerboard.translatesAutoresizingMaskIntoConstraints = false
        bodyContainer.addSubview(imageCheckerboard)

        imagePreviewView.imageScaling = .scaleProportionallyUpOrDown
        imagePreviewView.imageAlignment = .alignCenter
        imagePreviewView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        imagePreviewView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        imagePreviewView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        imagePreviewView.setContentHuggingPriority(.defaultLow, for: .vertical)
        imagePreviewView.translatesAutoresizingMaskIntoConstraints = false
        imageCheckerboard.addSubview(imagePreviewView)

        imageSizePill.translatesAutoresizingMaskIntoConstraints = true
        imageCheckerboard.addSubview(imageSizePill)
        imageCheckerboard.layoutBadges = { [weak self] in self?.layoutImageMetadata() }

        imageSizeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        imageSizeLabel.textColor = .labelColor
        imageSizeLabel.alignment = .center
        imageSizeLabel.maximumNumberOfLines = 2
        imageSizeLabel.cell?.usesSingleLineMode = false
        imageSizeLabel.lineBreakMode = .byTruncatingMiddle
        imageSizeLabel.translatesAutoresizingMaskIntoConstraints = false
        imageSizePill.contentContainer.addSubview(imageSizeLabel)

        ocrBadgeLabel.font = .systemFont(ofSize: 9.5, weight: .bold)
        ocrBadgeLabel.textColor = .white
        ocrBadgeLabel.alignment = .center
        ocrBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
        ocrBadge.wantsLayer = true
        ocrBadge.layer?.cornerRadius = 5
        ocrBadge.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.58).cgColor
        ocrBadge.isHidden = true
        ocrBadge.translatesAutoresizingMaskIntoConstraints = false
        ocrBadge.addSubview(ocrBadgeLabel)
        imageCheckerboard.addSubview(ocrBadge)

        // 3. Color swatch
        colorSwatchView.wantsLayer = true
        colorSwatchView.translatesAutoresizingMaskIntoConstraints = false
        bodyContainer.addSubview(colorSwatchView)

        colorHexLabel.font = .monospacedSystemFont(ofSize: 17, weight: .bold)
        colorHexLabel.alignment = .center
        colorHexLabel.translatesAutoresizingMaskIntoConstraints = false
        colorSwatchView.addSubview(colorHexLabel)

        colorRGBLabel.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        colorRGBLabel.alignment = .center
        colorRGBLabel.translatesAutoresizingMaskIntoConstraints = false
        colorSwatchView.addSubview(colorRGBLabel)

        // 4. File preview (generic icon + real image-file thumbnail)
        fileIconView.imageScaling = .scaleProportionallyUpOrDown
        fileIconView.imageAlignment = .alignCenter
        fileIconView.translatesAutoresizingMaskIntoConstraints = false
        bodyContainer.addSubview(fileIconView)

        fileImagePreviewView.imageScaling = .scaleProportionallyUpOrDown
        fileImagePreviewView.imageAlignment = .alignCenter
        fileImagePreviewView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        fileImagePreviewView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        fileImagePreviewView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        fileImagePreviewView.setContentHuggingPriority(.defaultLow, for: .vertical)
        fileImagePreviewView.translatesAutoresizingMaskIntoConstraints = false
        bodyContainer.addSubview(fileImagePreviewView)

        fileNameLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        fileNameLabel.textColor = NSColor.secondaryLabelColor
        fileNameLabel.alignment = .center
        fileNameLabel.maximumNumberOfLines = 2
        fileNameLabel.lineBreakMode = .byTruncatingMiddle
        fileNameLabel.translatesAutoresizingMaskIntoConstraints = false
        bodyContainer.addSubview(fileNameLabel)

        // 5a. Link with OG image
        linkOGContainer.translatesAutoresizingMaskIntoConstraints = false
        bodyContainer.addSubview(linkOGContainer)

        linkThumbView.imageScaling = .scaleProportionallyUpOrDown
        linkThumbView.imageAlignment = .alignCenter
        linkThumbView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        linkThumbView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        linkThumbView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        linkThumbView.setContentHuggingPriority(.defaultLow, for: .vertical)
        linkThumbView.translatesAutoresizingMaskIntoConstraints = false
        linkOGContainer.addSubview(linkThumbView)

        linkBottomStrip.wantsLayer = true
        linkBottomStrip.layer?.backgroundColor = Self.cardSurfaceColor.cgColor
        linkBottomStrip.translatesAutoresizingMaskIntoConstraints = false
        linkOGContainer.addSubview(linkBottomStrip)

        linkTitleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        linkTitleLabel.textColor = .labelColor
        linkTitleLabel.lineBreakMode = .byTruncatingTail
        linkTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        linkBottomStrip.addSubview(linkTitleLabel)

        linkURLLabel.font = .systemFont(ofSize: 11, weight: .regular)
        linkURLLabel.textColor = NSColor.secondaryLabelColor.withAlphaComponent(0.85)
        linkURLLabel.lineBreakMode = .byTruncatingTail
        linkURLLabel.translatesAutoresizingMaskIntoConstraints = false
        linkBottomStrip.addSubview(linkURLLabel)

        // 5b. Link without OG image
        linkFallbackContainer.translatesAutoresizingMaskIntoConstraints = false
        bodyContainer.addSubview(linkFallbackContainer)

        linkFallbackTop.wantsLayer = true
        linkFallbackTop.layer?.backgroundColor = Self.linkPlaceholderSurfaceColor.cgColor
        linkFallbackTop.translatesAutoresizingMaskIntoConstraints = false
        linkFallbackContainer.addSubview(linkFallbackTop)

        let compassCfg = NSImage.SymbolConfiguration(pointSize: 32, weight: .light)
        linkCompassIcon.image = NSImage(systemSymbolName: "safari", accessibilityDescription: "链接")?
            .withSymbolConfiguration(compassCfg)
        linkCompassIcon.contentTintColor = NSColor.tertiaryLabelColor
        linkCompassIcon.translatesAutoresizingMaskIntoConstraints = false
        linkFallbackTop.addSubview(linkCompassIcon)

        linkFallbackBottom.wantsLayer = true
        linkFallbackBottom.layer?.backgroundColor = Self.cardSurfaceColor.cgColor
        linkFallbackBottom.translatesAutoresizingMaskIntoConstraints = false
        linkFallbackContainer.addSubview(linkFallbackBottom)

        linkFallbackURLLabel.font = .systemFont(ofSize: 12, weight: .regular)
        linkFallbackURLLabel.textColor = NSColor.secondaryLabelColor
        linkFallbackURLLabel.lineBreakMode = .byTruncatingTail
        linkFallbackURLLabel.translatesAutoresizingMaskIntoConstraints = false
        linkFallbackBottom.addSubview(linkFallbackURLLabel)

        // 6. Shortcut overlay (Cmd+1..9, refined centered frosted pill matching Paste aesthetic)
        shortcutPillView.wantsLayer = true
        shortcutPillView.layer?.cornerRadius = 8
        shortcutPillView.layer?.cornerCurve = .continuous
        shortcutPillView.layer?.borderWidth = 1
        shortcutPillView.layer?.shadowColor = NSColor.black.cgColor
        shortcutPillView.layer?.shadowOpacity = 0.14
        shortcutPillView.layer?.shadowRadius = 4
        shortcutPillView.layer?.shadowOffset = CGSize(width: 0, height: -1)
        shortcutPillView.alphaValue = 0
        shortcutPillView.translatesAutoresizingMaskIntoConstraints = false
        cardContainer.addSubview(shortcutPillView)

        shortcutOverlay.font = .monospacedSystemFont(ofSize: 11, weight: .semibold)
        shortcutOverlay.alignment = .center
        shortcutOverlay.translatesAutoresizingMaskIntoConstraints = false
        shortcutPillView.addSubview(shortcutOverlay)

        // MARK: Layout Constraints
        let hdrHeight = headerView.heightAnchor.constraint(equalToConstant: 48)
        let titleTop = typeLabel.topAnchor.constraint(equalTo: headerView.topAnchor, constant: 7)
        let titleCenterY = typeLabel.centerYAnchor.constraint(equalTo: headerView.centerYAnchor)
        let titleTrailHistory = typeLabel.trailingAnchor.constraint(lessThanOrEqualTo: appIconBadge.leadingAnchor, constant: -6)
        let titleTrailPinboard = typeLabel.trailingAnchor.constraint(lessThanOrEqualTo: headerView.trailingAnchor, constant: -14)
        titleCenterY.isActive = false
        titleTrailPinboard.isActive = false
        headerHeightConstraint = hdrHeight
        typeLabelTopConstraint = titleTop
        typeLabelCenterYConstraint = titleCenterY
        typeLabelTrailingHistoryConstraint = titleTrailHistory
        typeLabelTrailingPinboardConstraint = titleTrailPinboard

        NSLayoutConstraint.activate([
            headerView.topAnchor.constraint(equalTo: cardContainer.topAnchor),
            headerView.leadingAnchor.constraint(equalTo: cardContainer.leadingAnchor),
            headerView.trailingAnchor.constraint(equalTo: cardContainer.trailingAnchor),
            hdrHeight,

            typeLabel.leadingAnchor.constraint(equalTo: headerView.leadingAnchor, constant: 12),
            titleTop,
            titleTrailHistory,

            timeLabel.leadingAnchor.constraint(equalTo: headerView.leadingAnchor, constant: 12),
            timeLabel.topAnchor.constraint(equalTo: typeLabel.bottomAnchor, constant: 1),
            timeLabel.trailingAnchor.constraint(lessThanOrEqualTo: appIconBadge.leadingAnchor, constant: -6),

            appIconBadge.trailingAnchor.constraint(equalTo: headerView.trailingAnchor),
            appIconBadge.topAnchor.constraint(equalTo: headerView.topAnchor),
            appIconBadge.widthAnchor.constraint(equalToConstant: 58),
            appIconBadge.heightAnchor.constraint(equalToConstant: 48),

            // 74x74 oversized icon bleeds past top/right/bottom so the ~10% macOS .icns transparent padding is 100% cropped out
            appIconView.trailingAnchor.constraint(equalTo: appIconBadge.trailingAnchor, constant: 9),
            appIconView.topAnchor.constraint(equalTo: appIconBadge.topAnchor, constant: -10),
            appIconView.widthAnchor.constraint(equalToConstant: 74),
            appIconView.heightAnchor.constraint(equalToConstant: 74),

            bodyContainer.topAnchor.constraint(equalTo: headerView.bottomAnchor),
            bodyContainer.bottomAnchor.constraint(equalTo: cardContainer.bottomAnchor),
            bodyContainer.leadingAnchor.constraint(equalTo: cardContainer.leadingAnchor),
            bodyContainer.trailingAnchor.constraint(equalTo: cardContainer.trailingAnchor),

            // Text / Code
            textPreviewLabel.topAnchor.constraint(equalTo: bodyContainer.topAnchor, constant: 10),
            textPreviewLabel.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor, constant: 12),
            textPreviewLabel.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor, constant: -12),
            textPreviewLabel.bottomAnchor.constraint(lessThanOrEqualTo: bottomMetaLabel.topAnchor, constant: -4),

            bottomMetaLabel.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor, constant: 10),
            bottomMetaLabel.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor, constant: -10),
            bottomMetaLabel.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor, constant: -7),

            // Image
            imageCheckerboard.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
            imageCheckerboard.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),
            imageCheckerboard.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            imageCheckerboard.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),

            imagePreviewView.topAnchor.constraint(equalTo: imageCheckerboard.topAnchor, constant: 2),
            imagePreviewView.bottomAnchor.constraint(equalTo: imageCheckerboard.bottomAnchor, constant: -2),
            imagePreviewView.leadingAnchor.constraint(equalTo: imageCheckerboard.leadingAnchor, constant: 2),
            imagePreviewView.trailingAnchor.constraint(equalTo: imageCheckerboard.trailingAnchor, constant: -2),

            imageSizeLabel.leadingAnchor.constraint(equalTo: imageSizePill.contentContainer.leadingAnchor, constant: metadataInset),
            imageSizeLabel.trailingAnchor.constraint(equalTo: imageSizePill.contentContainer.trailingAnchor, constant: -metadataInset),
            imageSizeLabel.centerYAnchor.constraint(equalTo: imageSizePill.contentContainer.centerYAnchor),

            ocrBadge.leadingAnchor.constraint(equalTo: imageCheckerboard.leadingAnchor, constant: 8),
            ocrBadge.topAnchor.constraint(equalTo: imageCheckerboard.topAnchor, constant: 8),
            ocrBadge.widthAnchor.constraint(equalToConstant: 36),
            ocrBadge.heightAnchor.constraint(equalToConstant: 18),
            ocrBadgeLabel.centerXAnchor.constraint(equalTo: ocrBadge.centerXAnchor),
            ocrBadgeLabel.centerYAnchor.constraint(equalTo: ocrBadge.centerYAnchor),

            // Color
            colorSwatchView.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
            colorSwatchView.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),
            colorSwatchView.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            colorSwatchView.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),

            colorHexLabel.centerXAnchor.constraint(equalTo: colorSwatchView.centerXAnchor),
            colorHexLabel.centerYAnchor.constraint(equalTo: colorSwatchView.centerYAnchor, constant: -9),

            colorRGBLabel.centerXAnchor.constraint(equalTo: colorSwatchView.centerXAnchor),
            colorRGBLabel.topAnchor.constraint(equalTo: colorHexLabel.bottomAnchor, constant: 4),

            // File
            fileIconView.centerXAnchor.constraint(equalTo: bodyContainer.centerXAnchor),
            fileIconView.topAnchor.constraint(equalTo: bodyContainer.topAnchor, constant: 22),
            fileIconView.widthAnchor.constraint(equalToConstant: 56),
            fileIconView.heightAnchor.constraint(equalToConstant: 56),

            fileImagePreviewView.topAnchor.constraint(equalTo: bodyContainer.topAnchor, constant: 10),
            fileImagePreviewView.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor, constant: 12),
            fileImagePreviewView.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor, constant: -12),
            fileImagePreviewView.bottomAnchor.constraint(equalTo: fileNameLabel.topAnchor, constant: -8),

            fileNameLabel.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor, constant: 12),
            fileNameLabel.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor, constant: -12),
            fileNameLabel.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor, constant: -8),

            // Link OG
            linkOGContainer.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
            linkOGContainer.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),
            linkOGContainer.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            linkOGContainer.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),

            linkBottomStrip.leadingAnchor.constraint(equalTo: linkOGContainer.leadingAnchor),
            linkBottomStrip.trailingAnchor.constraint(equalTo: linkOGContainer.trailingAnchor),
            linkBottomStrip.bottomAnchor.constraint(equalTo: linkOGContainer.bottomAnchor),
            linkBottomStrip.heightAnchor.constraint(equalToConstant: 52),

            linkThumbView.topAnchor.constraint(equalTo: linkOGContainer.topAnchor),
            linkThumbView.leadingAnchor.constraint(equalTo: linkOGContainer.leadingAnchor),
            linkThumbView.trailingAnchor.constraint(equalTo: linkOGContainer.trailingAnchor),
            linkThumbView.bottomAnchor.constraint(equalTo: linkBottomStrip.topAnchor),

            linkTitleLabel.topAnchor.constraint(equalTo: linkBottomStrip.topAnchor, constant: 8),
            linkTitleLabel.leadingAnchor.constraint(equalTo: linkBottomStrip.leadingAnchor, constant: 12),
            linkTitleLabel.trailingAnchor.constraint(equalTo: linkBottomStrip.trailingAnchor, constant: -12),

            linkURLLabel.topAnchor.constraint(equalTo: linkTitleLabel.bottomAnchor, constant: 2),
            linkURLLabel.leadingAnchor.constraint(equalTo: linkBottomStrip.leadingAnchor, constant: 12),
            linkURLLabel.trailingAnchor.constraint(equalTo: linkBottomStrip.trailingAnchor, constant: -12),

            // Link Fallback
            linkFallbackContainer.topAnchor.constraint(equalTo: bodyContainer.topAnchor),
            linkFallbackContainer.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor),
            linkFallbackContainer.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor),
            linkFallbackContainer.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor),

            linkFallbackBottom.leadingAnchor.constraint(equalTo: linkFallbackContainer.leadingAnchor),
            linkFallbackBottom.trailingAnchor.constraint(equalTo: linkFallbackContainer.trailingAnchor),
            linkFallbackBottom.bottomAnchor.constraint(equalTo: linkFallbackContainer.bottomAnchor),
            linkFallbackBottom.heightAnchor.constraint(equalToConstant: 40),

            linkFallbackTop.topAnchor.constraint(equalTo: linkFallbackContainer.topAnchor),
            linkFallbackTop.leadingAnchor.constraint(equalTo: linkFallbackContainer.leadingAnchor),
            linkFallbackTop.trailingAnchor.constraint(equalTo: linkFallbackContainer.trailingAnchor),
            linkFallbackTop.bottomAnchor.constraint(equalTo: linkFallbackBottom.topAnchor),

            linkCompassIcon.centerXAnchor.constraint(equalTo: linkFallbackTop.centerXAnchor),
            linkCompassIcon.centerYAnchor.constraint(equalTo: linkFallbackTop.centerYAnchor),

            linkFallbackURLLabel.leadingAnchor.constraint(equalTo: linkFallbackBottom.leadingAnchor, constant: 12),
            linkFallbackURLLabel.trailingAnchor.constraint(equalTo: linkFallbackBottom.trailingAnchor, constant: -12),
            linkFallbackURLLabel.centerYAnchor.constraint(equalTo: linkFallbackBottom.centerYAnchor),

            // Shortcut overlay (bottom-right keycap pill with vertically & horizontally centered label)
            shortcutPillView.trailingAnchor.constraint(equalTo: cardContainer.trailingAnchor, constant: -8),
            shortcutPillView.bottomAnchor.constraint(equalTo: cardContainer.bottomAnchor, constant: -7),
            shortcutPillView.widthAnchor.constraint(equalToConstant: 36),
            shortcutPillView.heightAnchor.constraint(equalToConstant: 22),

            shortcutOverlay.centerXAnchor.constraint(equalTo: shortcutPillView.centerXAnchor),
            shortcutOverlay.centerYAnchor.constraint(equalTo: shortcutPillView.centerYAnchor)
        ])
    }

    public override func prepareForReuse() {
        super.prepareForReuse()
        resetPasteAnimationState()
    }

    public func resetPasteAnimationState() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shadowWrapper.layer?.removeAnimation(forKey: "pasteLaunchGroup")
        shadowWrapper.layer?.opacity = 1.0
        shadowWrapper.layer?.transform = CATransform3DIdentity
        CATransaction.commit()
    }

    /// Plays a refined 3-phase 3D flip-and-absorb paste animation:
    /// 1) Tactile anticipation lift (full opacity) -> 2) Crisp 180° perspective flip -> 3) Gentle shrink & fade into target app.
    public func playPasteLaunchAnimation(duration: CFTimeInterval = 0.34) {
        guard let layer = shadowWrapper.layer else { return }
        layer.removeAnimation(forKey: "pasteLaunchGroup")

        let cx = shadowWrapper.bounds.midX
        let cy = shadowWrapper.bounds.midY

        func makeTransform(scale: CGFloat, rotateY: CGFloat, rotateX: CGFloat, translateY: CGFloat) -> CATransform3D {
            var t = CATransform3DIdentity
            t.m34 = -1.0 / 520.0
            t = CATransform3DTranslate(t, cx, cy, 0)
            t = CATransform3DTranslate(t, 0, translateY, 0)
            t = CATransform3DRotate(t, rotateY, 0, 1, 0)
            t = CATransform3DRotate(t, rotateX, 1, 0, 0)
            t = CATransform3DScale(t, scale, scale, 1.0)
            t = CATransform3DTranslate(t, -cx, -cy, 0)
            return t
        }

        let t0 = layer.presentation()?.transform ?? layer.transform
        let tLift = makeTransform(scale: 1.04, rotateY: CGFloat.pi * 0.10, rotateX: 0.04, translateY: 6)
        let tMid  = makeTransform(scale: 0.90, rotateY: CGFloat.pi * 0.65, rotateX: 0.14, translateY: 14)
        let tFlip = makeTransform(scale: 0.74, rotateY: CGFloat.pi * 1.05, rotateX: 0.18, translateY: 18)
        let tEnd  = makeTransform(scale: 0.52, rotateY: CGFloat.pi * 1.25, rotateX: 0.20, translateY: 22)

        let transformAnim = CAKeyframeAnimation(keyPath: "transform")
        transformAnim.values = [
            NSValue(caTransform3D: t0),
            NSValue(caTransform3D: tLift),
            NSValue(caTransform3D: tMid),
            NSValue(caTransform3D: tFlip),
            NSValue(caTransform3D: tEnd)
        ]
        transformAnim.keyTimes = [0.0, 0.22, 0.52, 0.78, 1.0]
        transformAnim.timingFunctions = [
            CAMediaTimingFunction(controlPoints: 0.25, 0.9, 0.35, 1.0),
            CAMediaTimingFunction(controlPoints: 0.35, 0.0, 0.25, 1.0),
            CAMediaTimingFunction(controlPoints: 0.25, 0.1, 0.25, 1.0),
            CAMediaTimingFunction(controlPoints: 0.4, 0.0, 1.0, 1.0)
        ]

        // Keep card crisp and fully visible through the anticipation & flip, then fade cleanly at the end
        let opacityAnim = CAKeyframeAnimation(keyPath: "opacity")
        opacityAnim.values = [1.0, 1.0, 0.94, 0.65, 0.0]
        opacityAnim.keyTimes = [0.0, 0.25, 0.55, 0.78, 1.0]

        let group = CAAnimationGroup()
        group.animations = [transformAnim, opacityAnim]
        group.duration = duration
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false

        layer.add(group, forKey: "pasteLaunchGroup")
    }

    public override var isSelected: Bool {
        didSet {
            updateSelectionAppearance(animated: true)
        }
    }

    private func layoutImageMetadata() {
        guard !imageSizePill.isHidden else { return }
        // Center in the space left of the keycap, not across the whole preview.
        let bounds = imageCheckerboard.bounds
        let right = showsShortcutHint && currentIndex < 9
            ? imageCheckerboard.convert(shortcutPillView.bounds, from: shortcutPillView).minX - 8
            : bounds.maxX - 8
        let available = max(0, right - 8)
        let text = metadataWidth > available ? stackedMetadata ?? imageMetadata : imageMetadata
        if imageSizeLabel.stringValue != text { imageSizeLabel.stringValue = text }
        let pillWidth = min(available, ceil(imageSizeLabel.intrinsicContentSize.width + metadataInset * 2))
        imageSizePill.frame = NSRect(x: 8 + floor((available - pillWidth) / 2), y: 7,
                                     width: pillWidth, height: text.contains("\n") ? 36 : 22)
    }

    public func setShortcutHintVisible(_ visible: Bool) {
        showsShortcutHint = visible
        if visible { layoutImageMetadata() }
        let targetAlpha: CGFloat = (visible && currentIndex < 9) ? 1.0 : 0.0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            shortcutPillView.animator().alphaValue = targetAlpha
        } completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, !self.showsShortcutHint else { return }
                self.layoutImageMetadata()
            }
        }
    }

    private func updateSelectionAppearance(animated: Bool) {
        let isDark = view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let apply = {
            // Keep shortcut keycap pill cohesive with current light/dark glass theme
            self.shortcutPillView.layer?.backgroundColor = isDark
                ? NSColor(srgbRed: 0.18, green: 0.18, blue: 0.21, alpha: 0.94).cgColor
                : NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.95).cgColor
            self.shortcutPillView.layer?.borderColor = isDark
                ? NSColor.white.withAlphaComponent(0.22).cgColor
                : NSColor.black.withAlphaComponent(0.14).cgColor
            self.shortcutOverlay.textColor = isDark
                ? NSColor.white.withAlphaComponent(0.95)
                : NSColor(srgbRed: 0.11, green: 0.11, blue: 0.13, alpha: 0.92)

            if self.isSelected {
                // Prominent Apple VisionOS / Liquid Glass focus state:
                // subtle scale-up + lift + crisp white inner glass rim + vibrant 3.5pt outer accent ring + rich glow
                self.shadowWrapper.alphaValue = 1.0
                self.cardContainer.layer?.borderWidth = 1.5
                self.cardContainer.layer?.borderColor = NSColor.white.withAlphaComponent(isDark ? 0.94 : 1.0).cgColor
                self.selectionRingView.layer?.borderWidth = 3.5
                self.selectionRingView.layer?.borderColor = NSColor.controlAccentColor.cgColor
                self.shadowWrapper.layer?.shadowColor = NSColor.controlAccentColor.cgColor
                self.shadowWrapper.layer?.shadowOpacity = isDark ? 0.62 : 0.52
                self.shadowWrapper.layer?.shadowRadius = 15
                self.shadowWrapper.layer?.shadowOffset = CGSize(width: 0, height: -4)

                let cx = self.shadowWrapper.bounds.midX
                let cy = self.shadowWrapper.bounds.midY
                var lift = CATransform3DIdentity
                lift = CATransform3DTranslate(lift, cx, cy, 0)
                lift = CATransform3DTranslate(lift, 0, 4, 0)
                lift = CATransform3DScale(lift, 1.028, 1.028, 1.0)
                lift = CATransform3DTranslate(lift, -cx, -cy, 0)
                self.shadowWrapper.layer?.transform = lift
            } else if self.isHovered {
                self.shadowWrapper.alphaValue = 1.0
                self.cardContainer.layer?.borderWidth = 1.0
                self.cardContainer.layer?.borderColor = NSColor.white.withAlphaComponent(isDark ? 0.28 : 0.72).cgColor
                self.selectionRingView.layer?.borderWidth = 1.5
                self.selectionRingView.layer?.borderColor = isDark
                    ? NSColor.white.withAlphaComponent(0.32).cgColor
                    : NSColor.black.withAlphaComponent(0.16).cgColor
                self.shadowWrapper.layer?.shadowColor = NSColor.black.cgColor
                self.shadowWrapper.layer?.shadowOpacity = 0.20
                self.shadowWrapper.layer?.shadowRadius = 9
                self.shadowWrapper.layer?.shadowOffset = CGSize(width: 0, height: -2)
                self.shadowWrapper.layer?.transform = CATransform3DMakeTranslation(0, 1.5, 0)
            } else {
                // Slightly recede unselected cards so the active card pops immediately
                self.shadowWrapper.alphaValue = 0.88
                self.cardContainer.layer?.borderWidth = 0.5
                self.cardContainer.layer?.borderColor = NSColor.white.withAlphaComponent(isDark ? 0.10 : 0.45).cgColor
                self.selectionRingView.layer?.borderWidth = 0.5
                self.selectionRingView.layer?.borderColor = NSColor.black.withAlphaComponent(0.08).cgColor
                self.shadowWrapper.layer?.shadowColor = NSColor.black.cgColor
                self.shadowWrapper.layer?.shadowOpacity = 0.11
                self.shadowWrapper.layer?.shadowRadius = 5
                self.shadowWrapper.layer?.shadowOffset = CGSize(width: 0, height: -1)
                self.shadowWrapper.layer?.transform = CATransform3DIdentity
            }
        }

        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.15
                ctx.allowsImplicitAnimation = true
                apply()
            }
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            apply()
            CATransaction.commit()
        }
    }

    public override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        if event.clickCount == 2 {
            onDoubleClick?()
        }
    }

    public func configure(
        with item: ClipItem,
        index: Int,
        storage: any ClipStorageProtocol,
        boardColorHex: String? = nil,
        showShortcutHint: Bool = false
    ) {
        resetPasteAnimationState()
        currentItemID = item.id
        currentIndex = index
        showsShortcutHint = showShortcutHint
        let meta = item.previewMeta

        // Refresh dynamic surface colors for current appearance
        cardContainer.layer?.backgroundColor = Self.cardSurfaceColor.cgColor
        linkBottomStrip.layer?.backgroundColor = Self.cardSurfaceColor.cgColor
        linkFallbackBottom.layer?.backgroundColor = Self.cardSurfaceColor.cgColor
        linkFallbackTop.layer?.backgroundColor = Self.linkPlaceholderSurfaceColor.cgColor

        let isPinboardMode = (boardColorHex != nil)

        if let customTitle = meta.customTitle, !customTitle.isEmpty {
            typeLabel.stringValue = customTitle
        } else if item.contentType == .file {
            let count = meta.fileCount ?? max(1, meta.filePaths?.count ?? 1)
            typeLabel.stringValue = "\(count)个文件"
        } else {
            typeLabel.stringValue = item.contentType.displayName
        }

        if isPinboardMode {
            // Pinboard view: decoupled unified board-color header (42pt), no source App Logo or timestamp
            headerHeightConstraint?.constant = 42
            typeLabelTopConstraint?.isActive = false
            typeLabelTrailingHistoryConstraint?.isActive = false
            typeLabelCenterYConstraint?.isActive = true
            typeLabelTrailingPinboardConstraint?.isActive = true
            typeLabel.font = .systemFont(ofSize: 14, weight: .semibold)
            timeLabel.isHidden = true
            appIconBadge.isHidden = true

            let headerColor = Self.color(fromHex: boardColorHex) ?? NSColor(srgbRed: 0.18, green: 0.42, blue: 0.90, alpha: 1.0)
            headerView.layer?.backgroundColor = headerColor.cgColor
            typeLabel.textColor = Self.contrastingTextColor(for: headerColor)
        } else {
            // History view: standard 48pt header with source App color, oversized integrated Logo & relative timestamp
            headerHeightConstraint?.constant = 48
            typeLabelCenterYConstraint?.isActive = false
            typeLabelTrailingPinboardConstraint?.isActive = false
            typeLabelTopConstraint?.isActive = true
            typeLabelTrailingHistoryConstraint?.isActive = true
            typeLabel.font = .systemFont(ofSize: 13.5, weight: .semibold)
            timeLabel.isHidden = false
            appIconBadge.isHidden = false

            let relTime = Self.relativeTimeString(from: item.lastCopiedAt)
            if let appName = item.sourceAppName?.trimmingCharacters(in: .whitespacesAndNewlines), !appName.isEmpty {
                timeLabel.stringValue = "\(relTime) · \(appName)"
            } else {
                timeLabel.stringValue = relTime
            }
            let liveHex = AppIconColorExtractor.shared.dominantAccentHex(forBundleID: item.sourceBundleID)
            let headerColor = Self.color(fromHex: liveHex ?? meta.sourceAccentHex) ?? NSColor(srgbRed: 0.478, green: 0.478, blue: 0.502, alpha: 1.0)
            headerView.layer?.backgroundColor = headerColor.cgColor
            let textColor = Self.contrastingTextColor(for: headerColor)
            typeLabel.textColor = textColor
            timeLabel.textColor = textColor.withAlphaComponent(0.84)

            if let appIcon = AppIconColorExtractor.shared.icon(forBundleID: item.sourceBundleID) {
                appIconView.image = appIcon
                appIconView.contentTintColor = nil
            } else {
                appIconView.image = NSImage(systemSymbolName: item.contentType.symbolName, accessibilityDescription: nil)
                appIconView.contentTintColor = textColor
            }
        }

        // Reset body visibility
        textPreviewLabel.isHidden = true
        bottomMetaLabel.isHidden = true
        imageCheckerboard.isHidden = true
        imagePreviewView.isHidden = true
        imagePreviewView.image = nil
        imageSizePill.isHidden = true
        ocrBadge.isHidden = true
        colorSwatchView.isHidden = true
        fileIconView.isHidden = true
        fileImagePreviewView.isHidden = true
        fileImagePreviewView.image = nil
        fileNameLabel.isHidden = true
        linkOGContainer.isHidden = true
        linkThumbView.image = nil
        linkFallbackContainer.isHidden = true

        switch item.contentType {
        case .text, .rtf, .html, .code:
            textPreviewLabel.isHidden = false
            bottomMetaLabel.isHidden = false
            let rawText = item.plainText ?? item.title
            let font: NSFont = item.contentType == .code
                ? .monospacedSystemFont(ofSize: 11.5, weight: .regular)
                : .systemFont(ofSize: 12.5, weight: .regular)
            textPreviewLabel.attributedStringValue = Self.styledBodyText(rawText, font: font)
            let count = meta.charCount ?? rawText.count
            bottomMetaLabel.stringValue = "\(count) 个字符"

        case .image:
            imageCheckerboard.isHidden = false
            imagePreviewView.isHidden = false
            ocrBadge.isHidden = (item.ocrText ?? "").isEmpty
            let knownW = meta.imageWidth ?? 0
            let knownH = meta.imageHeight ?? 0
            let sizeStr = meta.imageByteSize.map {
                ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)
            } ?? ""
            imageSizePill.isHidden = false
            stackedMetadata = nil
            if knownW > 0, knownH > 0 {
                let dimensions = "\(knownW) × \(knownH)"
                imageMetadata = sizeStr.isEmpty ? dimensions : "\(dimensions) · \(sizeStr)"
                if !sizeStr.isEmpty { stackedMetadata = "\(dimensions)\n\(sizeStr)" }
            } else if sizeStr.isEmpty, !item.title.isEmpty, item.title != "图片" {
                imageMetadata = item.title
            } else {
                imageMetadata = sizeStr.isEmpty ? "图片" : sizeStr
            }

            imageSizeLabel.stringValue = imageMetadata
            metadataWidth = ceil(imageSizeLabel.intrinsicContentSize.width + metadataInset * 2)
            let expectedID = item.id
            let thumbPath = item.thumbnailPath
            let fallbackFilePath = meta.filePaths?.first
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var loadedImage: NSImage?
                // 1. Try fast pre-generated 480px thumbnail first
                if let thumbPath {
                    let url = storage.thumbnailURL(for: thumbPath)
                    loadedImage = NSImage(contentsOf: url)
                }
                // 2. Fallback: load directly from stored image representations (PNG / JPEG / WebP / HEIC / GIF / TIFF / ...)
                if loadedImage == nil, let reps = try? storage.fetchRepresentations(forItemID: expectedID) {
                    for uti in ImageTypeSupport.preferredImageUTIs {
                        if let rep = reps.first(where: { $0.uti == uti }),
                           let data = try? storage.loadRepresentationData(rep),
                           let img = Self.downsampledImage(from: data, maxPixelSize: 480) ?? NSImage(data: data) {
                            loadedImage = img
                            break
                        }
                    }
                    if loadedImage == nil,
                       let rep = reps.first(where: { ImageTypeSupport.isImageUTI($0.uti) }),
                       let data = try? storage.loadRepresentationData(rep),
                       let img = Self.downsampledImage(from: data, maxPixelSize: 480) ?? NSImage(data: data) {
                        loadedImage = img
                    }
                }
                // 3. Fallback: single local image file classified as `.image` (e.g. migrated or copied from Finder)
                if loadedImage == nil,
                   let fallbackFilePath,
                   ImageTypeSupport.isImageFilePath(fallbackFilePath),
                   FileManager.default.fileExists(atPath: fallbackFilePath) {
                    let url = URL(fileURLWithPath: fallbackFilePath)
                    loadedImage = Self.downsampledImage(fromFileURL: url, maxPixelSize: 480) ?? NSImage(contentsOf: url)
                }
                DispatchQueue.main.async {
                    guard let self, self.currentItemID == expectedID else { return }
                    self.imagePreviewView.image = loadedImage
                }
            }

        case .color:
            colorSwatchView.isHidden = false
            let swatchColor = Self.color(fromHex: meta.colorHex) ?? .systemBlue
            colorSwatchView.layer?.backgroundColor = swatchColor.cgColor
            let textColor = Self.contrastingTextColor(for: swatchColor)
            colorHexLabel.textColor = textColor
            colorRGBLabel.textColor = textColor.withAlphaComponent(0.85)
            colorHexLabel.stringValue = meta.colorHex ?? item.title
            colorRGBLabel.stringValue = meta.colorRGB ?? ""

        case .file:
            let paths = meta.filePaths ?? []
            fileNameLabel.isHidden = false

            if meta.fileReferenceOnly == true {
                fileIconView.isHidden = false
                fileIconView.image = NSImage(systemSymbolName: "doc", accessibilityDescription: nil)
                fileNameLabel.stringValue = item.title
            } else if paths.count == 1,
               let singlePath = paths.first,
               Self.isImageFilePath(singlePath),
               FileManager.default.fileExists(atPath: singlePath) {
                // Show real thumbnail preview + filename & pixel dimensions for local image files (e.g. CleanShot)
                fileImagePreviewView.isHidden = false
                let url = URL(fileURLWithPath: singlePath)
                let fileName = url.lastPathComponent
                fileNameLabel.stringValue = fileName

                let expectedID = item.id
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let img = Self.downsampledImage(fromFileURL: url, maxPixelSize: 480) ?? NSImage(contentsOf: url)
                    var dimText: String?
                    if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                       let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                       let pw = props[kCGImagePropertyPixelWidth] as? Int,
                       let ph = props[kCGImagePropertyPixelHeight] as? Int,
                       pw > 0, ph > 0 {
                        dimText = "\(fileName) · \(pw) × \(ph)"
                    }
                    DispatchQueue.main.async {
                        guard let self, self.currentItemID == expectedID else { return }
                        if let img {
                            self.fileImagePreviewView.image = img
                            if let dimText {
                                self.fileNameLabel.stringValue = dimText
                            }
                        } else {
                            self.fileImagePreviewView.isHidden = true
                            self.fileIconView.isHidden = false
                            self.fileIconView.image = NSWorkspace.shared.icon(forFile: singlePath)
                        }
                    }
                }
            } else {
                fileIconView.isHidden = false
                if let firstPath = paths.first {
                    fileIconView.image = NSWorkspace.shared.icon(forFile: firstPath)
                    fileNameLabel.stringValue = URL(fileURLWithPath: firstPath).lastPathComponent
                } else {
                    fileIconView.image = NSImage(systemSymbolName: "doc", accessibilityDescription: nil)
                    fileNameLabel.stringValue = item.title
                }
            }

        case .link:
            let displayURL = Self.cleanDisplayURL(meta.linkURL ?? item.plainText ?? "")
            if let thumbPath = meta.linkThumbnailPath {
                linkOGContainer.isHidden = false
                linkTitleLabel.stringValue = meta.linkTitle ?? meta.linkDomain ?? item.title
                linkURLLabel.stringValue = displayURL
                let url = storage.thumbnailURL(for: thumbPath)
                let expectedID = item.id
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let img = NSImage(contentsOf: url)
                    DispatchQueue.main.async {
                        guard let self, self.currentItemID == expectedID else { return }
                        self.linkThumbView.image = img
                    }
                }
            } else {
                linkFallbackContainer.isHidden = false
                linkFallbackURLLabel.stringValue = displayURL
            }
        }

        if index < 9 {
            shortcutOverlay.stringValue = "⌘\(index + 1)"
            shortcutPillView.alphaValue = showShortcutHint ? 1.0 : 0.0
        } else {
            shortcutPillView.alphaValue = 0.0
        }

        imageCheckerboard.needsLayout = true
        updateSelectionAppearance(animated: false)
    }

    // MARK: - Image & Typography Helpers

    private static func isImageFilePath(_ path: String) -> Bool {
        ImageTypeSupport.isImageFilePath(path)
    }

    nonisolated private static func downsampledImage(from data: Data, maxPixelSize: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return thumbnailFromSource(source, maxPixelSize: maxPixelSize)
    }

    nonisolated private static func downsampledImage(fromFileURL url: URL, maxPixelSize: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return thumbnailFromSource(source, maxPixelSize: maxPixelSize)
    }

    nonisolated private static func thumbnailFromSource(_ source: CGImageSource, maxPixelSize: Int) -> NSImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    private static func styledBodyText(_ text: String, font: NSFont) -> NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.lineHeightMultiple = 1.22
        style.lineBreakMode = .byTruncatingTail
        return NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: style
            ]
        )
    }

    private static func cleanDisplayURL(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["https://www.", "http://www.", "https://", "http://"] {
            if s.lowercased().hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count))
                break
            }
        }
        if s.hasSuffix("/") { s.removeLast() }
        return s
    }

    private static func relativeTimeString(from timestamp: TimeInterval) -> String {
        let delta = max(0, Date().timeIntervalSince1970 - timestamp)
        if delta < 5 { return "现在" }
        if delta < 60 { return "\(Int(delta))秒钟前" }
        if delta < 3600 { return "\(Int(delta / 60))分钟前" }
        if delta < 86400 { return "\(Int(delta / 3600))小时前" }
        let days = Int(delta / 86400)
        if days <= 7 { return "\(days)天前" }
        let fmt = DateFormatter()
        fmt.dateFormat = "M月d日"
        return fmt.string(from: Date(timeIntervalSince1970: timestamp))
    }

    private static func color(fromHex hex: String?) -> NSColor? {
        guard var s = hex?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6 || s.count == 8, let val = UInt64(s, radix: 16) else { return nil }
        if s.count == 6 {
            return NSColor(
                srgbRed: CGFloat((val >> 16) & 0xFF) / 255.0,
                green: CGFloat((val >> 8) & 0xFF) / 255.0,
                blue: CGFloat(val & 0xFF) / 255.0,
                alpha: 1.0
            )
        } else {
            return NSColor(
                srgbRed: CGFloat((val >> 24) & 0xFF) / 255.0,
                green: CGFloat((val >> 16) & 0xFF) / 255.0,
                blue: CGFloat((val >> 8) & 0xFF) / 255.0,
                alpha: CGFloat(val & 0xFF) / 255.0
            )
        }
    }

    private static func contrastingTextColor(for color: NSColor) -> NSColor {
        let srgb = color.usingColorSpace(.sRGB) ?? color
        let lum = 0.299 * srgb.redComponent + 0.587 * srgb.greenComponent + 0.114 * srgb.blueComponent
        return lum > 0.58 ? .black : .white
    }

    private static func defaultAccentColor(for type: ContentType) -> NSColor {
        switch type {
        case .text: return NSColor(srgbRed: 0.18, green: 0.42, blue: 0.90, alpha: 1) // #2E6BE6 Paste royal blue
        case .rtf, .html: return NSColor(srgbRed: 0.49, green: 0.23, blue: 0.93, alpha: 1) // #7C3AED vivid purple
        case .code: return NSColor(srgbRed: 0.09, green: 0.09, blue: 0.11, alpha: 1) // #18181B deep charcoal
        case .image: return NSColor(srgbRed: 0.09, green: 0.64, blue: 0.29, alpha: 1) // #16A34A vivid emerald
        case .file: return NSColor(srgbRed: 0.18, green: 0.42, blue: 0.90, alpha: 1) // #2E6BE6 clean blue
        case .link: return NSColor(srgbRed: 0.04, green: 0.04, blue: 0.05, alpha: 1) // #0B0B0D obsidian black
        case .color: return NSColor(srgbRed: 0.94, green: 0.27, blue: 0.27, alpha: 1) // #EF4444 vivid red
        }
    }
}

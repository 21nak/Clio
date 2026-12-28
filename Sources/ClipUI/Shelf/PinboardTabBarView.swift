import AppKit
import ClipCore
import Foundation

public enum ClioDragType {
    public static let itemID = NSPasteboard.PasteboardType("com.clio.drag.item-id")
    public static let pinboardID = NSPasteboard.PasteboardType("com.clio.drag.pinboard-id")
}

// MARK: - Pinboard Popover Editor (Native Paste-style inline popover with visual color dots)

@MainActor
private final class PinboardEditorViewController: NSViewController, NSTextFieldDelegate {
    private let existing: Pinboard?
    private var selectedHex: String
    private let nameField = NSTextField()
    private var swatchButtons: [(hex: String, view: ColorDotButton)] = []

    var onSave: ((String, String) -> Void)?
    var onDelete: ((Pinboard) -> Void)?
    var onCancel: (() -> Void)?

    init(existing: Pinboard?) {
        self.existing = existing
        self.selectedHex = existing?.colorHex ?? PinboardTabBarView.presetColors[0].hex
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 268, height: existing == nil ? 128 : 132))
        self.view = root

        let titleLabel = NSTextField(labelWithString: existing == nil ? "新建看板" : "编辑看板")
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(titleLabel)

        nameField.placeholderString = "输入看板名称，如：常用、Command…"
        nameField.stringValue = existing?.name ?? ""
        nameField.font = .systemFont(ofSize: 13)
        nameField.bezelStyle = .roundedBezel
        nameField.delegate = self
        nameField.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(nameField)

        let swatchStack = NSStackView()
        swatchStack.orientation = .horizontal
        swatchStack.alignment = .centerY
        swatchStack.distribution = .equalSpacing
        swatchStack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(swatchStack)

        for preset in PinboardTabBarView.presetColors {
            let dot = ColorDotButton(hex: preset.hex, name: preset.name)
            dot.isSelectedDot = preset.hex.caseInsensitiveCompare(selectedHex) == .orderedSame
            dot.onSelect = { [weak self] hex in
                self?.selectColor(hex)
            }
            swatchStack.addArrangedSubview(dot)
            swatchButtons.append((preset.hex, dot))
        }

        let buttonRow = NSView()
        buttonRow.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(buttonRow)

        let saveBtn = NSButton(title: existing == nil ? "创建" : "保存", target: self, action: #selector(handleSave))
        saveBtn.bezelStyle = .rounded
        saveBtn.keyEquivalent = "\r"
        saveBtn.translatesAutoresizingMaskIntoConstraints = false
        buttonRow.addSubview(saveBtn)

        let cancelBtn = NSButton(title: "取消", target: self, action: #selector(handleCancel))
        cancelBtn.bezelStyle = .rounded
        cancelBtn.keyEquivalent = "\u{1b}"
        cancelBtn.translatesAutoresizingMaskIntoConstraints = false
        buttonRow.addSubview(cancelBtn)

        var constraints: [NSLayoutConstraint] = [
            titleLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            titleLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),

            nameField.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 8),
            nameField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            nameField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),

            swatchStack.topAnchor.constraint(equalTo: nameField.bottomAnchor, constant: 11),
            swatchStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            swatchStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            swatchStack.heightAnchor.constraint(equalToConstant: 24),

            buttonRow.topAnchor.constraint(equalTo: swatchStack.bottomAnchor, constant: 12),
            buttonRow.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            buttonRow.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            buttonRow.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            buttonRow.heightAnchor.constraint(equalToConstant: 24),

            saveBtn.trailingAnchor.constraint(equalTo: buttonRow.trailingAnchor),
            saveBtn.centerYAnchor.constraint(equalTo: buttonRow.centerYAnchor),

            cancelBtn.trailingAnchor.constraint(equalTo: saveBtn.leadingAnchor, constant: -8),
            cancelBtn.centerYAnchor.constraint(equalTo: buttonRow.centerYAnchor)
        ]

        if let existing {
            let deleteBtn = NSButton(title: "删除", target: self, action: #selector(handleDelete))
            deleteBtn.bezelStyle = .rounded
            deleteBtn.contentTintColor = .systemRed
            deleteBtn.translatesAutoresizingMaskIntoConstraints = false
            buttonRow.addSubview(deleteBtn)
            constraints.append(contentsOf: [
                deleteBtn.leadingAnchor.constraint(equalTo: buttonRow.leadingAnchor),
                deleteBtn.centerYAnchor.constraint(equalTo: buttonRow.centerYAnchor)
            ])
            _ = existing
        }

        NSLayoutConstraint.activate(constraints)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        // NSPopover attached to a non-activating NSPanel requires activating the app & making popover window key
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async { [weak self] in
            guard let self, let win = self.view.window else { return }
            win.makeKey()
            win.makeFirstResponder(self.nameField)
            self.nameField.currentEditor()?.selectAll(nil)
        }
    }

    private func selectColor(_ hex: String) {
        selectedHex = hex
        for item in swatchButtons {
            item.view.isSelectedDot = item.hex.caseInsensitiveCompare(hex) == .orderedSame
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            handleSave()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            handleCancel()
            return true
        }
        return false
    }

    @objc private func handleSave() {
        let trimmed = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            NSSound.beep()
            return
        }
        onSave?(trimmed, selectedHex)
    }

    @objc private func handleCancel() {
        onCancel?()
    }

    @objc private func handleDelete() {
        guard let existing else { return }
        onDelete?(existing)
    }
}

@MainActor
private final class ColorDotButton: NSView {
    let hex: String
    private let outerRing = NSView()
    private let dotLayerView = NSView()

    var isSelectedDot: Bool = false {
        didSet { updateState() }
    }
    var onSelect: ((String) -> Void)?

    init(hex: String, name: String) {
        self.hex = hex
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        toolTip = name

        outerRing.wantsLayer = true
        outerRing.layer?.cornerRadius = 11
        outerRing.layer?.borderWidth = 2
        outerRing.translatesAutoresizingMaskIntoConstraints = false
        addSubview(outerRing)

        dotLayerView.wantsLayer = true
        dotLayerView.layer?.cornerRadius = 7.5
        dotLayerView.layer?.backgroundColor = PinboardTabBarView.color(fromHex: hex).cgColor
        dotLayerView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(dotLayerView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 22),
            heightAnchor.constraint(equalToConstant: 22),

            outerRing.topAnchor.constraint(equalTo: topAnchor),
            outerRing.bottomAnchor.constraint(equalTo: bottomAnchor),
            outerRing.leadingAnchor.constraint(equalTo: leadingAnchor),
            outerRing.trailingAnchor.constraint(equalTo: trailingAnchor),

            dotLayerView.centerXAnchor.constraint(equalTo: centerXAnchor),
            dotLayerView.centerYAnchor.constraint(equalTo: centerYAnchor),
            dotLayerView.widthAnchor.constraint(equalToConstant: 15),
            dotLayerView.heightAnchor.constraint(equalToConstant: 15)
        ])

        updateState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func updateState() {
        outerRing.layer?.borderColor = isSelectedDot
            ? PinboardTabBarView.color(fromHex: hex).cgColor
            : NSColor.clear.cgColor
    }

    override func mouseDown(with event: NSEvent) {
        onSelect?(hex)
    }
}

// MARK: - Pinboard Tab Button (Supports click, double-click edit, card drop, and tab drag-to-reorder)

@MainActor
private final class PinboardTabButton: NSView, NSDraggingSource {
    let pinboard: Pinboard? // nil represents "剪贴板历史"
    private let dotView = NSView()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private var trackingArea: NSTrackingArea?
    private var mouseDownLocation: NSPoint?

    var isSelectedTab: Bool = false {
        didSet {
            if oldValue != isSelectedTab {
                updateAppearance(animated: true)
            }
        }
    }
    var isDropHighlighted: Bool = false {
        didSet {
            if oldValue != isDropHighlighted {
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
    var onDoubleClick: (() -> Void)?
    var onDropItemID: ((String, Bool) -> Void)?
    var onDropPinboardID: ((String) -> Void)?
    var onContextMenu: ((NSEvent) -> NSMenu?)?

    init(pinboard: Pinboard?, title: String, dotColor: NSColor?, symbolName: String? = nil) {
        self.pinboard = pinboard
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false

        if pinboard != nil {
            registerForDraggedTypes([ClioDragType.itemID, ClioDragType.pinboardID])
        }

        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 4
        dotView.layer?.backgroundColor = (dotColor ?? .systemBlue).cgColor
        dotView.isHidden = (dotColor == nil)
        dotView.translatesAutoresizingMaskIntoConstraints = false

        if let symbolName {
            let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .medium)
            iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: title)?
                .withSymbolConfiguration(cfg)
            iconView.image?.isTemplate = true
            iconView.isHidden = false
        } else {
            iconView.isHidden = true
        }
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.stringValue = title
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(dotView)
        addSubview(iconView)
        addSubview(titleLabel)

        if symbolName != nil {
            NSLayoutConstraint.activate([
                iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
                iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
                iconView.widthAnchor.constraint(equalToConstant: 15),
                iconView.heightAnchor.constraint(equalToConstant: 15),

                titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 5),
                titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
                titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
                heightAnchor.constraint(equalToConstant: 28)
            ])
        } else if dotColor != nil {
            NSLayoutConstraint.activate([
                dotView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
                dotView.centerYAnchor.constraint(equalTo: centerYAnchor),
                dotView.widthAnchor.constraint(equalToConstant: 8),
                dotView.heightAnchor.constraint(equalToConstant: 8),

                titleLabel.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 6),
                titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -11),
                titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
                heightAnchor.constraint(equalToConstant: 28)
            ])
        } else {
            NSLayoutConstraint.activate([
                titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
                titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -11),
                titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
                heightAnchor.constraint(equalToConstant: 28)
            ])
        }

        updateAppearance(animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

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

        let apply = {
            if self.isDropHighlighted {
                self.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.24).cgColor
                self.layer?.borderWidth = 1.5
                self.layer?.borderColor = NSColor.controlAccentColor.cgColor
                self.layer?.shadowOpacity = 0.14
                self.layer?.transform = CATransform3DMakeScale(1.05, 1.05, 1.0)
                self.titleLabel.textColor = primaryInk
                self.iconView.contentTintColor = primaryInk
            } else if self.isSelectedTab {
                // Background pill is rendered by the sliding selectionIndicatorView underneath
                self.layer?.backgroundColor = NSColor.clear.cgColor
                self.layer?.borderWidth = 0
                self.layer?.borderColor = NSColor.clear.cgColor
                self.layer?.shadowOpacity = 0
                self.layer?.transform = CATransform3DIdentity
                self.titleLabel.textColor = primaryInk
                self.titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
                self.iconView.contentTintColor = primaryInk
            } else if self.isHovered {
                self.layer?.backgroundColor = isDark
                    ? NSColor.white.withAlphaComponent(0.10).cgColor
                    : NSColor.black.withAlphaComponent(0.05).cgColor
                self.layer?.borderWidth = 0
                self.layer?.borderColor = NSColor.clear.cgColor
                self.layer?.shadowOpacity = 0
                self.layer?.transform = CATransform3DIdentity
                self.titleLabel.textColor = primaryInk
                self.titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
                self.iconView.contentTintColor = primaryInk
            } else {
                self.layer?.backgroundColor = NSColor.clear.cgColor
                self.layer?.borderWidth = 0
                self.layer?.borderColor = NSColor.clear.cgColor
                self.layer?.shadowOpacity = 0
                self.layer?.transform = CATransform3DIdentity
                self.titleLabel.textColor = secondaryInk
                self.titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
                self.iconView.contentTintColor = secondaryInk
            }
        }

        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.15
                ctx.allowsImplicitAnimation = true
                apply()
            }
        } else {
            apply()
        }
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownLocation = convert(event.locationInWindow, from: nil)
        if event.clickCount == 2, pinboard != nil {
            onDoubleClick?()
        } else {
            onClick?()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let pinboard, let start = mouseDownLocation else { return }
        let current = convert(event.locationInWindow, from: nil)
        guard hypot(current.x - start.x, current.y - start.y) > 5 else { return }
        mouseDownLocation = nil

        let pbItem = NSPasteboardItem()
        pbItem.setString(pinboard.id, forType: ClioDragType.pinboardID)
        let draggingItem = NSDraggingItem(pasteboardWriter: pbItem)
        draggingItem.setDraggingFrame(bounds, contents: snapshotImage())
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    private func snapshotImage() -> NSImage {
        let rep = bitmapImageRepForCachingDisplay(in: bounds)
        let image = NSImage(size: bounds.size)
        if let rep {
            cacheDisplay(in: bounds, to: rep)
            image.addRepresentation(rep)
        }
        return image
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        onContextMenu?(event)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard let pinboard else { return [] }
        let types = sender.draggingPasteboard.types ?? []
        if types.contains(ClioDragType.itemID) {
            isDropHighlighted = true
            return NSEvent.modifierFlags.contains(.option) ? .copy : .move
        }
        if types.contains(ClioDragType.pinboardID),
           let draggedID = sender.draggingPasteboard.string(forType: ClioDragType.pinboardID),
           draggedID != pinboard.id {
            isDropHighlighted = true
            return .move
        }
        return []
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        isDropHighlighted = false
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        isDropHighlighted = false
        let types = sender.draggingPasteboard.types ?? []
        if types.contains(ClioDragType.itemID),
           let itemID = sender.draggingPasteboard.string(forType: ClioDragType.itemID),
           !itemID.isEmpty {
            let isCopy = NSEvent.modifierFlags.contains(.option)
            onDropItemID?(itemID, isCopy)
            return true
        }
        if types.contains(ClioDragType.pinboardID),
           let draggedID = sender.draggingPasteboard.string(forType: ClioDragType.pinboardID),
           !draggedID.isEmpty {
            onDropPinboardID?(draggedID)
            return true
        }
        return false
    }
}

// MARK: - Pinboard Tab Bar View

@MainActor
public final class PinboardTabBarView: NSView, NSPopoverDelegate {
    private let selectionIndicatorView = NSView()
    private let stackView = NSStackView()
    private let addButton = GlassIconButton(symbolName: "plus", pointSize: 13.5, weight: .medium, diameter: 28, toolTip: "新建看板")
    private var tabButtons: [PinboardTabButton] = []
    private var currentPinboards: [Pinboard] = []
    private var selectedBoardID: String?
    private var activePopover: NSPopover?
    private static let appleSlideCurve = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)

    public var isPopoverShown: Bool {
        activePopover?.isShown == true
    }

    /// High-saturation, vibrant Paste-inspired pinboard colors (8 dots)
    public static let presetColors: [(name: String, hex: String)] = [
        ("亮红", "#EF4444"),
        ("活力橙", "#F97316"),
        ("明黄", "#EAB308"),
        ("鲜明翠绿", "#16A34A"),
        ("青碧", "#06B6D4"),
        ("皇家蓝", "#2E6BE6"),
        ("明紫", "#7C3AED"),
        ("玫粉", "#EC4899")
    ]

    public var onSelectPinboard: ((String?) -> Void)?
    public var onCreatePinboard: ((String, String) -> Void)?
    public var onUpdatePinboard: ((Pinboard, String, String) -> Void)?
    public var onReorderPinboards: (([String]) -> Void)?
    public var onDeletePinboard: ((Pinboard) -> Void)?
    public var onDropItemToPinboard: ((String, String, Bool) -> Void)?

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false

        selectionIndicatorView.wantsLayer = true
        selectionIndicatorView.layer?.cornerRadius = 14
        selectionIndicatorView.layer?.cornerCurve = .continuous
        selectionIndicatorView.layer?.shadowColor = NSColor.black.cgColor
        selectionIndicatorView.layer?.shadowOffset = CGSize(width: 0, height: -1)
        selectionIndicatorView.layer?.shadowRadius = 3
        addSubview(selectionIndicatorView)

        stackView.orientation = .horizontal
        stackView.alignment = .centerY
        stackView.spacing = 4
        stackView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stackView)

        addButton.onClick = { [weak self] in
            guard let self else { return }
            self.showPopoverEditor(existing: nil, relativeTo: self.addButton)
        }
        addSubview(addButton)

        NSLayoutConstraint.activate([
            stackView.leadingAnchor.constraint(equalTo: leadingAnchor),
            stackView.centerYAnchor.constraint(equalTo: centerYAnchor),

            addButton.leadingAnchor.constraint(equalTo: stackView.trailingAnchor, constant: 6),
            addButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            addButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 32)
        ])

        updateIndicatorAppearance()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateIndicatorAppearance()
    }

    public override func layout() {
        super.layout()
        moveSelectionIndicator(animated: false)
    }

    private func updateIndicatorAppearance() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let selectedBoard = selectedBoardID.flatMap { id in currentPinboards.first(where: { $0.id == id }) }
        let accentColor = selectedBoard.map { Self.color(fromHex: $0.colorHex) }

        // Crisp elevated frosted-glass pill with subtle board-color border glow
        selectionIndicatorView.layer?.backgroundColor = isDark
            ? NSColor.white.withAlphaComponent(0.24).cgColor
            : NSColor.white.withAlphaComponent(0.94).cgColor
        selectionIndicatorView.layer?.borderWidth = accentColor != nil ? 1.5 : 1.0
        if let accentColor {
            selectionIndicatorView.layer?.borderColor = accentColor.withAlphaComponent(isDark ? 0.72 : 0.55).cgColor
            selectionIndicatorView.layer?.shadowColor = accentColor.cgColor
            selectionIndicatorView.layer?.shadowOpacity = isDark ? 0.35 : 0.22
            selectionIndicatorView.layer?.shadowRadius = 7
        } else {
            selectionIndicatorView.layer?.borderColor = isDark
                ? NSColor.white.withAlphaComponent(0.30).cgColor
                : NSColor.black.withAlphaComponent(0.10).cgColor
            selectionIndicatorView.layer?.shadowColor = NSColor.black.cgColor
            selectionIndicatorView.layer?.shadowOpacity = isDark ? 0.28 : 0.14
            selectionIndicatorView.layer?.shadowRadius = 6
        }
    }

    private func moveSelectionIndicator(animated: Bool) {
        updateIndicatorAppearance()
        guard let targetBtn = tabButtons.first(where: { $0.pinboard?.id == selectedBoardID }),
              targetBtn.bounds.width > 0 else {
            selectionIndicatorView.isHidden = true
            return
        }
        let targetFrame = convert(targetBtn.bounds, from: targetBtn)
        let wasHidden = selectionIndicatorView.isHidden || selectionIndicatorView.frame.width == 0
        selectionIndicatorView.isHidden = false

        if animated && !wasHidden {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.24
                ctx.timingFunction = Self.appleSlideCurve
                ctx.allowsImplicitAnimation = true
                selectionIndicatorView.animator().frame = targetFrame
            }
        } else {
            selectionIndicatorView.frame = targetFrame
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public func reload(pinboards: [Pinboard], selectedPinboardID: String?) {
        currentPinboards = pinboards
        selectedBoardID = selectedPinboardID
        for v in stackView.arrangedSubviews {
            stackView.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        tabButtons.removeAll()

        let historyBtn = PinboardTabButton(
            pinboard: nil,
            title: "剪贴板历史",
            dotColor: nil,
            symbolName: "clock.arrow.circlepath"
        )
        historyBtn.isSelectedTab = (selectedPinboardID == nil)
        historyBtn.onClick = { [weak self] in
            self?.onSelectPinboard?(nil)
        }
        stackView.addArrangedSubview(historyBtn)
        tabButtons.append(historyBtn)

        for board in pinboards {
            let dotColor = Self.color(fromHex: board.colorHex)
            let btn = PinboardTabButton(pinboard: board, title: board.name, dotColor: dotColor)
            btn.isSelectedTab = (selectedPinboardID == board.id)
            btn.onClick = { [weak self] in
                self?.onSelectPinboard?(board.id)
            }
            btn.onDoubleClick = { [weak self, weak btn] in
                guard let self, let btn else { return }
                self.showPopoverEditor(existing: board, relativeTo: btn)
            }
            btn.onDropItemID = { [weak self] itemID, isCopy in
                self?.onDropItemToPinboard?(itemID, board.id, isCopy)
            }
            btn.onDropPinboardID = { [weak self] draggedID in
                self?.reorderBoard(draggedID: draggedID, ontoTargetID: board.id)
            }
            btn.onContextMenu = { [weak self, weak btn] _ in
                guard let self, let btn else { return nil }
                return self.makeContextMenu(for: board, anchorView: btn)
            }
            stackView.addArrangedSubview(btn)
            tabButtons.append(btn)
        }

        layoutSubtreeIfNeeded()
        moveSelectionIndicator(animated: false)
    }

    /// Zero-flicker in-place selection update with Apple-style sliding pill indicator.
    public func updateSelection(selectedPinboardID: String?, animated: Bool = true) {
        selectedBoardID = selectedPinboardID
        for btn in tabButtons {
            btn.isSelectedTab = (btn.pinboard?.id == selectedPinboardID)
        }
        layoutSubtreeIfNeeded()
        moveSelectionIndicator(animated: animated)
    }

    public func promptCreatePinboard(onCreated: ((String, String) -> Void)? = nil) {
        showPopoverEditor(existing: nil, relativeTo: addButton, overrideCreate: onCreated)
    }

    private func reorderBoard(draggedID: String, ontoTargetID targetID: String) {
        var ids = currentPinboards.map(\.id)
        guard let fromIdx = ids.firstIndex(of: draggedID),
              let toIdx = ids.firstIndex(of: targetID),
              fromIdx != toIdx else { return }
        let moved = ids.remove(at: fromIdx)
        ids.insert(moved, at: toIdx)
        onReorderPinboards?(ids)
    }

    private func moveBoard(_ board: Pinboard, delta: Int) {
        var ids = currentPinboards.map(\.id)
        guard let idx = ids.firstIndex(of: board.id) else { return }
        let targetIdx = idx + delta
        guard targetIdx >= 0, targetIdx < ids.count else { return }
        ids.swapAt(idx, targetIdx)
        onReorderPinboards?(ids)
    }

    private func makeContextMenu(for board: Pinboard, anchorView: NSView) -> NSMenu {
        let menu = NSMenu()

        let editItem = NSMenuItem(title: "编辑看板（重命名 / 换色）…", action: #selector(handleEditBoard(_:)), keyEquivalent: "")
        editItem.target = self
        editItem.representedObject = (board, anchorView)
        menu.addItem(editItem)

        if let idx = currentPinboards.firstIndex(where: { $0.id == board.id }), currentPinboards.count > 1 {
            menu.addItem(.separator())
            if idx > 0 {
                let leftItem = NSMenuItem(title: "向左移动", action: #selector(handleMoveLeft(_:)), keyEquivalent: "")
                leftItem.target = self
                leftItem.representedObject = board
                menu.addItem(leftItem)
            }
            if idx < currentPinboards.count - 1 {
                let rightItem = NSMenuItem(title: "向右移动", action: #selector(handleMoveRight(_:)), keyEquivalent: "")
                rightItem.target = self
                rightItem.representedObject = board
                menu.addItem(rightItem)
            }
        }

        menu.addItem(.separator())

        let deleteItem = NSMenuItem(title: "删除看板「\(board.name)」", action: #selector(handleDeleteBoard(_:)), keyEquivalent: "")
        deleteItem.target = self
        deleteItem.representedObject = board
        menu.addItem(deleteItem)

        return menu
    }

    @objc private func handleEditBoard(_ sender: NSMenuItem) {
        guard let (board, anchorView) = sender.representedObject as? (Pinboard, NSView) else { return }
        showPopoverEditor(existing: board, relativeTo: anchorView)
    }

    @objc private func handleMoveLeft(_ sender: NSMenuItem) {
        guard let board = sender.representedObject as? Pinboard else { return }
        moveBoard(board, delta: -1)
    }

    @objc private func handleMoveRight(_ sender: NSMenuItem) {
        guard let board = sender.representedObject as? Pinboard else { return }
        moveBoard(board, delta: 1)
    }

    @objc private func handleDeleteBoard(_ sender: NSMenuItem) {
        guard let board = sender.representedObject as? Pinboard else { return }
        confirmAndDeleteBoard(board)
    }

    private func confirmAndDeleteBoard(_ board: Pinboard) {
        activePopover?.close()
        let alert = NSAlert()
        alert.messageText = "删除看板「\(board.name)」？"
        alert.informativeText = "看板本身会被删除，其中的剪贴板记录仍保留在「剪贴板历史」中。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "删除")
        alert.addButton(withTitle: "取消")
        if alert.runModal() == .alertFirstButtonReturn {
            onDeletePinboard?(board)
        }
    }

    private func showPopoverEditor(
        existing: Pinboard?,
        relativeTo anchorView: NSView,
        overrideCreate: ((String, String) -> Void)? = nil
    ) {
        activePopover?.close()

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        let vc = PinboardEditorViewController(existing: existing)
        vc.onSave = { [weak self, weak popover] name, hex in
            popover?.close()
            if let existing {
                self?.onUpdatePinboard?(existing, name, hex)
            } else if let overrideCreate {
                overrideCreate(name, hex)
            } else {
                self?.onCreatePinboard?(name, hex)
            }
        }
        vc.onDelete = { [weak self] board in
            self?.confirmAndDeleteBoard(board)
        }
        vc.onCancel = { [weak popover] in
            popover?.close()
        }

        popover.contentViewController = vc
        activePopover = popover
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .maxY)
        popover.contentViewController?.view.window?.makeKey()
    }

    public func popoverDidClose(_ notification: Notification) {
        activePopover = nil
        window?.makeKey()
    }

    public static func color(fromHex hex: String) -> NSColor {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let val = UInt64(s, radix: 16) else { return .systemBlue }
        return NSColor(
            srgbRed: CGFloat((val >> 16) & 0xFF) / 255.0,
            green: CGFloat((val >> 8) & 0xFF) / 255.0,
            blue: CGFloat(val & 0xFF) / 255.0,
            alpha: 1.0
        )
    }
}

import AppKit
import EditorCore
import os
import FontMatch
import PDFiumKit
import SwiftUI

// MARK: - Text view

/// The in-place editing text view. Plain text in; the document's styles out: paste
/// is converted to plain text and ⌘B / ⌘I / ⌘U and the font panel do nothing.
final class EditorTextView: NSTextView {
    /// ⌘Return applies the edit. Handled here because command-modified keys
    /// never reach the key-binding path (`insertNewline:`), and the menu item
    /// only works while SwiftUI has focus.
    var onCommandReturn: (() -> Void)?

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }
    override func paste(_ sender: Any?) { pasteAsPlainText(sender) }
    override func changeFont(_ sender: Any?) {}
    override func underline(_ sender: Any?) {}
    override func changeAttributes(_ sender: Any?) {}

    override func selectAll(_ sender: Any?) {
        Logger(subsystem: "com.example.pdfeditor", category: "Editor").debug("selectAll in editor (length \(self.string.count))")
        super.selectAll(sender)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, let key = event.charactersIgnoringModifiers?.lowercased(),
           ["b", "i", "u"].contains(key) {
            return true // styles come from the PDF
        }
        if flags == .command, event.keyCode == 36 || event.keyCode == 76, let onCommandReturn {
            onCommandReturn()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Distance from the view's top to the first line's baseline.
    var firstBaselineOffset: CGFloat? {
        guard let manager = textLayoutManager else { return nil }
        manager.ensureLayout(for: manager.documentRange)
        var offset: CGFloat?
        manager.enumerateTextLayoutFragments(from: manager.documentRange.location, options: [.ensuresLayout]) { fragment in
            if let line = fragment.textLineFragments.first {
                offset = fragment.layoutFragmentFrame.minY + line.typographicBounds.minY + line.glyphOrigin.y
            }
            return false
        }
        return offset.map { $0 + textContainerOrigin.y }
    }

    /// Width of the laid-out text.
    var usedWidth: CGFloat {
        guard let manager = textLayoutManager else { return 0 }
        manager.ensureLayout(for: manager.documentRange)
        return manager.usageBoundsForTextContainer.width
    }
}

// MARK: - Toolbar

/// The floating toolbar shown while editing: font badge (opens the font popover),
/// family, size, colour and alignment controls, Cancel and Apply.
final class EditorHUD: NSView, NSComboBoxDelegate {
    var onApply: (() -> Void)?
    var onCancel: (() -> Void)?
    var onShowFonts: (() -> Void)?
    var onFamily: ((String?) -> Void)?
    var onSize: ((Double) -> Void)?
    var onColor: ((NSColor) -> Void)?
    var onAlignment: ((UnitTextAlignment) -> Void)?

    let badge = NSButton()
    private let familyBox = NSComboBox()
    private let sizeField = NSTextField()
    private let colorWell = NSColorWell(style: .minimal)
    private let alignmentControl: NSSegmentedControl
    private let effect = NSVisualEffectView()
    private let stack = NSStackView()
    private let originalFamily: String
    private static let alignments: [UnitTextAlignment] = [.left, .center, .right, .justify]

    init(family: String, size: Double, color: NSColor, alignment: UnitTextAlignment, multiLine: Bool) {
        originalFamily = family
        let symbols = ["text.alignleft", "text.aligncenter", "text.alignright", "text.justify"]
        let names = [String(localized: "Align Left"), String(localized: "Centre"),
                     String(localized: "Align Right"), String(localized: "Justify")]
        let images = zip(symbols, names).compactMap { NSImage(systemSymbolName: $0, accessibilityDescription: $1) }
        alignmentControl = NSSegmentedControl(images: images, trackingMode: .selectOne, target: nil, action: nil)
        super.init(frame: .zero)

        // Card: material background with a hairline border and a soft shadow.
        wantsLayer = true
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.22
        layer?.shadowRadius = 10
        layer?.shadowOffset = CGSize(width: 0, height: -3)
        effect.material = .popover
        effect.blendingMode = .withinWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 9
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 1.5 : 0.5
        effect.layer?.borderColor = NSColor.separatorColor.cgColor
        effect.autoresizingMask = [.width, .height]
        addSubview(effect)

        badge.bezelStyle = .accessoryBarAction
        badge.controlSize = .small
        badge.imagePosition = .imageTrailing
        badge.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 8, weight: .semibold))
        badge.target = self
        badge.action = #selector(badgeTapped)
        badge.setAccessibilityLabel(String(localized: "Font for this edit. Shows options."))
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)
        badge.setContentHuggingPriority(.required, for: .horizontal)

        familyBox.controlSize = .small
        familyBox.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        familyBox.completes = true
        familyBox.isEditable = true
        familyBox.numberOfVisibleItems = 14
        familyBox.placeholderString = family
        familyBox.addItems(withObjectValues: NSFontManager.shared.availableFontFamilies.sorted())
        familyBox.target = self
        familyBox.action = #selector(familyChanged)
        familyBox.delegate = self
        familyBox.setAccessibilityLabel(String(localized: "Font family"))
        familyBox.widthAnchor.constraint(equalToConstant: 136).isActive = true
        familyBox.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let formatter = NumberFormatter()
        formatter.minimum = 1
        formatter.maximum = 999
        formatter.maximumFractionDigits = 1
        sizeField.formatter = formatter
        sizeField.controlSize = .small
        sizeField.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        sizeField.alignment = .right
        sizeField.doubleValue = (size * 10).rounded() / 10
        sizeField.target = self
        sizeField.action = #selector(sizeChanged)
        sizeField.setAccessibilityLabel(String(localized: "Font size in points"))
        sizeField.widthAnchor.constraint(equalToConstant: 40).isActive = true
        let ptLabel = NSTextField(labelWithString: String(localized: "pt"))
        ptLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        ptLabel.textColor = .secondaryLabelColor
        ptLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        colorWell.color = color
        colorWell.translatesAutoresizingMaskIntoConstraints = false
        colorWell.widthAnchor.constraint(equalToConstant: 18).isActive = true
        colorWell.heightAnchor.constraint(equalToConstant: 18).isActive = true
        colorWell.wantsLayer = true
        colorWell.layer?.cornerRadius = 9
        colorWell.layer?.borderWidth = 1
        colorWell.layer?.borderColor = NSColor.separatorColor.cgColor
        colorWell.toolTip = String(localized: "Text colour")
        colorWell.target = self
        colorWell.action = #selector(colorChanged)
        colorWell.setAccessibilityLabel(String(localized: "Text colour"))

        alignmentControl.controlSize = .small
        alignmentControl.target = self
        alignmentControl.action = #selector(alignmentChanged)
        alignmentControl.selectedSegment = Self.alignments.firstIndex(of: alignment) ?? 0
        alignmentControl.setEnabled(multiLine, forSegment: 3) // justify needs several lines
        for (i, name) in names.enumerated() { alignmentControl.setToolTip(name, forSegment: i) }
        alignmentControl.setAccessibilityLabel(String(localized: "Alignment"))

        let cancel = NSButton(title: String(localized: "Cancel"), target: self, action: #selector(cancelTapped))
        cancel.controlSize = .small
        cancel.bezelStyle = .push
        let apply = NSButton(title: String(localized: "Apply"), target: self, action: #selector(applyTapped))
        apply.controlSize = .small
        apply.bezelStyle = .push
        apply.bezelColor = .controlAccentColor
        apply.toolTip = multiLine ? String(localized: "Apply (⌘Return)") : String(localized: "Apply (Return)")

        let sizeGroup = NSStackView(views: [sizeField, ptLabel])
        sizeGroup.spacing = 3
        stack.setViews([badge, separator(), familyBox, sizeGroup, colorWell, alignmentControl,
                        separator(), cancel, apply], in: .leading)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 7
        stack.setCustomSpacing(4, after: badge)
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            stack.topAnchor.constraint(equalTo: effect.topAnchor),
            stack.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        setAccessibilityRole(.toolbar)
        setAccessibilityLabel(String(localized: "Text editing"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The toolbar's natural size; the HUD is frame-positioned by the editor.
    var fittingCardSize: NSSize {
        stack.layoutSubtreeIfNeeded()
        let size = stack.fittingSize
        return NSSize(width: ceil(size.width), height: ceil(max(size.height, 32)))
    }

    override func layout() {
        super.layout()
        effect.frame = bounds
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: 9, cornerHeight: 9, transform: nil)
    }

    private func separator() -> NSView {
        let box = NSBox()
        box.boxType = .separator
        box.translatesAutoresizingMaskIntoConstraints = false
        box.widthAnchor.constraint(equalToConstant: 1).isActive = true
        box.heightAnchor.constraint(equalToConstant: 18).isActive = true
        return box
    }

    func updateBadge(family: String, word: String, color: NSColor, reason: String) {
        // The family is in the family field; the badge shows the status at a glance.
        let title = NSMutableAttributedString(string: "● ", attributes: [
            .foregroundColor: color, .font: NSFont.systemFont(ofSize: 9),
        ])
        title.append(NSAttributedString(string: word, attributes: [
            .foregroundColor: NSColor.labelColor, .font: NSFont.systemFont(ofSize: 11, weight: .medium),
        ]))
        badge.attributedTitle = title
        familyBox.placeholderString = family
        badge.toolTip = reason
        badge.setAccessibilityValue("\(family), \(word). \(reason)")
    }

    @objc private func badgeTapped() { onShowFonts?() }
    @objc private func applyTapped() {
        // A family typed without Return still counts.
        if familyBox.currentEditor() != nil { familyChanged() }
        onApply?()
    }

    /// Picking from the drop-down list: act when the list closes (not on every
    /// arrow-key move through it), reading the chosen item directly because the
    /// field's text isn't updated yet.
    func comboBoxWillDismiss(_ notification: Notification) {
        guard familyBox.indexOfSelectedItem >= 0,
              let chosen = familyBox.objectValueOfSelectedItem as? String else { return }
        familyBox.stringValue = chosen
        familyChanged()
    }

    /// Tabbing or clicking out of the family field applies what was typed.
    func controlTextDidEndEditing(_ notification: Notification) {
        guard (notification.object as? NSComboBox) === familyBox else { return }
        familyChanged()
    }
    @objc private func cancelTapped() { onCancel?() }
    @objc private func colorChanged() { onColor?(colorWell.color) }
    @objc private func sizeChanged() { if sizeField.doubleValue > 0 { onSize?(sizeField.doubleValue) } }
    @objc private func alignmentChanged() {
        let i = alignmentControl.selectedSegment
        if Self.alignments.indices.contains(i) { onAlignment?(Self.alignments[i]) }
    }
    #if DEBUG
    /// Centre of a named toolbar control in window coordinates (debug scripts).
    func debugWindowPoint(forControl name: String) -> NSPoint? {
        let control: NSView? = switch name {
        case "family": familyBox
        case "size": sizeField
        case "color": colorWell
        case "badge": badge
        default: nil
        }
        guard let control, let window = control.window else { return nil }
        let r = control.convert(control.bounds, to: nil)
        _ = window
        return NSPoint(x: r.midX, y: r.midY)
    }
    #endif

    @objc private func familyChanged() {
        let typed = familyBox.stringValue.trimmingCharacters(in: .whitespaces)
        if typed.isEmpty || typed.caseInsensitiveCompare(originalFamily) == .orderedSame {
            onFamily?(nil)
            return
        }
        // Accept only installed families (case-insensitive).
        if let match = NSFontManager.shared.availableFontFamilies
            .first(where: { $0.caseInsensitiveCompare(typed) == .orderedSame }) {
            familyBox.stringValue = match
            onFamily?(match)
        } else {
            NSSound.beep()
        }
    }
}

// MARK: - Controller

/// Runs one in-place edit: shows the backdrop (the page under the unit with its
/// text removed), a transparent text view whose baselines sit on the PDF's, an
/// accent outline, and the floating toolbar. Commits or cancels exactly once.
final class InlineEditController: NSObject, NSTextViewDelegate {
    private static let log = Logger(subsystem: "com.example.pdfeditor", category: "Editor")
    let unit: TextUnit
    let pageIndex: Int

    var onCommit: ((String, PDFDocumentSession.EditStyle) -> Void)?
    var onCancel: (() -> Void)?

    private weak var documentView: NSView?
    private weak var scrollView: NSScrollView?
    private let session: PDFDocumentSession
    private var pageFrame: CGRect
    private let pageHeight: Double
    let zoom: CGFloat
    private let backingScale: CGFloat

    private let backdrop = NSView()
    private let outline = NSView()
    private let textView = EditorTextView(usingTextLayoutManager: true)
    /// Undo for typing inside the editor; see `undoManager(for:)`.
    private let typingUndoManager = UndoManager()
    private var hud: EditorHUD?
    private var hudIsBelow = false
    private var fontPopover: NSPopover?

    private let originalText: String
    private let coverage: Set<Character>
    private let primaryFontName: String
    private let isMultiLine: Bool
    private var style = PDFDocumentSession.EditStyle()
    private var appliedScale: Double = 1
    private(set) var isFinished = false

    private var showsBackdrop: Bool {
        #if DEBUG
        return !UserDefaults.standard.bool(forKey: "PDFEditorDebugNoBackdrop")
        #else
        return true
        #endif
    }

    init(unit: TextUnit, pageIndex: Int, pageFrame: CGRect, pageHeight: Double, zoom: CGFloat,
         backingScale: CGFloat, documentView: NSView, scrollView: NSScrollView, session: PDFDocumentSession) {
        self.unit = unit
        self.pageIndex = pageIndex
        self.pageFrame = pageFrame
        self.pageHeight = pageHeight
        self.zoom = zoom
        self.backingScale = backingScale
        self.documentView = documentView
        self.scrollView = scrollView
        self.session = session
        originalText = unit.flowingText
        coverage = Set(unit.text)
        primaryFontName = unit.lines.first?.runs.first?.fontName ?? ""
        isMultiLine = unit.lines.count > 1
        super.init()
    }

    // MARK: Geometry (document-view coordinates, flipped)

    private func docX(_ x: Double) -> CGFloat { pageFrame.minX + x * zoom }
    private func docY(_ y: Double) -> CGFloat { pageFrame.minY + (pageHeight - y) * zoom }
    private var unitRect: CGRect {
        let b = unit.bounds
        return CGRect(x: docX(b.minX), y: docY(b.maxY), width: b.width * zoom, height: b.height * zoom)
    }

    // MARK: Begin

    func begin(clickPoint: CGPoint?) async {
        guard let documentView else { return }
        Self.log.debug("begin editing unit \(self.unit.id) on page \(self.pageIndex)")
        configureTextView()

        // Backdrop: the page under the unit with the unit's text removed.
        let pad: CGFloat = 2 * zoom
        let backdropRect = unitRect.insetBy(dx: -pad, dy: -pad).intersection(pageFrame)
        backdrop.frame = backdropRect
        backdrop.wantsLayer = true
        backdrop.layer?.contentsGravity = .resize
        backdrop.layer?.backgroundColor = NSColor.white.cgColor
        if showsBackdrop, let image = await renderBackdrop(for: backdropRect) {
            backdrop.layer?.contents = image
        }
        guard !isFinished else {
            Self.log.debug("finished while the backdrop was rendering")
            return
        }

        outline.wantsLayer = true
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        outline.layer?.borderWidth = contrast ? 2 : 1
        outline.layer?.borderColor = NSColor.controlAccentColor.withAlphaComponent(contrast ? 1 : 0.7).cgColor
        outline.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(contrast ? 0 : 0.05).cgColor
        outline.layer?.cornerRadius = 5

        if showsBackdrop { documentView.addSubview(backdrop, positioned: .above, relativeTo: nil) }
        documentView.addSubview(outline, positioned: .above, relativeTo: nil)
        documentView.addSubview(textView, positioned: .above, relativeTo: nil)
        layoutText()
        installHUD()

        documentView.window?.makeFirstResponder(textView)
        placeCaret(at: clickPoint)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let views: [NSView?] = [outline, hud]
            for view in views.compactMap({ $0 }) { view.alphaValue = 0 }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.12
                outline.animator().alphaValue = 1
                hud?.animator().alphaValue = 1
            }, completionHandler: nil)
        }
        #if DEBUG
        if let typed = UserDefaults.standard.string(forKey: "PDFEditorDebugType") {
            textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
            textView.insertText(typed, replacementRange: textView.selectedRange())
        }
        if UserDefaults.standard.bool(forKey: "PDFEditorDebugApply") {
            try? await Task.sleep(for: .milliseconds(600))
            commit()
        }
        #endif
    }

    private func renderBackdrop(for rect: CGRect) async -> CGImage? {
        let local = rect.offsetBy(dx: -pageFrame.minX, dy: -pageFrame.minY)
        let fullWidth = Int((pageFrame.width * backingScale).rounded())
        let fullHeight = Int((pageFrame.height * backingScale).rounded())
        let region = (x: Int((local.minX * backingScale).rounded(.down)),
                      y: Int((local.minY * backingScale).rounded(.down)),
                      width: max(1, Int((local.width * backingScale).rounded(.up))),
                      height: max(1, Int((local.height * backingScale).rounded(.up))))
        return await session.renderBackdrop(index: pageIndex, hiding: unit.objectIndices,
                                            fullPixelWidth: fullWidth, fullPixelHeight: fullHeight,
                                            region: region, scale: backingScale)
    }

    /// The page moved (window resize, sidebar) at the same zoom: move with it
    /// and stay in front of the canvas overlays.
    func reposition(pageFrame newFrame: CGRect) {
        let dx = newFrame.minX - pageFrame.minX, dy = newFrame.minY - pageFrame.minY
        pageFrame = newFrame
        let views: [NSView?] = [backdrop, outline, textView, hud]
        for view in views.compactMap({ $0 }) where view.superview != nil {
            view.frame = view.frame.offsetBy(dx: dx, dy: dy)
            view.superview?.addSubview(view, positioned: .above, relativeTo: nil)
        }
        positionHUD()
    }

    // MARK: Text view

    private static var fontCache: [String: NSFont] = [:]

    /// The overlay font for a run: the installed match for the PDF font, else a
    /// system face with the same category, weight and slant.
    private static func font(for fontName: String, size: CGFloat) -> NSFont {
        let key = "\(fontName)|\(size)"
        if let cached = fontCache[key] { return cached }
        let parsed = FontNameParser.parse(fontName)
        var result: NSFont
        if let resolved = FontResolver.resolveInstalled(parsed), let font = NSFont(name: resolved.postScriptName, size: size) {
            result = font
        } else {
            let weight: NSFont.Weight = parsed.weight >= 600 ? .bold : .regular
            switch parsed.category {
            case .mono: result = .monospacedSystemFont(ofSize: size, weight: weight)
            case .serif:
                let serif = NSFontManager.shared.font(withFamily: "Times New Roman",
                                                      traits: parsed.weight >= 600 ? .boldFontMask : [],
                                                      weight: 5, size: size)
                result = serif ?? .systemFont(ofSize: size, weight: weight)
            case .sans: result = .systemFont(ofSize: size, weight: weight)
            }
            if parsed.italic { result = NSFontManager.shared.convert(result, toHaveTrait: .italicFontMask) }
        }
        fontCache[key] = result
        return result
    }

    private func paragraphStyle() -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        if isMultiLine {
            let pitch = (unit.lines[0].baselineY - unit.lines[1].baselineY) * zoom * appliedScale
            p.minimumLineHeight = pitch
            p.maximumLineHeight = pitch
            p.firstLineHeadIndent = max(0, (unit.lines[0].minX - unit.lines[1].minX) * zoom)
            p.alignment = switch style.alignment ?? unit.alignment {
            case .left: .left
            case .center: .center
            case .right: .right
            case .justify: .justified
            }
        } else {
            p.alignment = .left // single lines are anchored by frame instead
        }
        p.lineBreakMode = isMultiLine ? .byWordWrapping : .byClipping
        return p
    }

    private func attributedText() -> NSAttributedString {
        let result = NSMutableAttributedString()
        let paragraph = paragraphStyle()
        var lastAttributes: [NSAttributedString.Key: Any] = [:]
        for (li, line) in unit.lines.enumerated() {
            if li > 0 { result.append(NSAttributedString(string: " ", attributes: lastAttributes)) }
            for run in line.runs {
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: Self.font(for: run.fontName, size: max(1, run.fontSize * zoom)),
                    .foregroundColor: NSColor(srgbRed: run.color.r, green: run.color.g, blue: run.color.b,
                                              alpha: max(0.2, run.color.a)),
                    .baselineOffset: run.baselineOffset * zoom,
                    .paragraphStyle: paragraph,
                ]
                result.append(NSAttributedString(string: run.text, attributes: attributes))
                lastAttributes = attributes
            }
        }
        return result
    }

    private func configureTextView() {
        let tv = textView
        tv.delegate = self
        tv.onCommandReturn = { [weak self] in self?.commit() }
        tv.drawsBackground = false
        tv.isRichText = true
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.usesFontPanel = false
        tv.usesRuler = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.isGrammarCheckingEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
        tv.smartInsertDeleteEnabled = false
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        tv.insertionPointColor = .controlAccentColor
        tv.focusRingType = .none
        tv.setAccessibilityLabel(isMultiLine ? String(localized: "Edit paragraph") : String(localized: "Edit text"))
        tv.setAccessibilityHelp(isMultiLine
            ? String(localized: "Return adds a line. Command-Return applies. Escape cancels.")
            : String(localized: "Return applies. Escape cancels."))

        let text = attributedText()
        tv.textStorage?.setAttributedString(text)
        if text.length > 0 {
            tv.typingAttributes = text.attributes(at: text.length - 1, effectiveRange: nil)
        }
        if isMultiLine {
            let width = unitRect.width + 2
            tv.isHorizontallyResizable = false
            tv.isVerticallyResizable = true
            tv.textContainer?.widthTracksTextView = true
            tv.minSize = NSSize(width: width, height: 0)
            tv.maxSize = NSSize(width: width, height: .greatestFiniteMagnitude)
            tv.frame = NSRect(x: 0, y: 0, width: width, height: unitRect.height)
        } else {
            tv.isHorizontallyResizable = true
            tv.isVerticallyResizable = true
            tv.textContainer?.widthTracksTextView = false
            tv.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                     height: CGFloat.greatestFiniteMagnitude)
            tv.minSize = NSSize(width: 4, height: 0)
            tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        }
    }

    /// Sizes and positions the text view so its first baseline sits on the
    /// unit's first baseline, anchored by alignment for single lines.
    private func layoutText() {
        let tv = textView
        // TextKit 2 lays out lazily: lay out first, then size from what was used.
        if let manager = tv.textLayoutManager { manager.ensureLayout(for: manager.documentRange) }
        tv.sizeToFit()
        let usedHeight = tv.textLayoutManager.map { ceil($0.usageBoundsForTextContainer.height) } ?? tv.frame.height
        let baselineY = docY(unit.lines[0].baselineY)
        let offset = tv.firstBaselineOffset ?? tv.frame.height * 0.8
        var frame = tv.frame
        frame.size.height = max(usedHeight, 1)
        if isMultiLine {
            frame.origin.x = docX(unit.lines[1].minX)
            frame.size.width = unitRect.width + 2
        } else {
            let width = max(tv.usedWidth, 1) + 2 // room for the caret
            frame.size.width = width
            let line = unit.lines[0]
            switch style.alignment ?? unit.alignment {
            case .center: frame.origin.x = docX((line.minX + line.maxX) / 2) - width / 2
            case .right: frame.origin.x = docX(line.maxX) - width + 2
            case .left, .justify: frame.origin.x = docX(line.minX)
            }
        }
        frame.origin.y = baselineY - offset
        tv.frame = frame
        updateOutline()
        positionHUD()
    }

    private func updateOutline() {
        let base = showsBackdrop ? textView.frame.union(backdrop.frame) : textView.frame.union(unitRect)
        outline.frame = base.insetBy(dx: -6, dy: -4)
    }

    private func placeCaret(at clickPoint: CGPoint?) {
        let length = (textView.string as NSString).length
        guard let clickPoint, let documentView else {
            textView.setSelectedRange(NSRange(location: length, length: 0))
            return
        }
        let local = textView.convert(clickPoint, from: documentView)
        let index = textView.characterIndexForInsertion(at: local)
        textView.setSelectedRange(NSRange(location: min(max(0, index), length), length: 0))
    }

    // MARK: Toolbar

    private func installHUD() {
        guard let documentView else { return }
        let run = unit.lines.first?.runs.first
        let color = run.map { NSColor(srgbRed: $0.color.r, green: $0.color.g, blue: $0.color.b, alpha: 1) } ?? .black
        let family = FontNameParser.parse(primaryFontName).family
        let hud = EditorHUD(family: family.isEmpty ? String(localized: "Font") : family,
                            size: unit.lines.first?.fontSize ?? 12, color: color,
                            alignment: unit.alignment, multiLine: isMultiLine)
        hud.onApply = { [weak self] in self?.commit() }
        hud.onCancel = { [weak self] in self?.cancel() }
        hud.onShowFonts = { [weak self] in self?.showFontPopover() }
        hud.onFamily = { [weak self] family in self?.setFamily(family) }
        hud.onSize = { [weak self] size in self?.setSize(size) }
        hud.onColor = { [weak self] color in self?.setColor(color) }
        hud.onAlignment = { [weak self] alignment in self?.setAlignment(alignment) }
        hud.frame.size = hud.fittingCardSize
        documentView.addSubview(hud, positioned: .above, relativeTo: nil)
        self.hud = hud
        updateBadge()
        positionHUD()
    }

    /// Above the text, or below it near the top edge; never over the text.
    private func positionHUD() {
        guard let hud, let scrollView else { return }
        let visible = scrollView.contentView.bounds
        let size = hud.frame.size
        let avoid = outline.frame
        var y = avoid.minY - 8 - size.height
        hudIsBelow = y < visible.minY + 6
        if hudIsBelow { y = avoid.maxY + 8 }
        let x = min(max(avoid.minX, visible.minX + 8), max(visible.minX + 8, visible.maxX - size.width - 8))
        hud.frame.origin = CGPoint(x: x, y: y)
    }

    private func updateBadge() {
        if let family = style.family {
            hud?.updateBadge(family: family, word: FontSource.userPick.badgeWord, color: .controlAccentColor,
                             reason: String(localized: "You picked \(family). It will be embedded in the PDF."))
            return
        }
        let choice = FontChooser.badge(originalFontName: primaryFontName, coverage: coverage, typed: textView.string)
        hud?.updateBadge(family: choice.family, word: choice.source.badgeWord,
                         color: Self.badgeColor(choice.source), reason: choice.reason)
    }

    private static func badgeColor(_ source: FontSource) -> NSColor {
        switch source {
        case .original, .installed: .systemGreen
        case .sameWidths: .systemBlue
        case .lookAlike: .systemOrange
        case .userPick: .controlAccentColor
        case .unavailable: .systemRed
        }
    }

    /// The font popover opens away from the text being edited.
    private func showFontPopover() {
        guard let hud else { return }
        let report = FontReporter.report(originalFontName: primaryFontName, coverage: coverage, typed: textView.string)
        let bundleID = Bundle.main.bundleIdentifier ?? "com.example.pdfeditor"
        let fontName = primaryFontName
        let content = FontPopoverView(report: report) { [weak self] family in
            await self?.downloadFont(family: family, fontName: fontName, bundleID: bundleID)
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: content)
        // The badge's coordinate space is not flipped: .maxY is its top edge.
        popover.show(relativeTo: hud.badge.bounds, of: hud.badge, preferredEdge: hudIsBelow ? .minY : .maxY)
        fontPopover = popover
    }

    private func downloadFont(family: String, fontName: String, bundleID: String) async -> String? {
        let parsed = FontNameParser.parse(fontName)
        do {
            _ = try await GoogleFontsDownloader.download(family: family, weight: parsed.weight,
                                                        italic: parsed.italic, bundleID: bundleID)
            Self.fontCache.removeAll()
            updateBadge()
            return nil
        } catch FontDownloadError.notOnGoogleFonts {
            return String(localized: "\(family) isn’t on Google Fonts.")
        } catch {
            return String(localized: "Couldn’t reach Google Fonts. Check your connection and try again.")
        }
    }

    // MARK: Live style preview

    private func transformFonts(_ transform: (NSFont) -> NSFont) {
        guard let storage = textView.textStorage else { return }
        storage.beginEditing()
        storage.enumerateAttribute(.font, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            if let font = value as? NSFont { storage.addAttribute(.font, value: transform(font), range: range) }
        }
        storage.endEditing()
        if let font = textView.typingAttributes[.font] as? NSFont {
            textView.typingAttributes[.font] = transform(font)
        }
    }

    private func setFamily(_ family: String?) {
        style.family = family
        let target = family ?? FontNameParser.parse(primaryFontName).family
        transformFonts { NSFontManager.shared.convert($0, toFamily: target) }
        updateBadge()
        refocus()
    }

    private func setSize(_ points: Double) {
        let original = unit.lines.first?.fontSize ?? 12
        let scale = max(0.05, points / original)
        let factor = scale / appliedScale
        appliedScale = scale
        style.sizeScale = abs(scale - 1) < 0.001 ? nil : scale
        transformFonts { NSFontManager.shared.convert($0, toSize: $0.pointSize * factor) }
        reapplyParagraphStyle()
        refocus()
    }

    private func setColor(_ color: NSColor) {
        let srgb = color.usingColorSpace(.sRGB) ?? color
        style.color = RawColor(r: srgb.redComponent, g: srgb.greenComponent, b: srgb.blueComponent,
                               a: srgb.alphaComponent)
        if let storage = textView.textStorage {
            storage.addAttribute(.foregroundColor, value: srgb, range: NSRange(location: 0, length: storage.length))
        }
        textView.typingAttributes[.foregroundColor] = srgb
    }

    private func setAlignment(_ alignment: UnitTextAlignment) {
        style.alignment = alignment == unit.alignment ? nil : alignment
        reapplyParagraphStyle()
        refocus()
    }

    private func reapplyParagraphStyle() {
        let paragraph = paragraphStyle()
        if let storage = textView.textStorage {
            storage.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: storage.length))
        }
        textView.typingAttributes[.paragraphStyle] = paragraph
        layoutText()
    }

    #if DEBUG
    func debugWindowPoint(forControl name: String) -> NSPoint? { hud?.debugWindowPoint(forControl: name) }
    #endif

    private func refocus() {
        textView.window?.makeFirstResponder(textView)
    }

    // MARK: NSTextViewDelegate

    /// Typing gets its own undo manager, never the document's. An NSTextView
    /// with undo enabled otherwise registers its typing with the window's undo
    /// manager, which does not retain its targets; once this editor is torn
    /// down after Apply, a later ⌘Z would invoke a text view that no longer
    /// exists. That was a crash seen in roughly one scripted session in ten.
    /// ⌘Z while the editor is open undoes typing; ⌘Z after Apply undoes the
    /// edit as a whole, which is what the document's undo stack holds.
    func undoManager(for view: NSTextView) -> UndoManager? {
        typingUndoManager
    }

    func textDidChange(_ notification: Notification) {
        layoutText()
        updateBadge()
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.cancelOperation(_:)):
            cancel()
            return true
        case #selector(NSResponder.insertNewline(_:)):
            let flags = NSApp.currentEvent?.modifierFlags ?? []
            if flags.contains(.command) {
                commit()
            } else if flags.contains(.shift) || isMultiLine {
                textView.insertText("\n", replacementRange: textView.selectedRange())
            } else {
                commit()
            }
            return true
        case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            textView.insertText("\n", replacementRange: textView.selectedRange())
            return true
        case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)):
            return true // no tab characters in PDF text
        default:
            return false
        }
    }

    func textDidEndEditing(_ notification: Notification) {
        // Clicking elsewhere applies — but not when focus moved into the toolbar.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isFinished, let window = self.textView.window else { return }
            let responder = window.firstResponder
            if responder === self.textView { return }
            if let hud = self.hud, let view = responder as? NSView {
                if view.isDescendant(of: hud) { return }
                if let editor = view as? NSTextView, editor.isFieldEditor,
                   let owner = editor.delegate as? NSView, owner.isDescendant(of: hud) { return }
            }
            Self.log.debug("focus left the editor (\(String(describing: responder))) — applying")
            self.commit()
        }
    }

    // MARK: Finish

    /// Applies the edit. Returns true if a change was submitted (false for a
    /// no-op, which changes nothing and creates no undo step).
    @discardableResult
    func commit() -> Bool {
        guard !isFinished else { return false }
        Self.log.debug("commit")
        let text = textView.string
        let style = self.style
        finish()
        if text == originalText && style.isEmpty {
            onCancel?()
            return false
        }
        onCommit?(text, style)
        return true
    }

    enum Region { case text, toolbar, outside }

    /// Where a document-view point falls relative to the editor (for the cursor
    /// and for clicks).
    func region(at point: CGPoint) -> Region {
        if let hud, hud.frame.contains(point) { return .toolbar }
        if outline.frame.contains(point) { return .text }
        return .outside
    }

    func cancel() {
        guard !isFinished else { return }
        Self.log.debug("cancel")
        finish()
        onCancel?()
    }

    private func finish() {
        isFinished = true
        fontPopover?.close()
        fontPopover = nil
        // Nothing registered for typing may outlive the text view. The private
        // manager is dropped whole; the window's is swept too, in case anything
        // reached it by another route, since it would not retain the target.
        typingUndoManager.removeAllActions()
        if let shared = textView.window?.undoManager {
            shared.removeAllActions(withTarget: textView)
            if let storage = textView.textStorage { shared.removeAllActions(withTarget: storage) }
        }
        let views: [NSView?] = [textView, outline, backdrop, hud]
        for view in views.compactMap({ $0 }) { view.removeFromSuperview() }
        hud = nil
    }
}

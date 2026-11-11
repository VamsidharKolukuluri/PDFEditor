import AppKit
import os
import EditorCore
import FontMatch
import PDFiumKit
import PDFSyntax
import SwiftUI

/// The scrolling page canvas. Wraps an `NSScrollView` whose document view stacks
/// one layer-backed view per page. Visible pages are rendered off the main thread
/// at backing-scale × zoom through the engine actor and cached with an LRU.
struct PDFCanvasView: NSViewRepresentable {
    let session: PDFDocumentSession
    @Bindable var viewer: ViewerState
    /// Called when the user applies an in-place edit to a unit.
    var onEdit: (PDFDocumentSession.EditRequest) -> Void
    /// Called for Arrange-mode changes (move / resize / delete).
    var onArrange: ((PDFDocumentSession.ArrangeRequest) -> Void)? = nil
    /// Called when the Insert tool places new content.
    var onInsert: ((PDFDocumentSession.InsertRequest) -> Void)? = nil
    /// Called to insert the pages of another PDF (used by the debug script).
    var onImportPages: ((Data, Int) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(session: session, viewer: viewer)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = CanvasScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .underPageBackgroundColor
        scrollView.allowsMagnification = false

        let documentView = PageStackView()
        documentView.coordinator = context.coordinator
        scrollView.documentView = documentView
        context.coordinator.scrollView = scrollView
        context.coordinator.documentView = documentView

        let overlay = InspectOverlayView()
        overlay.coordinator = context.coordinator
        documentView.addSubview(overlay)
        context.coordinator.inspectOverlay = overlay
        context.coordinator.onEdit = onEdit
        context.coordinator.onArrange = onArrange
        context.coordinator.onInsert = onInsert
        context.coordinator.onImportPages = onImportPages
        context.coordinator.onMagnify = { [weak coordinator = context.coordinator] factor in
            coordinator?.applyMagnification(factor)
        }

        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.viewportChanged),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        scrollView.contentView.postsBoundsChangedNotifications = true

        // Recompute fit-width when the viewport is resized (not just scrolled).
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.viewportResized),
            name: NSView.frameDidChangeNotification,
            object: scrollView.contentView
        )
        scrollView.contentView.postsFrameChangedNotifications = true

        context.coordinator.reload()
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        // Reading these makes SwiftUI re-run updateNSView when they change.
        let mode = viewer.zoomMode
        let zoom = viewer.zoom
        let jump = viewer.jumpTarget
        let pageCount = session.pageCount
        let inspect = viewer.showDetectedObjects
        let revision = session.revision
        let arrange = viewer.arrangeMode
        let selectionCleared = viewer.selection == nil
        let insertTool = viewer.insertTool
        context.coordinator.apply(mode: mode, zoom: zoom, jumpTarget: jump, pageCount: pageCount, inspect: inspect,
                                  revision: revision, arrange: arrange, selectionCleared: selectionCleared)
        context.coordinator.insertTool = insertTool
        if let command = viewer.pendingEditCommand {
            // Defer: performing it mutates observed state, which must not happen
            // during a view update.
            let coordinator = context.coordinator
            Task { @MainActor in coordinator.perform(command) }
        }
        if let command = viewer.pendingArrangeCommand {
            let coordinator = context.coordinator
            Task { @MainActor in coordinator.perform(command) }
        }
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject {
        let session: PDFDocumentSession
        let viewer: ViewerState

        weak var scrollView: NSScrollView?
        weak var documentView: PageStackView?
        weak var inspectOverlay: InspectOverlayView?
        var onMagnify: ((CGFloat) -> Void)?
        var onEdit: ((PDFDocumentSession.EditRequest) -> Void)?

        /// Detected-object models per page, for Inspect mode and hit-testing.
        private(set) var models: [Int: PageModel] = [:]
        private var inspectEnabled = false

        /// The unit currently highlighted on hover, in document-view coordinates.
        private(set) var hoverRect: CGRect?
        /// The in-place editor, while a unit is being edited.
        private var editor: InlineEditController?
        /// A click on another unit while an edit was being applied: replayed once
        /// the edited page has reloaded.
        private var pendingClick: (point: CGPoint, time: Date, revision: Int)?
        #if DEBUG
        private var didRunDebugEdit = false
        private var didRunDebugScript = false
        #endif

        private var pageViews: [PageView] = []
        private var renderedPixelWidth: [Int: Int] = [:]
        private var inFlight: Set<Int> = []
        private var renderGeneration = 0

        // Render cache: page images are kept in an LRU capped by bytes; offscreen
        // pages are evicted first, and everything offscreen goes under memory pressure.
        private var imageBytes: [Int: Int] = [:]
        private var lruOrder: [Int] = []
        private let cacheByteLimit = 256 * 1024 * 1024
        private var tilesInFlight: Set<String> = []
        private var pressureSource: (any DispatchSourceMemoryPressure)?

        /// Pages larger than this (device pixels, either side) are tiled.
        private static let tileThreshold = 4096
        private static let tileSize = 1024
        /// Longest side of the low-resolution backdrop under the tiles.
        private static let backdropMax = 2048
        private var lastPageCount = -1
        private var lastRevision = 0
        private var lastAppliedZoom: CGFloat = 0
        private var suppressWriteBack = false

        private let hMargin: CGFloat = 24
        private let pageGap: CGFloat = 16
        private let scrollerAllowance: CGFloat = 16

        init(session: PDFDocumentSession, viewer: ViewerState) {
            self.session = session
            self.viewer = viewer
            super.init()
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.evict(force: true) }
            }
            source.resume()
            pressureSource = source
        }

        deinit {
            pressureSource?.cancel()
        }

        /// Forgets every render (zoom, document or layout changed).
        private func invalidateRenders() {
            renderedPixelWidth.removeAll()
            inFlight.removeAll()
            tilesInFlight.removeAll()
            imageBytes.removeAll()
            lruOrder.removeAll()
            renderGeneration += 1
            pageViews.forEach { $0.removeAllTiles() }
        }

        private func visiblePageIndices(margin: CGFloat = 400) -> Set<Int> {
            guard let scrollView else { return [] }
            let visible = scrollView.contentView.bounds.insetBy(dx: 0, dy: -margin)
            return Set(pageViews.indices.filter { pageViews[$0].frame.intersects(visible) })
        }

        /// Records a rendered page image and enforces the byte budget.
        private func noteRendered(page index: Int, bytes: Int) {
            imageBytes[index] = bytes
            lruOrder.removeAll { $0 == index }
            lruOrder.append(index)
            evict(force: false)
        }

        /// Evicts least-recently-used offscreen page images until under budget (or
        /// all offscreen ones when `force`, e.g. on memory pressure).
        private func evict(force: Bool) {
            let visible = visiblePageIndices()
            var total = imageBytes.values.reduce(0, +)
            for index in lruOrder where !visible.contains(index) {
                guard force || total > cacheByteLimit else { break }
                total -= imageBytes[index] ?? 0
                imageBytes[index] = nil
                renderedPixelWidth[index] = nil
                pageViews[index].clearImage()
                pageViews[index].removeAllTiles()
            }
            lruOrder.removeAll { imageBytes[$0] == nil }
        }

        /// Builds the page views from scratch for a freshly opened document.
        func reload() {
            guard let documentView else { return }
            editor?.cancel() // a different document is loading
            pageViews.forEach { $0.removeFromSuperview() }
            pageViews.removeAll()
            invalidateRenders()

            for index in 0..<session.pageCount {
                let pv = PageView(index: index)
                documentView.addSubview(pv)
                pageViews.append(pv)
            }
            lastPageCount = session.pageCount
            lastAppliedZoom = 0
            relayout()
        }

        func apply(mode: ZoomMode, zoom: CGFloat, jumpTarget: Int?, pageCount: Int, inspect: Bool, revision: Int,
                   arrange: Bool = false, selectionCleared: Bool = false) {
            setArrangeEnabled(arrange)
            if selectionCleared, selection != nil, arrangeDrag == nil {
                Self.arrangeLog.debug("selection cleared by viewer state")
                setSelection(nil)
            }
            if pageCount != lastPageCount {
                reload()
            } else if revision != lastRevision {
                // Document bytes changed (edit/undo/revert): drop caches and re-render.
                // A selection we weren't expecting to re-find (undo, revert) is stale.
                if pendingReselect == nil, selection != nil { Self.arrangeLog.debug("selection cleared: revision changed without a pending reselect"); setSelection(nil) }
                lastRevision = revision
                models.removeAll()
                invalidateRenders()
                renderVisiblePages()
                Task { await ensureModelsForVisiblePages() }
            }
            lastRevision = revision
            let effective = effectiveZoom(for: mode, requested: zoom)
            if abs(effective - lastAppliedZoom) > 0.0001 {
                lastAppliedZoom = effective
                relayout()
            }
            if inspect != inspectEnabled {
                inspectEnabled = inspect
                inspectOverlay?.needsDisplay = true
            }
            Task { await ensureModelsForVisiblePages() }
            if let target = jumpTarget {
                scroll(toPage: target)
                suppressWriteBack = true
                viewer.jumpTarget = nil
                suppressWriteBack = false
            }
        }

        /// Fetches detected-object models for visible pages and redraws the overlay.
        func ensureModelsForVisiblePages() async {
            guard let scrollView else { return }
            let visible = scrollView.contentView.bounds.insetBy(dx: 0, dy: -200)
            for (index, pv) in pageViews.enumerated() where pv.frame.intersects(visible) {
                if models[index] == nil {
                    let revision = lastRevision
                    let model = await session.pageModel(index: index)
                    // Drop a model fetched from bytes an edit has since replaced.
                    if revision == lastRevision { models[index] = model }
                }
            }
            inspectOverlay?.needsDisplay = true
            reselectAfterReload()
            // Replay only against the edited page's fresh models, never the
            // pre-edit ones a refresh already in flight may still hold.
            if let pending = pendingClick, editor == nil, session.state == .ready {
                if Date().timeIntervalSince(pending.time) > 4 {
                    pendingClick = nil
                } else if pending.revision != lastRevision, !models.isEmpty {
                    pendingClick = nil
                    handleClick(atDocumentPoint: pending.point)
                }
            }
            #if DEBUG
            // Developer aid: `-PDFEditorDebugEditUnit "<text prefix>"` opens the editor
            // on the first matching unit (with `-PDFEditorDebugType` to type into it).
            if !didRunDebugEdit, let target = UserDefaults.standard.string(forKey: "PDFEditorDebugEditUnit") {
                Logger(subsystem: "com.example.pdfeditor", category: "Editor").debug(
                    "debug edit '\(target)' among \(self.models.values.flatMap { $0.units.map { String($0.flowingText.prefix(20)) } })")
                for (page, model) in models.sorted(by: { $0.key < $1.key }) {
                    if let unit = model.units.first(where: { $0.flowingText.hasPrefix(target) }) {
                        didRunDebugEdit = true
                        beginEditing(pageIndex: page, unit: unit, clickPoint: nil)
                        break
                    }
                }
            }
            if !didRunDebugScript, !models.isEmpty,
               let script = UserDefaults.standard.string(forKey: "PDFEditorDebugScript") {
                didRunDebugScript = true
                Task { await runDebugScript(script) }
            }
            #endif
        }

        #if DEBUG
        /// Developer aid: replays a script of real mouse/keyboard events through
        /// `NSApp.sendEvent`, the same path as user input, so the click → edit → type
        /// → apply flow can be exercised without UI automation. Steps are separated
        /// by "|": `click:<unit prefix>`, `move:<unit prefix>`, `type:<text>`,
        /// `key:return|shiftreturn|cmdreturn|escape|selectall`, `wait:<ms>`.
        /// Restored windows each get a coordinator; only the first runs the script.
        @MainActor private static var debugScriptStarted = false

        private func runDebugScript(_ script: String) async {
            guard !Self.debugScriptStarted else { return }
            Self.debugScriptStarted = true
            let log = Logger(subsystem: "com.example.pdfeditor", category: "Script")
            try? await Task.sleep(for: .milliseconds(800))
            NSApp.activate(ignoringOtherApps: true)
            documentView?.window?.makeKeyAndOrderFront(nil)
            for step in script.split(separator: "|").map(String.init) {
                let parts = step.split(separator: ":", maxSplits: 1).map(String.init)
                let command = parts.first ?? "", argument = parts.count > 1 ? parts[1] : ""
                log.debug("step \(command, privacy: .public): \(argument, privacy: .public)")
                switch command {
                case "click", "move", "shiftclick":
                    // Models load asynchronously: wait up to 4 s for the target.
                    var resolved: NSPoint? = nil
                    for _ in 0..<40 {
                        if let p = debugWindowPoint(forUnit: argument) { resolved = p; break }
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                    guard let point = resolved, let window = documentView?.window else {
                        log.debug("no unit '\(argument, privacy: .public)'")
                        continue
                    }
                    func mouse(_ type: NSEvent.EventType) -> NSEvent? {
                        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil,
                                           eventNumber: 0, clickCount: 1, pressure: 1)
                    }
                    log.debug("target '\(argument, privacy: .public)' at window point \(point.x, privacy: .public),\(point.y, privacy: .public); window frame \(String(describing: window.frame), privacy: .public)")
                    if command == "shiftclick" {
                        let flags: NSEvent.ModifierFlags = .shift
                        if let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                                         windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1),
                           let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                            NSApp.sendEvent(down); NSApp.sendEvent(up)
                        }
                    } else if command == "move" {
                        if let moved = mouse(.mouseMoved) { documentView?.mouseMoved(with: moved) }
                        let cursor = NSCursor.current == .pointingHand ? "pointingHand"
                            : NSCursor.current == .iBeam ? "iBeam" : NSCursor.current == .arrow ? "arrow" : "other"
                        log.debug("cursor=\(cursor, privacy: .public)")
                    } else if let down = mouse(.leftMouseDown), let up = mouse(.leftMouseUp) {
                        NSApp.postEvent(up, atStart: false) // a text view's mouseDown waits for it
                        NSApp.sendEvent(down)
                    }
                case "type":
                    for character in argument { sendKey(String(character), keyCode: 0) }
                case "key":
                    switch argument {
                    case "return": sendKey("\r", keyCode: 36)
                    case "shiftreturn": sendKey("\r", keyCode: 36, flags: .shift)
                    case "cmdreturn": sendKey("\r", keyCode: 36, flags: .command)
                    case "escape": sendKey("\u{1b}", keyCode: 53)
                    case "selectall": sendKey("a", keyCode: 0, flags: .command)
                    case "duplicate": sendKey("d", keyCode: 2, flags: .command)
                    case "undo": sendKey("z", keyCode: 6, flags: .command)
                    case "redo": sendKey("z", keyCode: 6, flags: [.command, .shift])
                    case "delete": sendKey("\u{7f}", keyCode: 51)
                    case "tab": sendKey("\t", keyCode: 48)
                    case "shifttab": sendKey("\t", keyCode: 48, flags: .shift)
                    default: break
                    }
                case "fit":
                    viewer.zoomMode = .fitWidth
                case "models":
                    let summary = models.keys.sorted().map { "\($0):\(models[$0]?.units.count ?? -1)u" }.joined(separator: " ")
                    log.debug("models loaded: [\(summary, privacy: .public)] pages=\(self.pageViews.count, privacy: .public) state=\(String(describing: self.session.state), privacy: .public) selection=\(self.selection?.title ?? "none", privacy: .public) indices=\(String(describing: self.selection?.objectIndices ?? []), privacy: .public) pending=\(self.pendingReselect != nil, privacy: .public)")
                case "arrange":
                    viewer.arrangeMode = argument != "off"
                case "importpages":
                    // Debug aid: import every page of the given file after the current one.
                    guard let bytes = try? Data(contentsOf: URL(fileURLWithPath: argument)) else {
                        log.debug("no file at '\(argument, privacy: .public)'"); continue
                    }
                    let at = viewer.currentPage + 1
                    onImportPages?(bytes, at)
                case "pagecmd":
                    switch argument {
                    case "rotateLeft": viewer.pendingPageCommand = .rotateLeft
                    case "rotateRight": viewer.pendingPageCommand = .rotateRight
                    case "delete": viewer.pendingPageCommand = .delete
                    case "insert": viewer.pendingPageCommand = .insertBlankAfter
                    case "moveUp": viewer.pendingPageCommand = .moveUp
                    case "moveDown": viewer.pendingPageCommand = .moveDown
                    default: break
                    }
                case "page":
                    viewer.jumpTarget = Int(argument) ?? 0
                case "applyedit":
                    viewer.pendingEditCommand = .apply
                case "arrangecmd":
                    switch argument {
                    case "delete": viewer.pendingArrangeCommand = .delete
                    case "front": viewer.pendingArrangeCommand = .bringToFront
                    case "back": viewer.pendingArrangeCommand = .sendToBack
                    default: viewer.pendingArrangeCommand = .duplicate
                    }
                case "insert":
                    switch argument {
                    case "text": viewer.insertTool = .text
                    case "rectangle": viewer.insertTool = .rectangle
                    case "line": viewer.insertTool = .line
                    default: viewer.insertTool = nil
                    }
                case "dblclick":
                    guard let point = debugWindowPoint(forUnit: argument), let window = documentView?.window else { log.debug("no unit '\(argument, privacy: .public)'"); continue }
                    for count in [1, 2] {
                        if let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                         windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1),
                           let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1) {
                            NSApp.sendEvent(down); NSApp.sendEvent(up)
                        }
                        try? await Task.sleep(for: .milliseconds(80))
                    }
                case "drag":
                    // drag:<target>:dx,dy — press on the target, drag by (dx, dy) window points, release.
                    // The target may itself contain ":" (e.g. "#at:x,y"); the delta follows the last one.
                    guard let cut = argument.lastIndex(of: ":") else { log.debug("bad drag '\(argument, privacy: .public)'"); continue }
                    let parts = [String(argument[..<cut]), String(argument[argument.index(after: cut)...])]
                    guard parts.count == 2, let point = debugWindowPoint(forUnit: parts[0]), let window = documentView?.window,
                          parts[1].split(separator: ",").count == 2,
                          let dx = Double(parts[1].split(separator: ",")[0]), let dy = Double(parts[1].split(separator: ",")[1]) else {
                        log.debug("bad drag '\(argument, privacy: .public)'"); continue
                    }
                    func mouse(_ type: NSEvent.EventType, _ at: NSPoint) -> NSEvent? {
                        NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                    }
                    if let down = mouse(.leftMouseDown, point) { NSApp.sendEvent(down) }
                    try? await Task.sleep(for: .milliseconds(100))
                    for step in 1...5 {
                        let f = Double(step) / 5
                        if let moved = mouse(.leftMouseDragged, NSPoint(x: point.x + dx * f, y: point.y + dy * f)) { NSApp.sendEvent(moved) }
                        try? await Task.sleep(for: .milliseconds(40))
                    }
                    if let up = mouse(.leftMouseUp, NSPoint(x: point.x + dx, y: point.y + dy)) { NSApp.sendEvent(up) }
                case "wait":
                    try? await Task.sleep(for: .milliseconds(Int(argument) ?? 300))
                default:
                    break
                }
                try? await Task.sleep(for: .milliseconds(150))
                log.debug("after \(command, privacy: .public): editing=\(self.editor != nil, privacy: .public) responder=\(String(describing: self.documentView?.window?.firstResponder.map { type(of: $0) }), privacy: .public)")
            }
        }

        private func sendKey(_ characters: String, keyCode: UInt16, flags: NSEvent.ModifierFlags = []) {
            guard let window = documentView?.window else { return }
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                                                timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil,
                                                characters: characters, charactersIgnoringModifiers: characters,
                                                isARepeat: false, keyCode: keyCode) {
                    NSApp.sendEvent(event)
                }
            }
        }

        /// Scrolls a document point into view, then returns it in window coordinates.
        private func debugWindow(_ documentPoint: CGPoint) -> NSPoint? {
            documentView?.scrollToVisible(CGRect(x: documentPoint.x - 150, y: documentPoint.y - 150, width: 300, height: 300))
            return documentView?.convert(documentPoint, to: nil)
        }

        private func debugWindowPoint(forUnit prefix: String) -> NSPoint? {
            if prefix.hasPrefix("@") { return editor?.debugWindowPoint(forControl: String(prefix.dropFirst())) }
            let zoom = currentZoom
            // "#image" / "#shape": the first image / the largest shape part on the first page with models.
            if prefix.hasPrefix("#at:") {
                // "#at:x,y" — a page-space point on the first page.
                let parts = prefix.dropFirst(4).split(separator: ",").compactMap { Double($0) }
                guard parts.count == 2, let layout = pageLayout().first else { return nil }
                return debugWindow(documentPoint(fromPage: (parts[0], parts[1]), layout: layout, zoom: zoom))
            }
            if prefix.hasPrefix("#") {
                for layout in pageLayout() {
                    guard let model = models[layout.index] else { continue }
                    if prefix == "#text" {
                        // The first editable text unit with a few characters in it.
                        guard let unit = model.units.first(where: { $0.editable && $0.text.count >= 3 }) else { continue }
                        let rect = documentRect(for: unit.bounds, layout: layout, zoom: zoom)
                        return debugWindow(CGPoint(x: rect.minX + min(12, rect.width / 3), y: rect.midY))
                    }
                    if prefix == "#object" {
                        // The first image, form or shape part — whatever Arrange can grab.
                        let bounds = model.images.first.map(\.bounds) ?? model.forms.first.map(\.bounds)
                            ?? model.shapes.flatMap(\.parts).max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }?.bounds
                        guard let b = bounds else { continue }
                        let rect = documentRect(for: b, layout: layout, zoom: zoom)
                        return debugWindow(CGPoint(x: rect.midX, y: model.images.isEmpty && model.forms.isEmpty ? rect.minY : rect.midY))
                    }
                    let bounds: EdgeRect?
                    if prefix == "#vertex" {
                        // The lowest-left anchor of the current selection (point editing must be on).
                        guard let sel = selection, sel.pageIndex == layout.index,
                              let pt = selectionPoints.values.flatMap({ $0 }).filter({ !$0.isControl }).min(by: { ($0.y, $0.x) < ($1.y, $1.x) }) else { return nil }
                        return debugWindow(documentPoint(fromPage: (pt.x, pt.y), layout: layout, zoom: zoom))
                    }
                    if prefix == "#rule" {
                        // The leftmost interior vertical rule of the current selection.
                        guard let sel = selection, sel.pageIndex == layout.index else { continue }
                        let rules = selectionRules().filter { $0.vertical && $0.position > sel.bounds.minX + 5 && $0.position < sel.bounds.maxX - 5 }
                        guard let r = rules.min(by: { $0.position < $1.position }) else { return nil }
                        let point = documentPoint(fromPage: (r.position, (r.from + r.to) / 2), layout: layout, zoom: zoom)
                        return debugWindow(point)
                    }
                    if prefix == "#image" { bounds = model.images.first?.bounds }
                    else { bounds = model.shapes.flatMap(\.parts).max { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }?.bounds }
                    guard let b = bounds else { continue }
                    let rect = documentRect(for: b, layout: layout, zoom: zoom)
                    // Shapes are outlines: hit the top edge rather than the (empty) centre.
                    let point = prefix == "#shape" ? CGPoint(x: rect.midX, y: rect.minY) : CGPoint(x: rect.midX, y: rect.midY)
                    return debugWindow(point)
                }
                return nil
            }
            for layout in pageLayout() {
                guard let unit = models[layout.index]?.units.first(where: { $0.flowingText.hasPrefix(prefix) }) else { continue }
                let rect = documentRect(for: unit.bounds, layout: layout, zoom: zoom)
                return debugWindow(CGPoint(x: rect.midX, y: rect.midY))
            }
            return nil
        }
        #endif

        /// Layout info the overlay needs to map PDF space to view space.
        func pageLayout() -> [(index: Int, frame: CGRect, pageHeight: Double)] {
            pageViews.enumerated().compactMap { index, pv in
                guard index < session.pageSizes.count else { return nil }
                return (index, pv.frame, session.pageSizes[index].height)
            }
        }

        var currentZoom: CGFloat { lastAppliedZoom > 0 ? lastAppliedZoom : 1 }
        var inspectIsOn: Bool { inspectEnabled }

        // MARK: - Inspector

        /// Details for whatever detected object lies under a point: text units
        /// first, then images, annotations and shapes.
        func inspectedObject(atDocumentPoint p: CGPoint) -> InspectedObject? {
            let zoom = currentZoom
            for layout in pageLayout() {
                guard layout.frame.contains(p), let model = models[layout.index] else { continue }
                let px = (p.x - layout.frame.minX) / zoom
                let py = layout.pageHeight - (p.y - layout.frame.minY) / zoom
                func position(_ b: EdgeRect) -> String {
                    String(format: "x %.1f, y %.1f · %.1f × %.1f pt", b.minX, b.minY, b.width, b.height)
                }
                if let unit = model.units.first(where: { $0.bounds.contains(x: px, y: py) }),
                   let run = unit.lines.first?.runs.first {
                    let parsed = FontNameParser.parse(run.fontName)
                    let matched = FontChooser.choose(parsed: parsed, originalUsable: true)
                    let installed = FontResolver.resolveInstalled(parsed)?.family
                    let color = String(format: "#%02X%02X%02X", Int(run.color.r * 255), Int(run.color.g * 255), Int(run.color.b * 255))
                    return InspectedObject(title: Self.roleDescription(for: unit).capitalized, rows: [
                        (String(localized: "PDF font"), run.fontName.isEmpty ? "—" : run.fontName),
                        (String(localized: "Matched font"), installed ?? "\(matched.family) (\(matched.source.badgeWord))"),
                        (String(localized: "Size"), String(format: "%.1f pt", run.fontSize)),
                        (String(localized: "Colour"), color),
                        (String(localized: "Position"), position(unit.bounds)),
                        (String(localized: "Editable"), unit.editable ? String(localized: "Yes") : (unit.notEditableReason ?? String(localized: "No"))),
                    ])
                }
                if let image = model.images.first(where: { $0.bounds.contains(x: px, y: py) }) {
                    return InspectedObject(title: String(localized: "Image"), rows: [
                        (String(localized: "Pixels"), "\(image.pixelWidth) × \(image.pixelHeight)"),
                        (String(localized: "Bounds"), position(image.bounds)),
                    ])
                }
                if let annot = model.annotations.first(where: { $0.bounds.contains(x: px, y: py) }) {
                    return InspectedObject(title: String(localized: "Annotation"), rows: [
                        (String(localized: "Type"), Self.annotationName(annot.subtype)),
                        (String(localized: "Bounds"), position(annot.bounds)),
                    ])
                }
                if let shape = model.shapes.first(where: { $0.bounds.contains(x: px, y: py) }) {
                    return InspectedObject(title: String(localized: "Shape"), rows: [
                        (String(localized: "Bounds"), position(shape.bounds)),
                        (String(localized: "Paint"), [shape.hasFill ? String(localized: "fill") : nil,
                                                      shape.hasStroke ? String(localized: "stroke") : nil]
                            .compactMap { $0 }.joined(separator: " + ")),
                    ])
                }
            }
            return nil
        }

        static func annotationName(_ subtype: Int) -> String {
            switch subtype {
            case 1: String(localized: "Note")
            case 2: String(localized: "Link")
            case 3: String(localized: "Free text")
            case 9: String(localized: "Highlight")
            case 16: String(localized: "Popup")
            case 20: String(localized: "Form field")
            default: String(localized: "Annotation")
            }
        }

        // MARK: - Accessibility

        /// One accessibility element per detected text unit on the loaded pages, so
        /// VoiceOver can read the document and activate a unit to edit it.
        func accessibilityElements(parent: NSView) -> [NSAccessibilityElement] {
            let zoom = currentZoom
            var elements: [NSAccessibilityElement] = []
            for layout in pageLayout() {
                guard let model = models[layout.index] else { continue }
                for unit in model.units {
                    let element = TextUnitAccessibilityElement()
                    element.setAccessibilityParent(parent)
                    element.setAccessibilityRole(.staticText)
                    element.setAccessibilityRoleDescription(Self.roleDescription(for: unit))
                    element.setAccessibilityLabel(unit.flowingText)
                    element.setAccessibilityValue(unit.flowingText)
                    element.setAccessibilityFrameInParentSpace(
                        documentRect(for: unit.bounds, layout: layout, zoom: zoom))
                    element.setAccessibilityHelp(Self.isEditable(unit)
                        ? String(localized: "Press to edit this text in place.")
                        : unit.notEditableReason)
                    let pageIndex = layout.index
                    element.onPress = { [weak self] in
                        guard let self, Self.isEditable(unit), self.editor == nil else { return false }
                        self.beginEditing(pageIndex: pageIndex, unit: unit, clickPoint: nil)
                        return true
                    }
                    elements.append(element)
                }
            }
            return elements
        }

        private static func roleDescription(for unit: TextUnit) -> String {
            switch unit.kind {
            case .heading: String(localized: "heading")
            case .paragraph: String(localized: "paragraph")
            case .tableCell: String(localized: "table cell")
            case .line: String(localized: "text")
            }
        }

        // MARK: - Hit-testing & in-place editing

        /// Finds the unit under a point given in document-view coordinates.
        func unit(atDocumentPoint p: CGPoint) -> (pageIndex: Int, unit: TextUnit, rect: CGRect)? {
            let zoom = currentZoom
            for layout in pageLayout() {
                guard layout.frame.contains(p), let model = models[layout.index] else { continue }
                let px = (p.x - layout.frame.minX) / zoom
                let py = layout.pageHeight - (p.y - layout.frame.minY) / zoom
                for unit in model.units where unit.bounds.contains(x: px, y: py) {
                    let rect = documentRect(for: unit.bounds, layout: layout, zoom: zoom)
                    return (layout.index, unit, rect)
                }
            }
            return nil
        }

        func documentRect(for b: EdgeRect, layout: (index: Int, frame: CGRect, pageHeight: Double), zoom: CGFloat) -> CGRect {
            CGRect(
                x: layout.frame.minX + b.minX * zoom,
                y: layout.frame.minY + (layout.pageHeight - b.maxY) * zoom,
                width: b.width * zoom,
                height: b.height * zoom
            )
        }

        private static func isEditable(_ unit: TextUnit) -> Bool {
            unit.editable && !unit.objectIndices.isEmpty
        }


        // MARK: Arrange mode (select / move / resize / delete objects)

        var onArrange: ((PDFDocumentSession.ArrangeRequest) -> Void)?
        var onInsert: ((PDFDocumentSession.InsertRequest) -> Void)?
        /// Debug-script hook for File › Insert Pages from PDF….
        var onImportPages: ((Data, Int) -> Void)?
        /// The Insert tool armed from the toolbar; the next click/drag places it.
        var insertTool: ViewerState.InsertTool? {
            didSet { if insertTool != oldValue { inspectOverlay?.needsDisplay = true } }
        }
        /// Drag rectangle while placing new content (document coordinates).
        private(set) var insertDrag: (start: CGPoint, current: CGPoint)?
        private(set) var arrangeEnabled = false
        private(set) var selection: ArrangeSelection?
        private(set) var arrangeHoverRect: CGRect?
        /// Where the selection should be found again once the page reloads, and
        /// which revision the request was made against (reselection waits for the next).
        private var pendingReselect: (pageIndex: Int, bounds: EdgeRect, revision: Int)?

        struct ArrangeDrag {
            enum Mode {
                case move, resize(handle: Int)
                /// Dragging a table rule (all points on one line) of the selected shape.
                case rule(vertical: Bool, position: Double)
                /// Dragging one vertex of the selected path.
                case point(objectIndex: Int, index: Int)
                /// Rubber-band selection on empty space.
                case marquee
            }
            var mode: Mode
            var start: CGPoint
            var original: CGRect   // document coordinates
            var current: CGRect
            var uniform: Bool
        }
        private(set) var arrangeDrag: ArrangeDrag?
        /// Path points of the selected shape's objects (page space), for rule and
        /// vertex dragging; loaded when a shape is selected.
        private(set) var selectionPoints: [Int: [PDFiumDocument.PathPoint]] = [:]
        /// Vertex editing (double-click a shape) shows and drags individual points.
        private(set) var pointEditing = false
        /// The vertex picked in point editing (Delete removes it).
        private(set) var selectedVertex: (objectIndex: Int, index: Int)?
        /// The rule under the pointer: vertical?, position (page), span (page).
        private(set) var hoverRule: (vertical: Bool, position: Double, from: Double, to: Double, pageIndex: Int)?

        func setArrangeEnabled(_ on: Bool) {
            guard on != arrangeEnabled else { return }
            Self.arrangeLog.debug("arrange mode \(on, privacy: .public)")
            arrangeEnabled = on
            if !on { setSelection(nil); arrangeDrag = nil }
            arrangeHoverRect = nil
            if on, editor != nil { editor?.cancel() }
            inspectOverlay?.needsDisplay = true
        }

        /// Everything selectable on a page, in reading order (top-left first).
        private func selectableItems(onPage index: Int) -> [ArrangeSelection] {
            guard let model = models[index] else { return [] }
            var items: [ArrangeSelection] = []
            for image in model.images where image.objectIndex >= 0 {
                items.append(ArrangeSelection(pageIndex: index, kind: .image, objectIndices: [image.objectIndex], bounds: image.bounds))
            }
            for form in model.forms {
                items.append(ArrangeSelection(pageIndex: index, kind: .form, objectIndices: [form.objectIndex], bounds: form.bounds))
            }
            for shape in model.shapes {
                for part in shape.parts {
                    items.append(ArrangeSelection(pageIndex: index, kind: .shape, objectIndices: [part.objectIndex], bounds: part.bounds,
                                                  fillColor: part.fillColor, strokeColor: part.strokeColor, lineWidth: part.hasStroke ? part.lineWidth : nil))
                }
            }
            for unit in model.units where !unit.objectIndices.isEmpty {
                items.append(ArrangeSelection(pageIndex: index, kind: .text, objectIndices: unit.objectIndices, bounds: unit.bounds, unit: unit))
            }
            return items.sorted { a, b in
                abs(a.bounds.maxY - b.bounds.maxY) > 2 ? a.bounds.maxY > b.bounds.maxY : a.bounds.minX < b.bounds.minX
            }
        }

        /// Tab / ⇧Tab: select the next (or previous) object on the visible page.
        func selectNeighbouringObject(forward: Bool) {
            let pageIndex = selection?.pageIndex ?? pageLayout().first { $0.frame.intersects(scrollView?.contentView.bounds ?? .zero) }?.index ?? 0
            let items = selectableItems(onPage: pageIndex)
            guard !items.isEmpty else { return }
            let current = selection.flatMap { sel in items.firstIndex { $0.objectIndices == sel.objectIndices } }
            let next: Int
            if let current { next = (current + (forward ? 1 : items.count - 1)) % items.count } else { next = forward ? 0 : items.count - 1 }
            setSelection(items[next])
            if let rect = selectionDocumentRect() { documentView?.scrollToVisible(rect.insetBy(dx: -40, dy: -40)) }
        }

        /// What VoiceOver says for the current selection.
        private func describe(_ sel: ArrangeSelection) -> String {
            let w = sel.bounds.maxX - sel.bounds.minX, h = sel.bounds.maxY - sel.bounds.minY
            let size = String(format: "%.0f by %.0f points", w, h)
            if !sel.members.isEmpty { return String(localized: "\(sel.members.count + 1) objects selected, \(size)") }
            switch sel.kind {
            case .text:
                let text = sel.unit?.text.prefix(40) ?? ""
                return String(localized: "Text block selected, \(String(text)), \(size)")
            case .image: return String(localized: "Image selected, \(size)")
            case .form: return String(localized: "Drawing selected, \(size)")
            case .shape: return String(localized: "Shape selected, \(size)")
            }
        }

        private func announce(_ message: String) {
            guard NSWorkspace.shared.isVoiceOverEnabled else { return }
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }

        private func setSelection(_ sel: ArrangeSelection?) {
            if sel?.objectIndices != selection?.objectIndices || sel?.pageIndex != selection?.pageIndex {
                selectionPoints = [:]
                pointEditing = false
                if let sel, sel.kind == .shape { loadSelectionPoints(for: sel) }
            }
            let changed = sel?.objectIndices != selection?.objectIndices || sel?.members.count != selection?.members.count
            selection = sel
            hoverRule = nil
            if viewer.selection != sel { viewer.selection = sel }
            inspectOverlay?.needsDisplay = true
            if changed, let sel { announce(describe(sel)) }
        }

        private func loadSelectionPoints(for sel: ArrangeSelection) {
            let indices = sel.objectIndices, pageIndex = sel.pageIndex
            Task { [weak self] in
                guard let self else { return }
                var points: [Int: [PDFiumDocument.PathPoint]] = [:]
                for index in indices {
                    if let p = await self.session.pathPoints(pageIndex: pageIndex, objectIndex: index) { points[index] = p }
                }
                guard self.selection?.objectIndices == indices else { return }
                self.selectionPoints = points
                self.inspectOverlay?.needsDisplay = true
            }
        }

        /// Straight rules of the selected shape: lines shared by ≥ 2 points.
        /// Returns (vertical?, position, from, to) in page space.
        func selectionRules() -> [(vertical: Bool, position: Double, from: Double, to: Double)] {
            var rules: [(Bool, Double, Double, Double)] = []
            let all = selectionPoints.values.flatMap { $0 }.filter { !$0.isControl }
            guard all.count >= 2 else { return [] }
            for vertical in [true, false] {
                let groups = Dictionary(grouping: all, by: { Int((((vertical ? $0.x : $0.y)) * 2).rounded()) })
                for (_, pts) in groups where pts.count >= 2 {
                    let pos = pts.map { vertical ? $0.x : $0.y }.reduce(0, +) / Double(pts.count)
                    let other = pts.map { vertical ? $0.y : $0.x }
                    guard let lo = other.min(), let hi = other.max(), hi - lo > 4 else { continue }
                    rules.append((vertical, pos, lo, hi))
                }
            }
            return rules.map { (vertical: $0.0, position: $0.1, from: $0.2, to: $0.3) }
        }

        /// The rule within 4 px of a document point, if any.
        private func rule(atDocumentPoint p: CGPoint) -> (vertical: Bool, position: Double, from: Double, to: Double, pageIndex: Int)? {
            guard let sel = selection, sel.kind == .shape, sel.members.isEmpty, let layout = pageLayout().first(where: { $0.index == sel.pageIndex }) else { return nil }
            let page = pagePoint(fromDocumentPoint: p, layout: layout)
            let tolerance = 4 / Double(currentZoom)
            var best: (vertical: Bool, position: Double, from: Double, to: Double, pageIndex: Int)?
            var bestDistance = Double.infinity
            for r in selectionRules() {
                let along = r.vertical ? page.y : page.x, across = r.vertical ? page.x : page.y
                guard along >= r.from - tolerance, along <= r.to + tolerance else { continue }
                let d = abs(across - r.position)
                if d <= tolerance, d < bestDistance { bestDistance = d; best = (r.vertical, r.position, r.from, r.to, sel.pageIndex) }
            }
            return best
        }

        /// The vertex handle within 5 px of a document point (point editing only).
        private func vertex(atDocumentPoint p: CGPoint) -> (objectIndex: Int, index: Int)? {
            guard pointEditing, let sel = selection, let layout = pageLayout().first(where: { $0.index == sel.pageIndex }) else { return nil }
            let zoom = currentZoom
            for (objectIndex, points) in selectionPoints {
                for pt in points {
                    let d = documentPoint(fromPage: (pt.x, pt.y), layout: layout, zoom: zoom)
                    if hypot(d.x - p.x, d.y - p.y) <= 5 { return (objectIndex, pt.index) }
                }
            }
            return nil
        }

        /// The straight edge (between consecutive anchors of one object) within 5 px.
        private func nearestEdge(toDocumentPoint p: CGPoint, layout: (index: Int, frame: CGRect, pageHeight: Double)) -> (objectIndex: Int, afterPoint: Int)? {
            let zoom = currentZoom
            var best: (Int, Int)?
            var bestDistance = 5.0
            for (objectIndex, points) in selectionPoints {
                let anchors = points.filter { !$0.isControl }
                guard anchors.count >= 2 else { continue }
                for (a, b) in zip(anchors, anchors.dropFirst() + [anchors[0]]) {
                    let da = documentPoint(fromPage: (a.x, a.y), layout: layout, zoom: zoom), db = documentPoint(fromPage: (b.x, b.y), layout: layout, zoom: zoom)
                    let vx = db.x - da.x, vy = db.y - da.y
                    let len2 = max(vx * vx + vy * vy, 0.0001)
                    let t = max(0, min(1, ((p.x - da.x) * vx + (p.y - da.y) * vy) / len2))
                    let d = hypot(da.x + t * vx - p.x, da.y + t * vy - p.y)
                    if d < bestDistance { bestDistance = d; best = (objectIndex, a.index) }
                }
            }
            return best.map { (objectIndex: $0.0, afterPoint: $0.1) }
        }

        /// Removes the picked vertex (Delete in point editing).
        func deleteSelectedVertex() -> Bool {
            guard pointEditing, let v = selectedVertex, let sel = selection else { return false }
            selectedVertex = nil
            pendingReselect = (sel.pageIndex, sel.bounds, lastRevision)
            let keep = pointEditing
            onArrange?(PDFDocumentSession.ArrangeRequest(pageIndex: sel.pageIndex, target: .pathEdit(objectIndex: v.objectIndex, edit: .remove(point: v.index))))
            pointEditing = keep
            return true
        }

        func pagePoint(fromDocumentPoint p: CGPoint, layout: (index: Int, frame: CGRect, pageHeight: Double)) -> (x: Double, y: Double) {
            let zoom = currentZoom
            return (Double((p.x - layout.frame.minX) / zoom), layout.pageHeight - Double((p.y - layout.frame.minY) / zoom))
        }

        func documentPoint(fromPage p: (x: Double, y: Double), layout: (index: Int, frame: CGRect, pageHeight: Double), zoom: CGFloat) -> CGPoint {
            CGPoint(x: layout.frame.minX + CGFloat(p.x) * zoom, y: layout.frame.minY + CGFloat(layout.pageHeight - p.y) * zoom)
        }

        /// Double-click on a selected shape toggles vertex editing.
        func arrangeDoubleClick(atDocumentPoint p: CGPoint) {
            guard let sel = selection, sel.kind == .shape, sel.members.isEmpty, let rect = selectionDocumentRect(), rect.insetBy(dx: -4, dy: -4).contains(p) else { return }
            pointEditing.toggle()
            selectedVertex = nil
            inspectOverlay?.needsDisplay = true
        }

        /// The smallest selectable object under a document point.
        func arrangeTarget(atDocumentPoint p: CGPoint) -> ArrangeSelection? {
            let zoom = currentZoom
            for layout in pageLayout() where layout.frame.insetBy(dx: -4, dy: -4).contains(p) {
                guard let model = models[layout.index] else { continue }
                var best: (ArrangeSelection, Double)?
                func consider(_ sel: ArrangeSelection, slop: CGFloat) {
                    let rect = documentRect(for: sel.bounds, layout: layout, zoom: zoom)
                    guard rect.insetBy(dx: -slop, dy: -slop).contains(p) else { return }
                    let area = Double(max(rect.width, 1) * max(rect.height, 1))
                    if best == nil || area < best!.1 { best = (sel, area) }
                }
                for image in model.images where image.objectIndex >= 0 {
                    consider(ArrangeSelection(pageIndex: layout.index, kind: .image, objectIndices: [image.objectIndex], bounds: image.bounds), slop: 2)
                }
                for form in model.forms {
                    consider(ArrangeSelection(pageIndex: layout.index, kind: .form, objectIndices: [form.objectIndex], bounds: form.bounds), slop: 2)
                }
                for shape in model.shapes {
                    for part in shape.parts {
                        consider(ArrangeSelection(pageIndex: layout.index, kind: .shape, objectIndices: [part.objectIndex], bounds: part.bounds,
                                                  fillColor: part.fillColor, strokeColor: part.strokeColor,
                                                  lineWidth: part.hasStroke ? part.lineWidth : nil), slop: 3)
                    }
                }
                for unit in model.units where !unit.objectIndices.isEmpty {
                    consider(ArrangeSelection(pageIndex: layout.index, kind: .text, objectIndices: unit.objectIndices, bounds: unit.bounds, unit: unit), slop: 1)
                }
                return best?.0
            }
            return nil
        }

        /// Everything grouped with a shape part (a table's rules, a figure).
        private func groupSelection(for sel: ArrangeSelection) -> ArrangeSelection {
            guard sel.kind == .shape, let model = models[sel.pageIndex], let first = sel.objectIndices.first,
                  let group = model.shapes.first(where: { $0.objectIndices.contains(first) }) else { return sel }
            let part = group.parts.first
            return ArrangeSelection(pageIndex: sel.pageIndex, kind: .shape, objectIndices: group.objectIndices, bounds: group.bounds,
                                    fillColor: part?.fillColor, strokeColor: part?.strokeColor,
                                    lineWidth: (part?.hasStroke ?? false) ? part?.lineWidth : nil)
        }

        /// Text scales uniformly (glyphs can't stretch), so any selection with text does.
        private var selectionNeedsUniformScale: Bool { selection?.all.contains { $0.kind == .text } ?? false }

        func selectionDocumentRect() -> CGRect? {
            guard let sel = selection, let layout = pageLayout().first(where: { $0.index == sel.pageIndex }) else { return nil }
            return documentRect(for: sel.bounds, layout: layout, zoom: currentZoom)
        }

        /// Handle squares: 0 TL, 1 TR, 2 BR, 3 BL, 4 T, 5 R, 6 B, 7 L (document coords, y down).
        static func handleRects(for r: CGRect) -> [CGRect] {
            let h: CGFloat = 7
            let points = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY),
                          CGPoint(x: r.midX, y: r.minY), CGPoint(x: r.maxX, y: r.midY), CGPoint(x: r.midX, y: r.maxY), CGPoint(x: r.minX, y: r.midY)]
            return points.map { CGRect(x: $0.x - h / 2, y: $0.y - h / 2, width: h, height: h) }
        }

        private func arrangeHover(_ p: CGPoint) {
            if insertTool != nil {
                NSCursor.crosshair.set()
                documentView?.toolTip = String(localized: "Click to place, or drag to size")
                return
            }
            if vertex(atDocumentPoint: p) != nil {
                NSCursor.crosshair.set()
                if hoverRule != nil { hoverRule = nil; inspectOverlay?.needsDisplay = true }
                return
            }
            let ruleHit = rule(atDocumentPoint: p)
            if ruleHit?.position != hoverRule?.position || ruleHit?.vertical != hoverRule?.vertical {
                hoverRule = ruleHit
                inspectOverlay?.needsDisplay = true
            }
            if let ruleHit {
                (ruleHit.vertical ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).set()
                documentView?.toolTip = ruleHit.vertical ? String(localized: "Drag to resize the column") : String(localized: "Drag to resize the row")
                return
            }
            if let rect = selectionDocumentRect() {
                if let h = Self.handleRects(for: rect).firstIndex(where: { $0.insetBy(dx: -3, dy: -3).contains(p) }) {
                    ([4, 6].contains(h) ? NSCursor.resizeUpDown : ([5, 7].contains(h) ? NSCursor.resizeLeftRight : NSCursor.crosshair)).set()
                    if arrangeHoverRect != nil { arrangeHoverRect = nil; inspectOverlay?.needsDisplay = true }
                    return
                }
                if rect.insetBy(dx: -2, dy: -2).contains(p) {
                    NSCursor.openHand.set()
                    if arrangeHoverRect != nil { arrangeHoverRect = nil; inspectOverlay?.needsDisplay = true }
                    return
                }
            }
            let target = arrangeTarget(atDocumentPoint: p)
            let rect = target.flatMap { t in pageLayout().first { $0.index == t.pageIndex }.map { documentRect(for: t.bounds, layout: $0, zoom: currentZoom) } }
            if rect != arrangeHoverRect { arrangeHoverRect = rect; inspectOverlay?.needsDisplay = true }
            documentView?.toolTip = target?.title
            (target != nil ? NSCursor.pointingHand : NSCursor.arrow).set()
        }

        /// Gesture tracing. Debug builds only: a shipping app should not write a
        /// log line per mouse event, and nothing here belongs in a user's log.
        private static let arrangeLog: Logger = {
            #if DEBUG
            return Logger(subsystem: "com.example.pdfeditor", category: "Arrange")
            #else
            return Logger(.disabled)
            #endif
        }()

        func arrangeMouseDown(atDocumentPoint p: CGPoint, modifiers: NSEvent.ModifierFlags) {
            if insertTool != nil {
                insertDrag = (p, p)
                setSelection(nil)
                return
            }
            if let v = vertex(atDocumentPoint: p), let rect = selectionDocumentRect() {
                selectedVertex = v
                arrangeDrag = ArrangeDrag(mode: .point(objectIndex: v.objectIndex, index: v.index), start: p, original: rect, current: rect, uniform: false)
                inspectOverlay?.needsDisplay = true
                return
            }
            if pointEditing, modifiers.contains(.option), let sel = selection, let layout = pageLayout().first(where: { $0.index == sel.pageIndex }),
               let edge = nearestEdge(toDocumentPoint: p, layout: layout) {
                // ⌥-click on an edge adds a vertex there.
                let page = pagePoint(fromDocumentPoint: p, layout: layout)
                pendingReselect = (sel.pageIndex, sel.bounds, lastRevision)
                let keep = pointEditing
                onArrange?(PDFDocumentSession.ArrangeRequest(pageIndex: sel.pageIndex, target: .pathEdit(objectIndex: edge.objectIndex, edit: .insert(afterPoint: edge.afterPoint, x: page.x, y: page.y))))
                pointEditing = keep
                return
            }
            if pointEditing { selectedVertex = nil; inspectOverlay?.needsDisplay = true }
            if modifiers.contains(.shift), !modifiers.contains(.option), let t = arrangeTarget(atDocumentPoint: p) {
                // ⇧-click adds to / removes from the selection, even inside its box.
                setSelection(selection.map { $0.toggling(t) ?? nil } ?? t)
                return
            }
            if let r = rule(atDocumentPoint: p), let rect = selectionDocumentRect() {
                arrangeDrag = ArrangeDrag(mode: .rule(vertical: r.vertical, position: r.position), start: p, original: rect, current: rect, uniform: false)
                return
            }
            defer { Self.arrangeLog.debug("mouseDown at \(p.x, privacy: .public),\(p.y, privacy: .public) selection=\(self.selection?.title ?? "none", privacy: .public) drag=\(self.arrangeDrag != nil, privacy: .public)") }
            if let rect = selectionDocumentRect() {
                if let h = Self.handleRects(for: rect).firstIndex(where: { $0.insetBy(dx: -3, dy: -3).contains(p) }) {
                    arrangeDrag = ArrangeDrag(mode: .resize(handle: h), start: p, original: rect, current: rect,
                                              uniform: modifiers.contains(.shift) || selectionNeedsUniformScale)
                    return
                }
                if rect.insetBy(dx: -2, dy: -2).contains(p) {
                    arrangeDrag = ArrangeDrag(mode: .move, start: p, original: rect, current: rect, uniform: false)
                    NSCursor.closedHand.set()
                    return
                }
            }
            var target = arrangeTarget(atDocumentPoint: p)
            if modifiers.contains(.option), let t = target { target = groupSelection(for: t) }
            if target == nil {
                setSelection(nil)
                arrangeDrag = ArrangeDrag(mode: .marquee, start: p, original: CGRect(origin: p, size: .zero), current: CGRect(origin: p, size: .zero), uniform: false)
                return
            }
            setSelection(target)
            if target != nil, let rect = selectionDocumentRect() {
                arrangeDrag = ArrangeDrag(mode: .move, start: p, original: rect, current: rect, uniform: false)
            }
        }

        /// The current drag offset in document points (for overlay previews).
        private(set) var currentDragDelta = CGPoint.zero
        /// Guides the drag is currently snapped to, in document coordinates:
        /// (vertical?, position, from, to).
        private(set) var activeGuides: [(vertical: Bool, position: CGFloat, from: CGFloat, to: CGFloat)] = []

        /// Edges and centres of everything else on the page, plus the page's own
        /// edges and centre, as lines a drag can snap to.
        private func snapLines(forPage index: Int, excluding: Set<Int>) -> (x: [CGFloat], y: [CGFloat], frame: CGRect) {
            guard let layout = pageLayout().first(where: { $0.index == index }) else { return ([], [], .zero) }
            let zoom = currentZoom
            var xs: [CGFloat] = [layout.frame.minX, layout.frame.midX, layout.frame.maxX]
            var ys: [CGFloat] = [layout.frame.minY, layout.frame.midY, layout.frame.maxY]
            for item in selectableItems(onPage: index) where !excluding.contains(item.objectIndices.first ?? -1) {
                let r = documentRect(for: item.bounds, layout: layout, zoom: zoom)
                xs += [r.minX, r.midX, r.maxX]
                ys += [r.minY, r.midY, r.maxY]
            }
            _ = zoom
            return (xs, ys, layout.frame)
        }

        /// Moves `rect` by up to `tolerance` so an edge or its centre lines up
        /// with something else on the page. Returns the snapped rect and guides.
        private func snapped(_ rect: CGRect, pageIndex: Int, excluding: Set<Int>)
            -> (rect: CGRect, guides: [(vertical: Bool, position: CGFloat, from: CGFloat, to: CGFloat)]) {
            let tolerance: CGFloat = 6
            let lines = snapLines(forPage: pageIndex, excluding: excluding)
            var result = rect
            var guides: [(vertical: Bool, position: CGFloat, from: CGFloat, to: CGFloat)] = []

            var bestX: (delta: CGFloat, line: CGFloat)?
            for candidate in [rect.minX, rect.midX, rect.maxX] {
                for line in lines.x {
                    let delta = line - candidate
                    if abs(delta) <= tolerance, abs(delta) < abs(bestX?.delta ?? .greatestFiniteMagnitude) { bestX = (delta, line) }
                }
            }
            if let bestX {
                result.origin.x += bestX.delta
                guides.append((true, bestX.line, min(result.minY, lines.frame.minY), max(result.maxY, lines.frame.maxY)))
            }
            var bestY: (delta: CGFloat, line: CGFloat)?
            for candidate in [rect.minY, rect.midY, rect.maxY] {
                for line in lines.y {
                    let delta = line - candidate
                    if abs(delta) <= tolerance, abs(delta) < abs(bestY?.delta ?? .greatestFiniteMagnitude) { bestY = (delta, line) }
                }
            }
            if let bestY {
                result.origin.y += bestY.delta
                guides.append((false, bestY.line, min(result.minX, lines.frame.minX), max(result.maxX, lines.frame.maxX)))
            }
            return (result, guides)
        }

        func arrangeMouseDragged(to p: CGPoint, modifiers: NSEvent.ModifierFlags) {
            if insertDrag != nil {
                insertDrag?.current = p
                inspectOverlay?.needsDisplay = true
                return
            }
            guard var drag = arrangeDrag else { return }
            currentDragDelta = CGPoint(x: p.x - drag.start.x, y: p.y - drag.start.y)
            drag.uniform = modifiers.contains(.shift) || selectionNeedsUniformScale
            drag.current = Self.dragRect(drag, to: p)
            // Snap a move to the other objects and the page, unless ⌘ is held.
            if case .move = drag.mode, let sel = selection, !modifiers.contains(.command) {
                let excluded = Set(sel.all.compactMap { $0.objectIndices.first })
                let snap = snapped(drag.current, pageIndex: sel.pageIndex, excluding: excluded)
                drag.current = snap.rect
                activeGuides = snap.guides
            } else {
                activeGuides = []
            }
            arrangeDrag = drag
            if case .move = drag.mode { NSCursor.closedHand.set() }
            inspectOverlay?.needsDisplay = true
        }

        static func dragRect(_ d: ArrangeDrag, to p: CGPoint) -> CGRect {
            let dx = p.x - d.start.x, dy = p.y - d.start.y
            let o = d.original
            switch d.mode {
            case .rule, .point:
                return o
            case .marquee:
                return CGRect(x: min(d.start.x, p.x), y: min(d.start.y, p.y), width: abs(p.x - d.start.x), height: abs(p.y - d.start.y))
            case .move:
                return o.offsetBy(dx: dx, dy: dy)
            case .resize(let h):
                // Anchor: the opposite corner / edge stays put.
                let anchor: CGPoint = [CGPoint(x: o.maxX, y: o.maxY), CGPoint(x: o.minX, y: o.maxY), CGPoint(x: o.minX, y: o.minY), CGPoint(x: o.maxX, y: o.minY),
                                       CGPoint(x: o.midX, y: o.maxY), CGPoint(x: o.minX, y: o.midY), CGPoint(x: o.midX, y: o.minY), CGPoint(x: o.maxX, y: o.midY)][h]
                let movesX = ![4, 6].contains(h), movesY = ![5, 7].contains(h)
                let signX: CGFloat = [1, 3, 7].contains(h) ? -1 : 1   // dragging left edge: positive dx shrinks
                let signY: CGFloat = [0, 1, 4].contains(h) ? -1 : 1   // dragging top edge: positive dy shrinks
                var sx = movesX ? max(0.02, (o.width + signX * dx) / max(o.width, 0.01)) : 1
                var sy = movesY ? max(0.02, (o.height + signY * dy) / max(o.height, 0.01)) : 1
                if d.uniform {
                    let s = movesX && movesY ? max(sx, sy) : (movesX ? sx : sy)
                    sx = s; sy = s
                }
                return CGRect(x: anchor.x + (o.minX - anchor.x) * sx, y: anchor.y + (o.minY - anchor.y) * sy,
                              width: o.width * sx, height: o.height * sy)
            }
        }

        func arrangeMouseUp(at p: CGPoint, modifiers: NSEvent.ModifierFlags) {
            defer { activeGuides = [] }
            if let ins = insertDrag, let tool = insertTool {
                insertDrag = nil
                inspectOverlay?.needsDisplay = true
                placeInsert(tool, from: ins.start, to: p)
                return
            }
            Self.arrangeLog.debug("mouseUp drag=\(self.arrangeDrag != nil, privacy: .public)")
            guard let drag = arrangeDrag else { return }
            arrangeDrag = nil
            inspectOverlay?.needsDisplay = true
            NSCursor.openHand.set()
            guard let sel = selection, let layout = pageLayout().first(where: { $0.index == sel.pageIndex }) else { return }
            switch drag.mode {
            case .marquee:
                let rect = drag.current
                guard rect.width > 3 || rect.height > 3, let layout = pageLayout().first(where: { $0.frame.intersects(rect) }),
                      let model = models[layout.index] else { return }
                let zoom = currentZoom
                func inside(_ b: EdgeRect) -> Bool { rect.contains(documentRect(for: b, layout: layout, zoom: zoom)) }
                var items: [ArrangeSelection] = []
                for image in model.images where image.objectIndex >= 0 && inside(image.bounds) {
                    items.append(ArrangeSelection(pageIndex: layout.index, kind: .image, objectIndices: [image.objectIndex], bounds: image.bounds))
                }
                for form in model.forms where inside(form.bounds) {
                    items.append(ArrangeSelection(pageIndex: layout.index, kind: .form, objectIndices: [form.objectIndex], bounds: form.bounds))
                }
                for shape in model.shapes {
                    for part in shape.parts where inside(part.bounds) {
                        items.append(ArrangeSelection(pageIndex: layout.index, kind: .shape, objectIndices: [part.objectIndex], bounds: part.bounds,
                                                      fillColor: part.fillColor, strokeColor: part.strokeColor, lineWidth: part.hasStroke ? part.lineWidth : nil))
                    }
                }
                for unit in model.units where !unit.objectIndices.isEmpty && inside(unit.bounds) {
                    items.append(ArrangeSelection(pageIndex: layout.index, kind: .text, objectIndices: unit.objectIndices, bounds: unit.bounds, unit: unit))
                }
                setSelection(ArrangeSelection.group(items))
                return
            case .rule(let vertical, let position):
                let zoom = Double(currentZoom)
                let delta = vertical ? Double(p.x - drag.start.x) / zoom : -Double(p.y - drag.start.y) / zoom
                guard abs(delta) > 0.25 else { return }
                pendingReselect = (sel.pageIndex, sel.bounds, lastRevision)
                onArrange?(PDFDocumentSession.ArrangeRequest(pageIndex: sel.pageIndex,
                                                             target: .rule(objectIndices: sel.objectIndices, vertical: vertical, at: position, delta: delta)))
                return
            case .point(let objectIndex, let index):
                let target = pagePoint(fromDocumentPoint: p, layout: layout)
                guard let original = selectionPoints[objectIndex]?.first(where: { $0.index == index }),
                      hypot(original.x - target.x, original.y - target.y) > 0.25 else { return }
                pendingReselect = (sel.pageIndex, sel.bounds, lastRevision)
                let keepEditing = pointEditing
                onArrange?(PDFDocumentSession.ArrangeRequest(pageIndex: sel.pageIndex, target: .points(objectIndex: objectIndex, moves: [index: (target.x, target.y)])))
                pointEditing = keepEditing
                return
            default:
                break
            }
            let o = drag.original, n = drag.current
            let changed = abs(n.minX - o.minX) > 0.5 || abs(n.minY - o.minY) > 0.5 || abs(n.width - o.width) > 0.5 || abs(n.height - o.height) > 0.5
            Self.arrangeLog.debug("mouseUp changed=\(changed, privacy: .public) from \(String(describing: o), privacy: .public) to \(String(describing: n), privacy: .public)")
            guard changed else { return }
            let oldPage = pageRect(fromDocumentRect: o, layout: layout), newPage = pageRect(fromDocumentRect: n, layout: layout)
            var sx = (newPage.maxX - newPage.minX) / max(oldPage.maxX - oldPage.minX, 0.001)
            var sy = (newPage.maxY - newPage.minY) / max(oldPage.maxY - oldPage.minY, 0.001)
            if selectionNeedsUniformScale { let u = (sx + sy) / 2; sx = u; sy = u }
            let transform = Matrix(a: sx, b: 0, c: 0, d: sy, e: newPage.minX - oldPage.minX * sx, f: newPage.minY - oldPage.minY * sy)
            apply(transform: transform, to: sel, newBounds: newPage)
        }

        private static func target(for item: ArrangeSelection) -> PDFDocumentSession.ArrangeRequest.Target {
            item.kind == .text && item.unit != nil ? .unit(item.unit!) : .objects(item.objectIndices)
        }

        private static func moved(_ b: EdgeRect, by t: Matrix) -> EdgeRect {
            let corners = [(b.minX, b.minY), (b.maxX, b.minY), (b.minX, b.maxY), (b.maxX, b.maxY)].map { t.apply(x: $0.0, y: $0.1) }
            return EdgeRect(minX: corners.map(\.x).min()!, minY: corners.map(\.y).min()!, maxX: corners.map(\.x).max()!, maxY: corners.map(\.y).max()!)
        }

        private func apply(transform: Matrix, to sel: ArrangeSelection, newBounds: EdgeRect) {
            let target: PDFDocumentSession.ArrangeRequest.Target = sel.members.isEmpty
                ? Self.target(for: sel) : .group(sel.all.map { Self.target(for: $0) })
            // Move every member's box so the selection can be found again after the reload.
            var updated = sel
            updated.bounds = newBounds
            updated.members = sel.members.map { var m = $0; m.bounds = Self.moved($0.bounds, by: transform); return m }
            pendingReselect = (sel.pageIndex, sel.members.isEmpty ? newBounds : Self.moved(sel.all[0].bounds, by: transform), lastRevision)
            setSelection(updated)
            onArrange?(PDFDocumentSession.ArrangeRequest(pageIndex: sel.pageIndex, target: target, transform: transform))
        }

        /// Turns a click or drag into an insert request on the page under it.
        private func placeInsert(_ tool: ViewerState.InsertTool, from a: CGPoint, to b: CGPoint) {
            guard let layout = pageLayout().first(where: { $0.frame.insetBy(dx: -4, dy: -4).contains(a) }) else { return }
            if let model = models[layout.index], model.rotation != 0, tool == .text {
                documentView?.toolTip = String(localized: "Text can’t be inserted on a rotated page yet; shapes and images can.")
                NSSound.beep()
                return
            }
            let pa = pagePoint(fromDocumentPoint: a, layout: layout), pb = pagePoint(fromDocumentPoint: b, layout: layout)
            let dragged = hypot(b.x - a.x, b.y - a.y) > 3
            var rect = PDFiumDocument.PageRect(minX: min(pa.x, pb.x), minY: min(pa.y, pb.y), maxX: max(pa.x, pb.x), maxY: max(pa.y, pb.y))
            let kind: PDFDocumentSession.InsertRequest.Kind
            switch tool {
            case .text:
                kind = .text("Text", x: pa.x, baseline: pa.y, size: 12, family: "Helvetica")
                rect = PDFiumDocument.PageRect(minX: pa.x, minY: pa.y - 3, maxX: pa.x + 24, maxY: pa.y + 9)
            case .rectangle:
                if !dragged { rect = PDFiumDocument.PageRect(minX: pa.x, minY: pa.y - 60, maxX: pa.x + 100, maxY: pa.y) }
                kind = .rectangle(rect)
            case .line:
                if dragged { kind = .line(x0: pa.x, y0: pa.y, x1: pb.x, y1: pb.y) } else { kind = .line(x0: pa.x, y0: pa.y, x1: pa.x + 100, y1: pa.y) }
            case .image(let data):
                if !dragged {
                    // Natural size at 72 dpi, capped to 200 pt wide.
                    var w = 200.0, h = 150.0
                    if let src = CGImageSourceCreateWithData(data as CFData, nil),
                       let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                       let pw = props[kCGImagePropertyPixelWidth] as? Double, let ph = props[kCGImagePropertyPixelHeight] as? Double, pw > 0 {
                        w = min(200, pw); h = w * ph / pw
                    }
                    rect = PDFiumDocument.PageRect(minX: pa.x, minY: pa.y - h, maxX: pa.x + w, maxY: pa.y)
                }
                kind = .image(data, rect: rect)
            }
            insertTool = nil
            viewer.insertTool = nil
            pendingReselect = (layout.index, EdgeRect(minX: rect.minX, minY: rect.minY, maxX: rect.maxX, maxY: rect.maxY), lastRevision)
            selection = ArrangeSelection(pageIndex: layout.index, kind: tool == .text ? .text : (tool == .rectangle || tool == .line ? .shape : .image),
                                         objectIndices: [], bounds: EdgeRect(minX: rect.minX, minY: rect.minY, maxX: rect.maxX, maxY: rect.maxY))
            onInsert?(PDFDocumentSession.InsertRequest(pageIndex: layout.index, kind: kind))
        }

        /// Arrow keys move the selection by 1 pt (⇧: 10 pt).
        func nudgeSelection(dx: Double, dy: Double) {
            guard let sel = selection else { return }
            let b = sel.bounds
            apply(transform: Matrix(a: 1, b: 0, c: 0, d: 1, e: dx, f: dy), to: sel,
                  newBounds: EdgeRect(minX: b.minX + dx, minY: b.minY + dy, maxX: b.maxX + dx, maxY: b.maxY + dy))
        }

        func deleteSelection() {
            guard let sel = selection else { return }
            let target: PDFDocumentSession.ArrangeRequest.Target = sel.members.isEmpty
                ? Self.target(for: sel) : .group(sel.all.map { Self.target(for: $0) })
            setSelection(nil)
            onArrange?(PDFDocumentSession.ArrangeRequest(pageIndex: sel.pageIndex, target: target, delete: true))
        }

        func clearSelection() { setSelection(nil) }

        /// Paint the selection last (front) or first (back).
        func changeZOrder(toFront: Bool) {
            guard let sel = selection else { return }
            let indices = sel.all.filter { $0.kind != .text }.flatMap(\.objectIndices)
            guard !indices.isEmpty else { return }
            pendingReselect = (sel.pageIndex, sel.bounds, lastRevision)
            onArrange?(PDFDocumentSession.ArrangeRequest(pageIndex: sel.pageIndex, target: .zOrder(indices, toFront: toFront)))
        }

        /// ⌘D: copies of the selection, offset by 20 pt right and down (far enough
        /// that a copied text line isn't read as a second line of the original),
        /// which become the selection.
        func duplicateSelection() {
            Self.arrangeLog.debug("duplicateSelection selection=\(self.selection?.title ?? "none", privacy: .public)")
            guard let sel = selection else { return }
            let offset = Matrix(a: 1, b: 0, c: 0, d: 1, e: 20, f: -20)
            var copy = sel
            copy.bounds = Self.moved(sel.bounds, by: offset)
            copy.members = sel.members.map { var m = $0; m.bounds = Self.moved($0.bounds, by: offset); return m }
            copy.objectIndices = []; copy.unit = nil
            copy.members = copy.members.map { var m = $0; m.objectIndices = []; m.unit = nil; return m }
            pendingReselect = (sel.pageIndex, Self.moved(sel.all[0].bounds, by: offset), lastRevision)
            setSelection(copy)
            onArrange?(PDFDocumentSession.ArrangeRequest(pageIndex: sel.pageIndex, target: .duplicate(sel.all.map { Self.target(for: $0) }, dx: 20, dy: -20)))
        }

        func cancelInsertTool() {
            insertTool = nil
            insertDrag = nil
            if viewer.insertTool != nil { viewer.insertTool = nil }
            inspectOverlay?.needsDisplay = true
        }

        /// After the page reloads, point the selection at the object again (its
        /// indices may have changed, and a text block is now a new unit).
        private func reselectAfterReload() {
            guard let pending = pendingReselect, var sel = selection, sel.pageIndex == pending.pageIndex,
                  let model = models[pending.pageIndex] else { return }
            // Only against the reloaded page: a refresh already in flight still holds the old models.
            guard lastRevision != pending.revision else { return }
            pendingReselect = nil
            Self.arrangeLog.debug("reselect \(sel.title, privacy: .public) near \(String(describing: pending.bounds), privacy: .public)")
            if !sel.members.isEmpty {
                // Groups: find each member again by its (already moved) box.
                func resolve(_ item: ArrangeSelection) -> ArrangeSelection? {
                    func near(_ a: EdgeRect, _ b: EdgeRect) -> Bool {
                        abs(a.minX - b.minX) < 1.5 && abs(a.minY - b.minY) < 1.5 && abs(a.maxX - b.maxX) < 1.5 && abs(a.maxY - b.maxY) < 1.5
                    }
                    switch item.kind {
                    case .image: return model.images.last { near($0.bounds, item.bounds) }.map { ArrangeSelection(pageIndex: item.pageIndex, kind: .image, objectIndices: [$0.objectIndex], bounds: $0.bounds) }
                    case .form: return model.forms.first { near($0.bounds, item.bounds) }.map { ArrangeSelection(pageIndex: item.pageIndex, kind: .form, objectIndices: [$0.objectIndex], bounds: $0.bounds) }
                    case .shape: return model.shapes.flatMap(\.parts).first { near($0.bounds, item.bounds) }.map {
                        ArrangeSelection(pageIndex: item.pageIndex, kind: .shape, objectIndices: [$0.objectIndex], bounds: $0.bounds, fillColor: $0.fillColor, strokeColor: $0.strokeColor, lineWidth: $0.hasStroke ? $0.lineWidth : nil) }
                    case .text:
                        let cx = (item.bounds.minX + item.bounds.maxX) / 2, cy = (item.bounds.minY + item.bounds.maxY) / 2
                        return model.units.first { $0.bounds.minX - 2 <= cx && cx <= $0.bounds.maxX + 2 && $0.bounds.minY - 2 <= cy && cy <= $0.bounds.maxY + 2 }
                            .map { ArrangeSelection(pageIndex: item.pageIndex, kind: .text, objectIndices: $0.objectIndices, bounds: $0.bounds, unit: $0) }
                    }
                }
                setSelection(ArrangeSelection.group(sel.all.compactMap(resolve)))
                return
            }
            let target = pending.bounds
            func near(_ a: EdgeRect, _ b: EdgeRect) -> Bool {
                abs(a.minX - b.minX) < 1.5 && abs(a.minY - b.minY) < 1.5 && abs(a.maxX - b.maxX) < 1.5 && abs(a.maxY - b.maxY) < 1.5
            }
            switch sel.kind {
            case .text:
                let cx = (target.minX + target.maxX) / 2, cy = (target.minY + target.maxY) / 2
                if let unit = model.units.first(where: { $0.bounds.minX - 2 <= cx && cx <= $0.bounds.maxX + 2 && $0.bounds.minY - 2 <= cy && cy <= $0.bounds.maxY + 2 }) {
                    sel.unit = unit; sel.objectIndices = unit.objectIndices; sel.bounds = unit.bounds
                }
            case .image:
                if let image = model.images.first(where: { near($0.bounds, target) }) { sel.objectIndices = [image.objectIndex]; sel.bounds = image.bounds }
                else if sel.objectIndices.isEmpty, let image = model.images.max(by: { $0.objectIndex < $1.objectIndex }) { sel.objectIndices = [image.objectIndex]; sel.bounds = image.bounds }
            case .form:
                if let form = model.forms.first(where: { near($0.bounds, target) }) { sel.objectIndices = [form.objectIndex]; sel.bounds = form.bounds }
            case .shape:
                if sel.objectIndices.isEmpty, let part = model.shapes.flatMap(\.parts).max(by: { $0.objectIndex < $1.objectIndex }) {
                    // Freshly inserted: the newest path object.
                    sel.objectIndices = [part.objectIndex]; sel.bounds = part.bounds
                    sel.fillColor = part.fillColor; sel.strokeColor = part.strokeColor; sel.lineWidth = part.hasStroke ? part.lineWidth : nil
                } else if let part = model.shapes.flatMap(\.parts).first(where: { $0.objectIndex == sel.objectIndices.first }) , sel.objectIndices.count == 1 {
                    sel.bounds = part.bounds
                    sel.fillColor = part.fillColor; sel.strokeColor = part.strokeColor; sel.lineWidth = part.hasStroke ? part.lineWidth : nil
                } else if let group = model.shapes.first(where: { Set($0.objectIndices) == Set(sel.objectIndices) }) {
                    sel.bounds = group.bounds
                }
            }
            let wasEditingPoints = pointEditing
            selection = sel
            if viewer.selection != sel { viewer.selection = sel }
            if sel.kind == .shape { loadSelectionPoints(for: sel) }
            pointEditing = wasEditingPoints
            hoverRule = nil
            inspectOverlay?.needsDisplay = true
        }

        /// Document rect → page space (points, y up).
        func pageRect(fromDocumentRect r: CGRect, layout: (index: Int, frame: CGRect, pageHeight: Double)) -> EdgeRect {
            let zoom = currentZoom
            return EdgeRect(minX: Double((r.minX - layout.frame.minX) / zoom), minY: layout.pageHeight - Double((r.maxY - layout.frame.minY) / zoom),
                            maxX: Double((r.maxX - layout.frame.minX) / zoom), maxY: layout.pageHeight - Double((r.minY - layout.frame.minY) / zoom))
        }

        /// A snapshot of the selected object from the rendered page, for the drag ghost.
        func snapshot(ofDocumentRect r: CGRect, pageIndex: Int) -> CGImage? {
            guard pageIndex < pageViews.count, let image = pageViews[pageIndex].layer?.contents as! CGImage? else { return nil }
            let pv = pageViews[pageIndex]
            let scale = CGFloat(image.width) / max(pv.bounds.width, 1)
            let crop = CGRect(x: (r.minX - pv.frame.minX) * scale, y: (r.minY - pv.frame.minY) * scale, width: r.width * scale, height: r.height * scale)
            return image.cropping(to: crop.integral)
        }

        func updateHover(atDocumentPoint p: CGPoint) {
            if let editor {
                // While editing: I-beam in the text, arrow on the toolbar, pointing
                // hand over other text you could click to edit next.
                switch editor.region(at: p) {
                case .text: NSCursor.iBeam.set()
                case .toolbar: NSCursor.arrow.set()
                case .outside:
                    let editable = unit(atDocumentPoint: p).map { Self.isEditable($0.unit) } ?? false
                    (editable ? NSCursor.pointingHand : NSCursor.arrow).set()
                }
                return
            }
            if arrangeEnabled {
                arrangeHover(p)
                return
            }
            if inspectEnabled {
                let details = inspectedObject(atDocumentPoint: p)
                if details != viewer.inspectedDetails { viewer.inspectedDetails = details }
            } else if viewer.inspectedDetails != nil {
                viewer.inspectedDetails = nil
            }
            let hit = unit(atDocumentPoint: p)
            let editable = hit.map { Self.isEditable($0.unit) } ?? false
            let newRect = editable ? hit?.rect : nil
            // Not-editable units explain why on hover.
            documentView?.toolTip = (hit != nil && !editable) ? hit?.unit.notEditableReason : nil
            if newRect != hoverRect {
                hoverRect = newRect
                inspectOverlay?.needsDisplay = true
            }
            (newRect != nil ? NSCursor.pointingHand : NSCursor.arrow).set()
        }

        func clearHover() {
            if hoverRect != nil { hoverRect = nil; inspectOverlay?.needsDisplay = true }
            documentView?.toolTip = nil
            NSCursor.arrow.set()
        }

        /// Begins editing the unit at a click point, if it can be edited.
        func handleClick(atDocumentPoint p: CGPoint) {
            if arrangeEnabled { return } // Arrange mode has its own mouse handling
            if let editor {
                switch editor.region(at: p) {
                case .text, .toolbar:
                    return // the editor's own views handle these
                case .outside:
                    // Clicking elsewhere applies the current edit. If that changes
                    // the page, open the clicked unit once the page has reloaded.
                    if editor.commit() {
                        pendingClick = (p, Date(), lastRevision)
                        return
                    }
                }
            }
            guard self.editor == nil, let hit = unit(atDocumentPoint: p), Self.isEditable(hit.unit) else { return }
            beginEditing(pageIndex: hit.pageIndex, unit: hit.unit, clickPoint: p)
        }

        private func beginEditing(pageIndex: Int, unit: TextUnit, clickPoint: CGPoint?) {
            guard editor == nil, let documentView, let scrollView,
                  let layout = pageLayout().first(where: { $0.index == pageIndex }) else { return }
            hoverRect = nil
            documentView.toolTip = nil
            inspectOverlay?.needsDisplay = true
            let controller = InlineEditController(
                unit: unit, pageIndex: pageIndex, pageFrame: layout.frame, pageHeight: layout.pageHeight,
                zoom: currentZoom, backingScale: scrollView.window?.backingScaleFactor ?? 2,
                documentView: documentView, scrollView: scrollView, session: session)
            controller.onCommit = { [weak self] text, style in
                self?.finishEditing()
                self?.onEdit?(PDFDocumentSession.EditRequest(pageIndex: pageIndex, unit: unit, newText: text, style: style))
            }
            controller.onCancel = { [weak self] in
                self?.finishEditing()
                self?.documentView?.window?.makeFirstResponder(self?.documentView)
            }
            editor = controller
            viewer.isEditing = true
            Task { await controller.begin(clickPoint: clickPoint) }
        }

        private func finishEditing() {
            editor = nil
            if viewer.isEditing { viewer.isEditing = false }
        }

        /// Whether the unit being edited is a multi-line paragraph.
        var isEditingParagraph: Bool { (editor?.unit.lines.count ?? 0) > 1 }

        /// Applies the current edit (⌘Return, Edit › Apply Edit).
        func applyCurrentEdit() { editor?.commit() }

        /// Performs Edit › Duplicate / Delete Selection.
        func perform(_ command: ViewerState.ArrangeCommand) {
            viewer.pendingArrangeCommand = nil
            switch command {
            case .duplicate: duplicateSelection()
            case .delete: deleteSelection()
            case .bringToFront: changeZOrder(toFront: true)
            case .sendToBack: changeZOrder(toFront: false)
            }
        }

        /// Performs a menu command from Edit › Apply Edit / Cancel Edit.
        func perform(_ command: ViewerState.EditCommand) {
            viewer.pendingEditCommand = nil
            switch command {
            case .apply: editor?.commit()
            case .cancel: editor?.cancel()
            }
        }

        /// The I key toggles Inspect mode when not editing.
        func toggleInspect() {
            guard editor == nil else { return }
            viewer.showDetectedObjects.toggle()
        }

        func cancelEditing() { editor?.cancel() }

        private func effectiveZoom(for mode: ZoomMode, requested: CGFloat) -> CGFloat {
            switch mode {
            case .actualSize:
                return 1.0
            case .custom:
                return requested
            case .fitWidth:
                return fitWidthZoom()
            }
        }

        private func fitWidthZoom() -> CGFloat {
            guard let scrollView, !session.pageSizes.isEmpty else { return 1.0 }
            let maxPageWidth = session.pageSizes.map(\.width).max() ?? 1
            guard maxPageWidth > 0 else { return 1.0 }
            let available = scrollView.contentView.bounds.width - 2 * hMargin - scrollerAllowance
            // Viewport not laid out yet: keep the current zoom rather than
            // collapsing to the minimum.
            guard available > 10 else { return lastAppliedZoom > 0 ? lastAppliedZoom : 1.0 }
            let z = available / CGFloat(maxPageWidth)
            return max(ViewerState.minZoom, min(z, ViewerState.fitWidthCap))
        }

        /// Positions page views for the current zoom and sizes the document view.
        private func relayout() {
            guard let documentView, let scrollView else { return }
            let zoom = lastAppliedZoom > 0 ? lastAppliedZoom : fitWidthZoom()
            let sizes = session.pageSizes
            guard sizes.count == pageViews.count, !sizes.isEmpty else {
                documentView.frame = .zero
                return
            }

            let maxPageWidth = sizes.map(\.width).max() ?? 1
            let contentWidth = scrollView.contentView.bounds.width
            let docWidth = max(contentWidth, CGFloat(maxPageWidth) * zoom + 2 * hMargin)

            var y: CGFloat = pageGap
            for (index, size) in sizes.enumerated() {
                let w = CGFloat(size.width) * zoom
                let h = CGFloat(size.height) * zoom
                let x = (docWidth - w) / 2
                pageViews[index].frame = CGRect(x: x, y: y, width: w, height: h)
                y += h + pageGap
            }
            documentView.frame = CGRect(x: 0, y: 0, width: docWidth, height: y)

            // Keep the inspect overlay covering the document and in front.
            if let overlay = inspectOverlay {
                overlay.frame = documentView.bounds
                documentView.addSubview(overlay, positioned: .above, relativeTo: nil)
                overlay.needsDisplay = true
            }

            // Keep an open editor with its page: follow a moved page; if the zoom
            // changed, apply the edit rather than lose what was typed.
            if let editor, pageViews.indices.contains(editor.pageIndex) {
                if abs(editor.zoom - zoom) > 0.0001 {
                    editor.commit()
                } else {
                    editor.reposition(pageFrame: pageViews[editor.pageIndex].frame)
                }
            }

            // Zoom changed: existing renders are stale.
            invalidateRenders()
            renderVisiblePages()
            // Pages may only now have a size: make sure their models (hit-testing,
            // hover, accessibility) are loaded without waiting for a scroll.
            Task { await ensureModelsForVisiblePages() }
        }

        /// Renders pages intersecting the viewport (plus a small prefetch margin).
        func renderVisiblePages() {
            guard let scrollView else { return }
            let viewport = scrollView.contentView.bounds
            let visible = viewport.insetBy(dx: 0, dy: -400)
            let scale = scrollView.window?.backingScaleFactor ?? 2.0
            let generation = renderGeneration

            for (index, pv) in pageViews.enumerated() {
                guard pv.frame.intersects(visible) else { continue }
                let pixelWidth = Int((pv.frame.width * scale).rounded())
                let pixelHeight = Int((pv.frame.height * scale).rounded())
                guard pixelWidth > 0, pixelHeight > 0 else { continue }

                let isLarge = max(pixelWidth, pixelHeight) > Self.tileThreshold
                // Whole-page image: the page itself, or a low-res backdrop under tiles.
                let factor = isLarge ? Double(Self.backdropMax) / Double(max(pixelWidth, pixelHeight)) : 1
                let imageWidth = max(1, Int(Double(pixelWidth) * factor))
                let imageHeight = max(1, Int(Double(pixelHeight) * factor))
                if renderedPixelWidth[index] != imageWidth, !inFlight.contains(index) {
                    inFlight.insert(index)
                    Task { [weak self] in
                        guard let self else { return }
                        let image = await self.session.renderPage(
                            index: index, pixelWidth: imageWidth, pixelHeight: imageHeight, scale: scale)
                        self.inFlight.remove(index)
                        guard generation == self.renderGeneration, let image else { return }
                        pv.setImage(image)
                        self.renderedPixelWidth[index] = imageWidth
                        self.noteRendered(page: index, bytes: imageWidth * imageHeight * 4)
                    }
                }

                guard isLarge else { continue }
                // Sharp tiles for the part of the page in view.
                let inPage = viewport.intersection(pv.frame).offsetBy(dx: -pv.frame.minX, dy: -pv.frame.minY)
                guard !inPage.isNull, !inPage.isEmpty else { continue }
                let tile = Self.tileSize
                let x0 = max(0, Int(inPage.minX * scale) / tile), x1 = min((pixelWidth - 1) / tile, Int(inPage.maxX * scale) / tile)
                let y0 = max(0, Int(inPage.minY * scale) / tile), y1 = min((pixelHeight - 1) / tile, Int(inPage.maxY * scale) / tile)
                guard x0 <= x1, y0 <= y1 else { continue }
                var wanted = Set<String>()
                for ty in y0...y1 {
                    for tx in x0...x1 {
                        let key = "\(index)|\(pixelWidth)|\(tx)|\(ty)"
                        wanted.insert(key)
                        if pv.hasTile(key) || tilesInFlight.contains(key) { continue }
                        let rx = tx * tile, ry = ty * tile
                        let rw = min(tile, pixelWidth - rx), rh = min(tile, pixelHeight - ry)
                        tilesInFlight.insert(key)
                        Task { [weak self] in
                            guard let self else { return }
                            let image = await self.session.renderTile(
                                index: index, fullPixelWidth: pixelWidth, fullPixelHeight: pixelHeight,
                                region: (rx, ry, rw, rh), scale: scale)
                            self.tilesInFlight.remove(key)
                            guard generation == self.renderGeneration, let image else { return }
                            pv.setTile(key, image: image, frame: CGRect(
                                x: CGFloat(rx) / scale, y: CGFloat(ry) / scale,
                                width: CGFloat(rw) / scale, height: CGFloat(rh) / scale))
                        }
                    }
                }
                // Keep only tiles in view so deep zoom stays within the memory budget.
                pv.keepTiles(wanted)
            }
        }

        /// The viewport changed size — recompute fit-width and re-render.
        @objc func viewportResized() {
            if viewer.zoomMode == .fitWidth {
                let z = fitWidthZoom()
                if abs(z - lastAppliedZoom) > 0.0001 {
                    lastAppliedZoom = z
                }
            }
            relayout()
        }

        @objc func viewportChanged() {
            renderVisiblePages()
            updateCurrentPage()
            Task { await ensureModelsForVisiblePages() }
            if viewer.zoomMode == .fitWidth {
                let z = fitWidthZoom()
                if abs(z - lastAppliedZoom) > 0.0001 {
                    lastAppliedZoom = z
                    relayout()
                }
            }
        }

        private func updateCurrentPage() {
            guard let scrollView, !pageViews.isEmpty else { return }
            let midY = scrollView.contentView.bounds.midY
            var best = 0
            var bestDist = CGFloat.greatestFiniteMagnitude
            for (index, pv) in pageViews.enumerated() {
                let dist = abs(pv.frame.midY - midY)
                if dist < bestDist { bestDist = dist; best = index }
            }
            if best != viewer.currentPage && !suppressWriteBack {
                viewer.currentPage = best
            }
        }

        func scroll(toPage index: Int) {
            guard index >= 0, index < pageViews.count, let scrollView else { return }
            let frame = pageViews[index].frame
            let target = max(0, frame.minY - pageGap)
            scrollView.contentView.scroll(to: CGPoint(x: 0, y: target))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            renderVisiblePages()
        }

        func applyMagnification(_ factor: CGFloat) {
            let newZoom = max(ViewerState.minZoom, min(ViewerState.maxZoom, lastAppliedZoom * factor))
            viewer.zoomMode = .custom
            viewer.zoom = newZoom
        }
    }
}

/// Accessibility element for one text unit; pressing it opens the editor.
nonisolated final class TextUnitAccessibilityElement: NSAccessibilityElement {
    var onPress: (@MainActor () -> Bool)?

    override func accessibilityPerformPress() -> Bool {
        let press = onPress
        // AppKit delivers accessibility actions on the main thread.
        return MainActor.assumeIsolated { press?() ?? false }
    }
}

final class PageStackView: NSView {
    weak var coordinator: PDFCanvasView.Coordinator?
    override var isFlipped: Bool { true }

    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { String(localized: "Document pages") }

    override func accessibilityValue() -> Any? {
        guard let coordinator, coordinator.arrangeEnabled else { return nil }
        guard let selection = coordinator.selection else { return String(localized: "Arrange mode. Nothing selected. Press Tab to select an object.") }
        return String(localized: "Arrange mode. \(selection.title) selected. Arrow keys move it, Delete removes it.")
    }

    override func accessibilityHelp() -> String? {
        String(localized: "Click text to edit it. In Arrange mode, Tab selects the next object, arrows move it, Delete removes it.")
    }

    override func accessibilityChildren() -> [Any]? {
        let views = super.accessibilityChildren() ?? []
        let units: [Any] = coordinator?.accessibilityElements(parent: self) ?? []
        return views + units
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .inVisibleRect],
            owner: self
        ))
    }

    override func mouseMoved(with event: NSEvent) {
        coordinator?.updateHover(atDocumentPoint: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        coordinator?.clearHover()
    }

    /// Opening the editor is harmless, so the click that activates the window
    /// also counts (otherwise the first click on text after switching apps is lost).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Page images and the overlay never handle events themselves: route hits on
    /// them to this view so first-mouse and drag tracking behave consistently.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let view = super.hitTest(point)
        if view is PageView || view is InspectOverlayView { return self }
        if let view, view !== self, view.isDescendant(of: self), view.superview is PageView { return self } // tiles
        return view
    }

    override func cursorUpdate(with event: NSEvent) {
        coordinator?.updateHover(atDocumentPoint: convert(event.locationInWindow, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if coordinator?.arrangeEnabled == true {
            window?.makeFirstResponder(self)
            if event.clickCount == 2 {
                coordinator?.arrangeDoubleClick(atDocumentPoint: point)
            } else {
                coordinator?.arrangeMouseDown(atDocumentPoint: point, modifiers: event.modifierFlags)
            }
            return
        }
        // Handle the click before taking focus: taking it first would end an open
        // edit through the text view's focus loss, and the click would be lost.
        coordinator?.handleClick(atDocumentPoint: point)
        if !(window?.firstResponder is EditorTextView) { window?.makeFirstResponder(self) }
    }

    override func mouseDragged(with event: NSEvent) {
        guard coordinator?.arrangeEnabled == true else { return super.mouseDragged(with: event) }
        coordinator?.arrangeMouseDragged(to: convert(event.locationInWindow, from: nil), modifiers: event.modifierFlags)
    }

    override func mouseUp(with event: NSEvent) {
        guard coordinator?.arrangeEnabled == true else { return super.mouseUp(with: event) }
        coordinator?.arrangeMouseUp(at: convert(event.locationInWindow, from: nil), modifiers: event.modifierFlags)
    }

    override var acceptsFirstResponder: Bool { true }

    /// ⌘D duplicates the Arrange selection. Handled here, ahead of the menu: the
    /// Edit › Duplicate item is driven by a SwiftUI focused value that AppKit
    /// first responders don't provide, so it would otherwise be disabled.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let coordinator, coordinator.arrangeEnabled, coordinator.selection != nil,
           event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "d" {
            coordinator.duplicateSelection()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if let coordinator, coordinator.arrangeEnabled, coordinator.selection != nil,
           event.modifierFlags.intersection([.command, .control, .option]) == .command, event.charactersIgnoringModifiers?.lowercased() == "d" {
            coordinator.duplicateSelection()
            return
        }
        if let coordinator, coordinator.arrangeEnabled, event.keyCode == 53, coordinator.insertTool != nil {
            coordinator.cancelInsertTool() // escape drops an armed Insert tool
            return
        }
        if let coordinator, coordinator.arrangeEnabled, coordinator.selection != nil,
           event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            let step: Double = event.modifierFlags.contains(.shift) ? 10 : 1
            switch event.keyCode {
            case 51, 117:                                                  // delete, forward delete
                if !coordinator.deleteSelectedVertex() { coordinator.deleteSelection() }
                return
            case 53: coordinator.clearSelection(); return                 // escape
            case 123: coordinator.nudgeSelection(dx: -step, dy: 0); return
            case 124: coordinator.nudgeSelection(dx: step, dy: 0); return
            case 125: coordinator.nudgeSelection(dx: 0, dy: -step); return // down arrow: page y goes down
            case 126: coordinator.nudgeSelection(dx: 0, dy: step); return
            default: break
            }
        }
        if let coordinator, coordinator.arrangeEnabled, event.keyCode == 48,
           event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            coordinator.selectNeighbouringObject(forward: !event.modifierFlags.contains(.shift)) // tab
            return
        }
        if event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
           event.charactersIgnoringModifiers?.lowercased() == "i" {
            coordinator?.toggleInspect()
        } else {
            super.keyDown(with: event)
        }
    }

    // Trackpad pinch-to-zoom.
    override func magnify(with event: NSEvent) {
        coordinator?.onMagnify?(1 + event.magnification)
    }
}

/// One page: a layer-backed view showing the rendered page image with a soft
/// shadow on a neutral canvas.
final class PageView: NSView {
    let index: Int

    init(index: Int) {
        self.index = index
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.white.cgColor
        layer?.contentsGravity = .resize
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.18
        layer?.shadowRadius = 6
        layer?.shadowOffset = CGSize(width: 0, height: -1)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setImage(_ image: CGImage) {
        layer?.contents = image
    }

    func clearImage() {
        layer?.contents = nil
    }

    // MARK: Tiles (pages larger than ~4096 px)

    private var tiles: [String: NSView] = [:]

    func hasTile(_ key: String) -> Bool { tiles[key] != nil }

    func setTile(_ key: String, image: CGImage, frame: CGRect) {
        let view = tiles[key] ?? {
            let v = NSView(frame: frame)
            v.wantsLayer = true
            v.layer?.contentsGravity = .resize
            addSubview(v)
            tiles[key] = v
            return v
        }()
        view.frame = frame
        view.layer?.contents = image
    }

    func keepTiles(_ keys: Set<String>) {
        for (key, view) in tiles where !keys.contains(key) {
            view.removeFromSuperview()
            tiles[key] = nil
        }
    }

    func removeAllTiles() {
        tiles.values.forEach { $0.removeFromSuperview() }
        tiles.removeAll()
    }

    override var isFlipped: Bool { true }
}

/// Draws Inspect-mode outlines and labels for detected objects on top of the
/// pages. Flipped to match the document view.
final class InspectOverlayView: NSView {
    weak var coordinator: PDFCanvasView.Coordinator?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil } // pass clicks through

    override func draw(_ dirtyRect: NSRect) {
        guard let coordinator else { return }

        // Hover highlight (shown whether or not Inspect mode is on).
        if let hover = coordinator.hoverRect {
            let path = NSBezierPath(roundedRect: hover.insetBy(dx: -2, dy: -2), xRadius: 3, yRadius: 3)
            path.lineWidth = 1.5
            NSColor.controlAccentColor.withAlphaComponent(0.9).setStroke()
            NSColor.controlAccentColor.withAlphaComponent(0.08).setFill()
            path.fill()
            path.stroke()
        }

        if coordinator.arrangeEnabled {
            if let drag = coordinator.arrangeDrag, case .marquee = drag.mode {
                let path = NSBezierPath(rect: drag.current)
                path.lineWidth = 1
                path.setLineDash([4, 2], count: 2, phase: 0)
                NSColor.controlAccentColor.setStroke(); path.stroke()
                NSColor.controlAccentColor.withAlphaComponent(0.06).setFill(); path.fill()
            }
            if let ins = coordinator.insertDrag {
                let r = CGRect(x: min(ins.start.x, ins.current.x), y: min(ins.start.y, ins.current.y),
                               width: abs(ins.current.x - ins.start.x), height: abs(ins.current.y - ins.start.y))
                let path = NSBezierPath(rect: r)
                path.lineWidth = 1.5
                path.setLineDash([5, 3], count: 2, phase: 0)
                NSColor.controlAccentColor.setStroke(); path.stroke()
                NSColor.controlAccentColor.withAlphaComponent(0.08).setFill(); path.fill()
            }
            for guide in coordinator.activeGuides {
                let path = NSBezierPath()
                if guide.vertical {
                    path.move(to: CGPoint(x: guide.position, y: guide.from)); path.line(to: CGPoint(x: guide.position, y: guide.to))
                } else {
                    path.move(to: CGPoint(x: guide.from, y: guide.position)); path.line(to: CGPoint(x: guide.to, y: guide.position))
                }
                path.lineWidth = 1
                NSColor.systemPink.withAlphaComponent(0.9).setStroke()
                path.stroke()
            }
            if let hover = coordinator.arrangeHoverRect, coordinator.arrangeDrag == nil {
                let path = NSBezierPath(rect: hover.insetBy(dx: -1.5, dy: -1.5))
                path.lineWidth = 1
                path.setLineDash([4, 3], count: 2, phase: 0)
                NSColor.controlAccentColor.withAlphaComponent(0.8).setStroke()
                path.stroke()
            }
            if let rect = coordinator.selectionDocumentRect(), let selection = coordinator.selection,
               let layout = coordinator.pageLayout().first(where: { $0.index == selection.pageIndex }) {
                let zoom = coordinator.currentZoom
                // Hovered table rule.
                if let r = coordinator.hoverRule, coordinator.arrangeDrag == nil {
                    let a = coordinator.documentPoint(fromPage: r.vertical ? (r.position, r.from) : (r.from, r.position), layout: layout, zoom: zoom)
                    let b = coordinator.documentPoint(fromPage: r.vertical ? (r.position, r.to) : (r.to, r.position), layout: layout, zoom: zoom)
                    let line = NSBezierPath(); line.move(to: a); line.line(to: b); line.lineWidth = 3
                    NSColor.controlAccentColor.withAlphaComponent(0.6).setStroke(); line.stroke()
                }
                // Rule drag preview: the line at its new position.
                if let drag = coordinator.arrangeDrag, case .rule(let vertical, let position) = drag.mode,
                   let r = coordinator.selectionRules().first(where: { $0.vertical == vertical && abs($0.position - position) < 0.01 }) {
                    do {
                        var a = coordinator.documentPoint(fromPage: vertical ? (r.position, r.from) : (r.from, r.position), layout: layout, zoom: zoom)
                        var b = coordinator.documentPoint(fromPage: vertical ? (r.position, r.to) : (r.to, r.position), layout: layout, zoom: zoom)
                        let delta = coordinator.currentDragDelta
                        if vertical { a.x += delta.x; b.x += delta.x } else { a.y += delta.y; b.y += delta.y }
                        let line = NSBezierPath(); line.move(to: a); line.line(to: b); line.lineWidth = 2
                        line.setLineDash([5, 3], count: 2, phase: 0)
                        NSColor.controlAccentColor.setStroke(); line.stroke()
                    }
                }
                // Vertex handles while point editing.
                if coordinator.pointEditing {
                    for (objectIndex, points) in coordinator.selectionPoints {
                        for pt in points {
                            let c = coordinator.documentPoint(fromPage: (pt.x, pt.y), layout: layout, zoom: zoom)
                            let picked = coordinator.selectedVertex.map { $0.objectIndex == objectIndex && $0.index == pt.index } ?? false
                            let size: CGFloat = pt.isControl ? 5 : (picked ? 9 : 7)
                            let dot = NSBezierPath(ovalIn: CGRect(x: c.x - size / 2, y: c.y - size / 2, width: size, height: size))
                            (pt.isControl ? NSColor.systemOrange : (picked ? NSColor.controlAccentColor : NSColor.white)).setFill(); dot.fill()
                            NSColor.controlAccentColor.setStroke(); dot.lineWidth = 1; dot.stroke()
                        }
                    }
                }
                for member in selection.members {
                    let r = coordinator.documentRect(for: member.bounds, layout: layout, zoom: zoom)
                    let outline = NSBezierPath(rect: r.insetBy(dx: -0.5, dy: -0.5))
                    outline.lineWidth = 1
                    NSColor.controlAccentColor.withAlphaComponent(0.7).setStroke()
                    outline.stroke()
                }
                if let drag = coordinator.arrangeDrag, drag.current != drag.original {
                    if let snap = coordinator.snapshot(ofDocumentRect: drag.original, pageIndex: selection.pageIndex) {
                        NSImage(cgImage: snap, size: drag.current.size)
                            .draw(in: drag.current, from: .zero, operation: .sourceOver, fraction: 0.85, respectFlipped: true, hints: nil)
                    }
                    let path = NSBezierPath(rect: drag.current)
                    path.lineWidth = 1.5
                    path.setLineDash([5, 3], count: 2, phase: 0)
                    NSColor.controlAccentColor.setStroke()
                    path.stroke()
                } else {
                    let outline = NSBezierPath(rect: rect.insetBy(dx: -1, dy: -1))
                    outline.lineWidth = 1.5
                    NSColor.controlAccentColor.setStroke()
                    outline.stroke()
                    for handle in PDFCanvasView.Coordinator.handleRects(for: rect) {
                        let h = NSBezierPath(rect: handle)
                        NSColor.white.setFill(); h.fill()
                        NSColor.controlAccentColor.setStroke(); h.lineWidth = 1; h.stroke()
                    }
                }
            }
        }

        guard coordinator.inspectIsOn else { return }
        let zoom = coordinator.currentZoom

        for layout in coordinator.pageLayout() {
            guard let model = coordinator.models[layout.index] else { continue }
            let frame = layout.frame
            let pageHeight = layout.pageHeight

            func rect(_ r: EdgeRect) -> CGRect {
                CGRect(
                    x: frame.minX + r.minX * zoom,
                    y: frame.minY + (pageHeight - r.maxY) * zoom,
                    width: r.width * zoom,
                    height: r.height * zoom
                )
            }

            for unit in model.units {
                let color: NSColor = unit.editable
                    ? (unit.kind == .tableCell ? .systemGreen : .controlAccentColor)
                    : .systemGray
                stroke(rect(unit.bounds), color: color, label: label(for: unit))
            }
            for image in model.images {
                stroke(rect(image.bounds), color: .systemPurple,
                       label: String(localized: "Image · \(image.pixelWidth)×\(image.pixelHeight)"))
            }
            for shape in model.shapes {
                stroke(rect(shape.bounds), color: .systemOrange, label: String(localized: "Shape"))
            }
            for annotation in model.annotations {
                let isFormField = annotation.subtype == 20 // FPDF_ANNOT_WIDGET
                stroke(rect(annotation.bounds), color: isFormField ? .systemPink : .systemTeal,
                       label: PDFCanvasView.Coordinator.annotationName(annotation.subtype))
            }
        }
    }

    private func label(for unit: TextUnit) -> String {
        switch unit.kind {
        case .paragraph: return String(localized: "Paragraph")
        case .heading: return String(localized: "Heading")
        case .tableCell: return String(localized: "Cell")
        case .line: return String(localized: "Line")
        }
    }

    private func stroke(_ rect: CGRect, color: NSColor, label: String) {
        let path = NSBezierPath(rect: rect)
        path.lineWidth = 1
        color.withAlphaComponent(0.9).setStroke()
        color.withAlphaComponent(0.06).setFill()
        path.fill()
        path.stroke()

        guard rect.width > 24, rect.height > 8 else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 8, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let text = label as NSString
        let size = text.size(withAttributes: attrs)
        let badge = CGRect(x: rect.minX, y: max(0, rect.minY - size.height - 2),
                           width: size.width + 6, height: size.height + 2)
        color.withAlphaComponent(0.9).setFill()
        NSBezierPath(roundedRect: badge, xRadius: 2, yRadius: 2).fill()
        text.draw(at: CGPoint(x: badge.minX + 3, y: badge.minY + 1), withAttributes: attrs)
    }
}

/// Scroll view that routes ⌘-scroll to zoom.
final class CanvasScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command),
           let documentView = documentView as? PageStackView {
            let factor = 1 + (event.scrollingDeltaY * 0.01)
            documentView.coordinator?.applyMagnification(factor)
            return
        }
        super.scrollWheel(with: event)
    }
}

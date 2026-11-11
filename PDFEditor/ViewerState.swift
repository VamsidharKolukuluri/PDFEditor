import CoreGraphics
import EditorCore
import PDFiumKit
import Foundation
import Observation

/// Zoom modes offered by the viewer.
enum ZoomMode: Equatable {
    case fitWidth
    case actualSize
    case custom
}

/// Shared, observable viewer state that bridges the SwiftUI chrome (toolbar,
/// sidebar) and the AppKit page canvas.
@MainActor
@Observable
final class ViewerState {
    /// Effective zoom factor (1.0 == 100%).
    var zoom: CGFloat = 1.0
    var zoomMode: ZoomMode = .fitWidth

    /// Zero-based index of the page nearest the viewport centre.
    var currentPage: Int = 0

    /// When set, the canvas scrolls this page into view then clears it.
    var jumpTarget: Int?

    /// Whether the detected-objects (Inspect) overlay is shown.
    var showDetectedObjects: Bool = false

    /// Details of the object under the pointer while Inspect mode is on.
    var inspectedDetails: InspectedObject?

    /// Whether a text unit is being edited in place.
    var isEditing: Bool = false

    enum EditCommand: Equatable { case apply, cancel }
    /// A menu command for the in-place editor; the canvas performs and clears it.
    var pendingEditCommand: EditCommand?

    /// Arrange mode: clicks select objects (images, shapes, text blocks) to move,
    /// resize, restyle or delete instead of editing text.
    var arrangeMode: Bool = false

    /// The selected object in Arrange mode (shown in the toolbar/style panel).
    var selection: ArrangeSelection?

    enum PageCommand: Equatable {
        case rotateLeft, rotateRight, delete, insertBlankAfter, moveUp, moveDown
    }
    /// A page-level command from the menu or sidebar, applied to `currentPage`.
    var pendingPageCommand: PageCommand?

    /// A new page order from dragging thumbnails; the document applies and clears it.
    var pendingPageOrder: [Int]?

    /// Set by File › Insert Pages from PDF…; the document performs and clears it.
    var pendingPageImport: Bool = false

    enum ArrangeCommand: Equatable { case duplicate, delete, bringToFront, sendToBack }
    /// A menu command for the Arrange selection; the canvas performs and clears it.
    var pendingArrangeCommand: ArrangeCommand?

    /// What the next click/drag on the page creates (Insert menu). Turning a
    /// tool on also turns Arrange mode on.
    enum InsertTool: Equatable { case text, rectangle, line, image(Data) }
    var insertTool: InsertTool? {
        didSet { if insertTool != nil { arrangeMode = true } }
    }

    /// Fit-width zoom is capped so single-column documents don't blow up.
    static let fitWidthCap: CGFloat = 1.5
    static let minZoom: CGFloat = 0.1
    static let maxZoom: CGFloat = 8.0

    func zoomIn() {
        zoomMode = .custom
        zoom = min(Self.maxZoom, zoom * 1.25)
    }

    func zoomOut() {
        zoomMode = .custom
        zoom = max(Self.minZoom, zoom / 1.25)
    }

    func actualSize() {
        zoomMode = .actualSize
        zoom = 1.0
    }

    func fitWidth() {
        zoomMode = .fitWidth
        // Effective zoom recomputed by the canvas from the viewport width.
    }
}

/// What the Inspect-mode inspector shows for the object under the pointer.
struct InspectedObject: Equatable {
    let title: String
    let rows: [(label: String, value: String)]

    static func == (a: InspectedObject, b: InspectedObject) -> Bool {
        a.title == b.title && a.rows.map(\.label) == b.rows.map(\.label) && a.rows.map(\.value) == b.rows.map(\.value)
    }
}

/// What is selected in Arrange mode.
struct ArrangeSelection: Equatable {
    enum Kind: Equatable { case image, shape, form, text }
    var pageIndex: Int
    var kind: Kind
    /// Page-object indices (several for a grouped shape such as a table's rules).
    var objectIndices: [Int]
    /// Page-space bounds (points, y up).
    var bounds: EdgeRect
    /// For shapes: current style of the parts (first part's values).
    var fillColor: RawColor?
    var strokeColor: RawColor?
    var lineWidth: Double?
    /// For text blocks: the unit, so a move can be re-emitted.
    var unit: TextUnit?
    /// Further selected objects (⇧-click, marquee). `bounds` then spans them all.
    var members: [ArrangeSelection] = []

    /// Every selected item including the primary one.
    var all: [ArrangeSelection] { [primary] + members }
    private var primary: ArrangeSelection {
        var p = self; p.members = []; return p
    }

    /// Adds another item (or removes it if already present) and grows the bounds.
    func toggling(_ item: ArrangeSelection) -> ArrangeSelection? {
        var list = all
        if let i = list.firstIndex(where: { $0.pageIndex == item.pageIndex && $0.objectIndices == item.objectIndices }) {
            list.remove(at: i)
        } else if item.pageIndex == pageIndex {
            list.append(item)
        }
        return ArrangeSelection.group(list)
    }

    /// A selection spanning `items` (same page). One item stays a plain selection.
    static func group(_ items: [ArrangeSelection]) -> ArrangeSelection? {
        guard var first = items.first else { return nil }
        first.members = []
        guard items.count > 1 else { return first }
        var union = first.bounds
        for item in items.dropFirst() {
            union = EdgeRect(minX: min(union.minX, item.bounds.minX), minY: min(union.minY, item.bounds.minY),
                             maxX: max(union.maxX, item.bounds.maxX), maxY: max(union.maxY, item.bounds.maxY))
        }
        var group = first
        group.members = items.dropFirst().map { var m = $0; m.members = []; return m }
        group.bounds = union
        return group
    }

    var title: String {
        if !members.isEmpty { return String(localized: "\(members.count + 1) objects") }
        switch kind {
        case .image: return String(localized: "Image")
        case .shape: return objectIndices.count > 1 ? String(localized: "Shape group") : String(localized: "Shape")
        case .form: return String(localized: "Drawing")
        case .text: return String(localized: "Text block")
        }
    }
}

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

    var title: String {
        switch kind {
        case .image: return String(localized: "Image")
        case .shape: return objectIndices.count > 1 ? String(localized: "Shape group") : String(localized: "Shape")
        case .form: return String(localized: "Drawing")
        case .text: return String(localized: "Text block")
        }
    }
}

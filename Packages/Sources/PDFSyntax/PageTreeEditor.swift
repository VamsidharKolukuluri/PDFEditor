import Foundation

/// Page-level operations — delete, reorder, rotate, insert a blank page — as
/// incremental updates. The page tree is rewritten as one flat `/Pages` node
/// whose `/Kids` are the pages in their new order; every attribute a page used
/// to inherit from an intermediate node (`/Resources`, `/MediaBox`, `/CropBox`,
/// `/Rotate`) is written onto the page itself first, so flattening changes
/// nothing about how a page draws. Page content objects are never touched.
public enum PageTreeEditor {

    public enum Operation: Sendable, Equatable {
        /// Pages (0-based, in the current order) to remove.
        case delete(IndexSet)
        /// The new order: every page index exactly once.
        case reorder([Int])
        /// Add `quarterTurns` × 90° clockwise to these pages.
        case rotate(IndexSet, quarterTurns: Int)
        /// A blank page the size of `like` (or the first page), inserted at `at`.
        case insertBlank(at: Int, like: Int?)
    }

    public enum Failure: Error, Equatable {
        case wouldRemoveEveryPage
        case badIndex
    }

    /// Applies one operation and returns the updated file bytes.
    public static func apply(_ operation: Operation, to file: PDFFile) throws -> Data {
        let pages = try file.pages()
        guard !pages.isEmpty else { throw Failure.badIndex }
        var update = try IncrementalUpdate(file: file)

        // The page order after the operation, and any per-page dictionary edits.
        var order = Array(pages.indices)
        var extraRotation = [Int: Int]()
        var blankPage: (position: Int, box: PDFObject, contents: ObjectRef)?
        var inserted: (position: Int, ref: ObjectRef)?

        switch operation {
        case .delete(let indices):
            guard indices.allSatisfy({ pages.indices.contains($0) }) else { throw Failure.badIndex }
            guard indices.count < pages.count else { throw Failure.wouldRemoveEveryPage }
            order.removeAll { indices.contains($0) }
        case .reorder(let newOrder):
            guard newOrder.count == pages.count, Set(newOrder) == Set(pages.indices) else { throw Failure.badIndex }
            order = newOrder
        case .rotate(let indices, let quarterTurns):
            guard indices.allSatisfy({ pages.indices.contains($0) }) else { throw Failure.badIndex }
            for i in indices { extraRotation[i] = quarterTurns }
        case .insertBlank(let at, let like):
            guard at >= 0, at <= pages.count else { throw Failure.badIndex }
            let model = pages[like.map { min(max($0, 0), pages.count - 1) } ?? 0]
            // The model page may inherit its size rather than carry it.
            let inherited = model.dict["MediaBox"] ?? inheritedValue("MediaBox", of: model, in: file)
            let box = file.resolve(inherited ?? .null).arrayValue.map { PDFObject.array($0) }
                ?? .array([.integer(0), .integer(0), .integer(612), .integer(792)])
            let empty = update.add(.stream(dict: [:], data: Data()))
            blankPage = (at, box, empty)
        }

        // Catalog and root node.
        guard case .dictionary(var catalog) = file.resolve(file.trailer["Root"] ?? .null),
              let rootRef = catalog["Pages"]?.referenceValue else { throw Failure.badIndex }

        if let blank = blankPage {
            // The blank page knows its parent only once the root is known.
            let ref = update.add(.dictionary([
                "Type": .name("Page"), "Parent": .reference(rootRef), "MediaBox": blank.box,
                "Contents": .reference(blank.contents), "Resources": .dictionary([:]),
            ]))
            inserted = (blank.position, ref)
        }

        // Flattening is only needed when a page's parent chain changes — that is,
        // when the tree is nested and the order or membership changes. A rotation
        // on an already-flat tree should touch one object, not every page.
        let treeIsFlat = pages.allSatisfy { $0.dict["Parent"]?.referenceValue == rootRef }
        let membershipChanges = order != Array(pages.indices) || inserted != nil
        let mustFlatten = !treeIsFlat && (membershipChanges || inserted != nil)

        var kids: [PDFObject] = []
        for index in order {
            let page = pages[index]
            var dict = page.dict
            var changed = false
            if mustFlatten, dict["Parent"]?.referenceValue != rootRef {
                dict["Parent"] = .reference(rootRef)
                if dict["Resources"] == nil { dict["Resources"] = .dictionary(page.resources); changed = true }
                for key in ["MediaBox", "CropBox"] where dict[key] == nil {
                    if let value = inheritedValue(key, of: page, in: file) { dict[key] = value; changed = true }
                }
                if dict["Rotate"] == nil, let value = inheritedValue("Rotate", of: page, in: file) { dict["Rotate"] = value }
                changed = true
            }
            if let turns = extraRotation[index] {
                let base = dict["Rotate"]?.intValue ?? inheritedValue("Rotate", of: page, in: file)?.intValue ?? 0
                let normalized = ((base / 90 + turns) % 4 + 4) % 4 * 90
                dict["Rotate"] = .integer(normalized)
                changed = true
            }
            if changed { update.replace(page.ref, with: .dictionary(dict)) }
            kids.append(.reference(page.ref))
        }
        if let inserted {
            kids.insert(.reference(inserted.ref), at: min(inserted.position, kids.count))
        }

        // The root only needs rewriting when the page list changes, or when the
        // tree is being flattened into it.
        if membershipChanges || mustFlatten {
            var root = file.resolve(.reference(rootRef)).dictValue ?? [:]
            if mustFlatten { root = ["Type": .name("Pages")] }
            root["Type"] = .name("Pages")
            root["Kids"] = .array(kids)
            root["Count"] = .integer(kids.count)
            root["Parent"] = nil
            update.replace(rootRef, with: .dictionary(root))
        }

        // Outlines and named destinations can point at a removed page; leaving
        // them is legal (viewers ignore dangling destinations), but the page
        // labels tree would renumber wrongly, so drop it when the count changes.
        if kids.count != pages.count, catalog["PageLabels"] != nil {
            catalog["PageLabels"] = nil
            if case .reference(let ref)? = file.trailer["Root"] { update.replace(ref, with: .dictionary(catalog)) }
        }
        return update.data()
    }

    /// Walks up the page tree for an attribute a page inherits.
    private static func inheritedValue(_ key: String, of page: PDFFile.Page, in file: PDFFile) -> PDFObject? {
        var node = page.dict
        var hops = 0
        while hops < 32 {
            if let value = node[key] { return value }
            guard let parent = node["Parent"]?.referenceValue, case .dictionary(let d) = file.resolve(.reference(parent)) else { return nil }
            node = d
            hops += 1
        }
        return nil
    }
}

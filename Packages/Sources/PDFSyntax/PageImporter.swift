import Foundation

/// Copies pages from one document into another as an incremental update: every
/// object a page needs — content streams, fonts, images, colour spaces, form
/// XObjects — is copied with a fresh object number, references inside them are
/// rewritten, and anything the page used to inherit is written onto it. The
/// destination's own objects are untouched, so its pages keep their bytes.
public enum PageImporter {

    public enum Failure: Error, Equatable {
        case noSuchPage
        case sourceUnreadable
    }

    /// Inserts `pages` (0-based indices in `source`) into `destination` so that
    /// the first lands at `index`.
    public static func importing(pages indices: [Int], from source: PDFFile,
                                 into destination: PDFFile, at index: Int) throws -> Data {
        let sourcePages = try source.pages()
        guard indices.allSatisfy({ sourcePages.indices.contains($0) }), !indices.isEmpty else { throw Failure.noSuchPage }
        let destinationPages = try destination.pages()
        guard case .dictionary(let catalog) = destination.resolve(destination.trailer["Root"] ?? .null),
              let rootRef = catalog["Pages"]?.referenceValue else { throw Failure.sourceUnreadable }

        var update = try IncrementalUpdate(file: destination)
        var copied: [Int: ObjectRef] = [:]   // source object number → destination ref

        /// Copies an object graph, rewriting references. Cycles end at the map.
        func copy(_ object: PDFObject, skipping skipKeys: Set<String> = []) -> PDFObject {
            switch object {
            case .reference(let ref):
                if let existing = copied[ref.number] { return .reference(existing) }
                // Reserve the number first so a cycle back to this object resolves.
                let placeholder = update.add(.null)
                copied[ref.number] = placeholder
                let resolved = (try? source.fetch(ref)) ?? .null
                update.replace(placeholder, with: copy(resolved))
                return .reference(placeholder)
            case .array(let items):
                return .array(items.map { copy($0) })
            case .dictionary(let dict):
                var out: [String: PDFObject] = [:]
                for (key, value) in dict where !skipKeys.contains(key) { out[key] = copy(value) }
                return .dictionary(out)
            case .stream(let dict, let data):
                var out: [String: PDFObject] = [:]
                for (key, value) in dict where !skipKeys.contains(key) { out[key] = copy(value) }
                return .stream(dict: out, data: data)
            default:
                return object
            }
        }

        var newRefs: [ObjectRef] = []
        for pageIndex in indices {
            let page = sourcePages[pageIndex]
            var dict = page.dict
            // Inherited attributes become the page's own, since its new parent is
            // the destination's root and knows nothing of the source's tree.
            if dict["Resources"] == nil { dict["Resources"] = .dictionary(page.resources) }
            for key in ["MediaBox", "CropBox", "Rotate"] where dict[key] == nil {
                if let value = inherited(key, of: page, in: source) { dict[key] = value }
            }
            // Copy everything except the parent link, which is rewritten below.
            guard case .dictionary(var copiedDict) = copy(.dictionary(dict), skipping: ["Parent"]) else { throw Failure.sourceUnreadable }
            copiedDict["Type"] = .name("Page")
            copiedDict["Parent"] = .reference(rootRef)
            let ref = update.add(.dictionary(copiedDict))
            newRefs.append(ref)
        }

        // Rebuild the destination's page list with the new pages spliced in. The
        // existing pages keep their own parents unless the tree is nested, in
        // which case they are flattened onto the root as the page editor does.
        let treeIsFlat = destinationPages.allSatisfy { $0.dict["Parent"]?.referenceValue == rootRef }
        var kids: [PDFObject] = []
        for page in destinationPages {
            if !treeIsFlat {
                var dict = page.dict
                dict["Parent"] = .reference(rootRef)
                if dict["Resources"] == nil { dict["Resources"] = .dictionary(page.resources) }
                for key in ["MediaBox", "CropBox", "Rotate"] where dict[key] == nil {
                    if let value = inherited(key, of: page, in: destination) { dict[key] = value }
                }
                update.replace(page.ref, with: .dictionary(dict))
            }
            kids.append(.reference(page.ref))
        }
        let position = max(0, min(index, kids.count))
        kids.insert(contentsOf: newRefs.map { PDFObject.reference($0) }, at: position)

        var root = destination.resolve(.reference(rootRef)).dictValue ?? [:]
        if !treeIsFlat { root = [:] }
        root["Type"] = .name("Pages")
        root["Kids"] = .array(kids)
        root["Count"] = .integer(kids.count)
        root["Parent"] = nil
        update.replace(rootRef, with: .dictionary(root))
        return update.data()
    }

    private static func inherited(_ key: String, of page: PDFFile.Page, in file: PDFFile) -> PDFObject? {
        var node = page.dict
        for _ in 0..<32 {
            if let value = node[key] { return value }
            guard let parent = node["Parent"]?.referenceValue, let d = file.resolve(.reference(parent)).dictValue else { return nil }
            node = d
        }
        return nil
    }
}

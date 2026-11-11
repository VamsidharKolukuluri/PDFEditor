import Foundation

/// Width-compatible ("metric twin") substitutions: a line keeps its length when
/// the original isn't available. Keyed by normalised family name.
public enum MetricTwins {
    private static let table: [String: String] = [
        "calibri": "Carlito",
        "cambria": "Caladea",
        "arial narrow": "Liberation Sans Narrow",
        "arial": "Liberation Sans",
        "helvetica": "Liberation Sans",
        "times new roman": "Liberation Serif",
        "times": "Liberation Serif",
        "courier new": "Liberation Mono",
        "courier": "Liberation Mono",
        "georgia": "Gelasio",
        "segoe ui": "Selawik",
    ]

    /// The metric twin for a family, or nil if none is known.
    public static func twin(for family: String) -> String? {
        table[normalize(family)]
    }

    private static func normalize(_ s: String) -> String {
        s.lowercased().trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "  ", with: " ")
    }
}

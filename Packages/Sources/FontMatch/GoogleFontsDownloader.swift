import CoreText
import Foundation
import os

public enum FontDownloadError: Error, Sendable, Equatable {
    /// A 404 across all license directories: the family isn't on Google Fonts.
    case notOnGoogleFonts
    /// Any other failure reaching Google Fonts.
    case unreachable(String)
    case noMatchingStyle
}

/// Downloads a font family from the google/fonts GitHub repo (user-initiated only),
/// saves it to Application Support, and registers it for this process.
///
/// A 404 across `ofl/`, `apache/` and `ufl/` means "isn't on Google Fonts"; any
/// other error means "couldn't reach Google Fonts" — the two are reported
/// distinctly, per the brief.
public enum GoogleFontsDownloader {
    private static let log = Logger(subsystem: "com.example.pdfeditor", category: "FontDownload")
    private static let licenseDirs = ["ofl", "apache", "ufl"]

    public struct Downloaded: Sendable, Equatable {
        public let fileURL: URL
        public let family: String
    }

    /// Downloads a static face for `family` at the requested weight/italic.
    public static func download(family: String, weight: Int, italic: Bool, bundleID: String) async throws -> Downloaded {
        let squashed = family.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
            .map(Character.init)
        let slug = String(squashed)

        // Locate the family's METADATA.pb under one of the license directories.
        var metadata: String?
        var baseDir: String?
        var sawNon404 = false
        for dir in licenseDirs {
            let urlString = "https://raw.githubusercontent.com/google/fonts/main/\(dir)/\(slug)/METADATA.pb"
            guard let url = URL(string: urlString) else { continue }
            do {
                let (data, status) = try await fetch(url)
                if status == 200 {
                    metadata = String(decoding: data, as: UTF8.self)
                    baseDir = dir
                    break
                } else if status != 404 {
                    sawNon404 = true
                }
            } catch {
                sawNon404 = true
            }
        }
        guard let metadata, let baseDir else {
            throw sawNon404 ? FontDownloadError.unreachable("Couldn’t reach Google Fonts.") : .notOnGoogleFonts
        }

        guard let filename = pickFilename(from: metadata, weight: weight, italic: italic) else {
            throw FontDownloadError.noMatchingStyle
        }

        let fileURLString = "https://raw.githubusercontent.com/google/fonts/main/\(baseDir)/\(slug)/\(filename)"
        guard let fileURL = URL(string: fileURLString) else { throw FontDownloadError.unreachable("Bad URL.") }
        let (fontData, status) = try await fetch(fileURL)
        guard status == 200 else { throw FontDownloadError.unreachable("Download failed (\(status)).") }

        let dest = try fontsDirectory(bundleID: bundleID).appendingPathComponent(filename)
        try fontData.write(to: dest, options: .atomic)
        register(url: dest)
        log.debug("Downloaded and registered \(filename, privacy: .public)")
        return Downloaded(fileURL: dest, family: family)
    }

    /// Re-registers every previously downloaded font (call at launch).
    public static func registerDownloadedFonts(bundleID: String) {
        guard let dir = try? fontsDirectory(bundleID: bundleID),
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return
        }
        let fonts = files.filter { ["ttf", "otf"].contains($0.pathExtension.lowercased()) }
        guard !fonts.isEmpty else { return }
        CTFontManagerRegisterFontURLs(fonts as CFArray, .process, true, nil)
    }

    // MARK: - Helpers

    private static func fontsDirectory(bundleID: String) throws -> URL {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        let dir = support.appendingPathComponent(bundleID).appendingPathComponent("Fonts")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func register(url: URL) {
        CTFontManagerRegisterFontURLs([url] as CFArray, .process, true, nil)
    }

    /// Fetches a URL with retry/backoff (VPNs drop TLS mid-handshake).
    private static func fetch(_ url: URL) async throws -> (Data, Int) {
        var lastError: Error?
        for attempt in 0..<4 {
            do {
                var request = URLRequest(url: url)
                request.timeoutInterval = 30
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                return (data, status)
            } catch {
                lastError = error
                try? await Task.sleep(for: .seconds(Double(attempt + 1)))
            }
        }
        throw FontDownloadError.unreachable(lastError?.localizedDescription ?? "Network error.")
    }

    /// Parses METADATA.pb (text protobuf) for the filename of the best-matching
    /// static face. Falls back to the nearest weight if the exact one is absent.
    static func pickFilename(from metadata: String, weight: Int, italic: Bool) -> String? {
        struct Face { var filename = ""; var weight = 400; var italic = false }
        var faces: [Face] = []
        var current: Face?
        for rawLine in metadata.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line == "fonts {" { current = Face(); continue }
            if line == "}" { if let c = current { faces.append(c) }; current = nil; continue }
            guard current != nil else { continue }
            if let value = capturedString(line, key: "filename") { current?.filename = value }
            if line.hasPrefix("weight:"), let w = Int(line.dropFirst("weight:".count).trimmingCharacters(in: .whitespaces)) {
                current?.weight = w
            }
            if let style = capturedString(line, key: "style") { current?.italic = (style == "italic") }
        }
        let candidates = faces.filter { $0.italic == italic && !$0.filename.isEmpty }
        let pool = candidates.isEmpty ? faces.filter { !$0.filename.isEmpty } : candidates
        guard !pool.isEmpty else { return nil }
        return pool.min { abs($0.weight - weight) < abs($1.weight - weight) }?.filename
    }

    private static func capturedString(_ line: String, key: String) -> String? {
        guard line.hasPrefix("\(key):") else { return nil }
        guard let start = line.firstIndex(of: "\""),
              let end = line.lastIndex(of: "\""), start < end else { return nil }
        return String(line[line.index(after: start)..<end])
    }
}

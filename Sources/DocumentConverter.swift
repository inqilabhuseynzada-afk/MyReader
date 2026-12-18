import UIKit
import PDFKit
import CryptoKit

enum ConversionError: LocalizedError {
    case unsupported(String)
    case unreadable(String)

    var errorDescription: String? {
        switch self {
        case .unsupported(let ext): "“.\(ext)” files can't be opened yet."
        case .unreadable(let reason): "This document couldn't be converted (\(reason))."
        }
    }
}

/// Turns Word / RTF / text files into a PDF once, so they can be read and highlighted
/// exactly like any other PDF. The converted copy lives in the app's own storage.
enum DocumentConverter {
    private static var cacheDir: URL {
        let dir = AppPaths.support.appendingPathComponent("Converted", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Cached PDF location, keyed by path + modification date + size.
    static func cachedURL(for source: URL) -> URL {
        let values = try? source.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let stamp = "\(source.lastPathComponent)|\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)|\(values?.fileSize ?? 0)"
        let digest = SHA256.hash(data: Data(stamp.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        let base = source.deletingPathExtension().lastPathComponent
        return cacheDir.appendingPathComponent("\(base)-\(digest).pdf")
    }

    /// Reflowable HTML copy of a document (used by the e-reader style view).
    @MainActor
    static func reflowHTML(for source: URL) async throws -> (html: String, key: String) {
        let key = cachedURL(for: source).deletingPathExtension().lastPathComponent
        let htmlURL = cacheDir.appendingPathComponent("\(key).v6.html")
        if let cached = try? String(contentsOf: htmlURL, encoding: .utf8) { return (cached, key) }

        let data = try await Task.detached { try FileIO.coordinatedData(at: source) }.value
        let ext = source.pathExtension.lowercased()
        let body: String
        if ["doc", "docx", "odt"].contains(ext) {
            await acquire()
            defer { release() }
            body = try await WebDocumentRenderer.html(for: data, ext: ext)
        } else {
            let attributed = try attributedString(from: data, ext: ext)
            let htmlData = try attributed.data(from: NSRange(location: 0, length: attributed.length),
                                               documentAttributes: [.documentType: NSAttributedString.DocumentType.html])
            let full = String(decoding: htmlData, as: UTF8.self)
            if let start = full.range(of: "<body", options: .caseInsensitive),
               let open = full.range(of: ">", range: start.upperBound..<full.endIndex),
               let end = full.range(of: "</body>", options: [.caseInsensitive, .backwards]) {
                body = String(full[open.upperBound..<end.lowerBound])
            } else { body = full }
        }
        try body.write(to: htmlURL, atomically: true, encoding: .utf8)
        return (body, key)
    }

    static var supportDir: URL { cacheDir }

    static func hasCachedPDF(for source: URL) -> Bool {
        FileManager.default.fileExists(atPath: cachedURL(for: source).path)
    }

    @MainActor
    static func convertedPDF(for source: URL) async throws -> URL {
        let dest = cachedURL(for: source)
        if FileManager.default.fileExists(atPath: dest.path) { return dest }

        // Word files are converted one at a time; WebKit is heavy.
        await acquire()
        defer { release() }
        if FileManager.default.fileExists(atPath: dest.path) { return dest }

        let data = try await Task.detached { try FileIO.coordinatedData(at: source) }.value
        let ext = source.pathExtension.lowercased()
        let pdf: Data
        if ["doc", "docx", "odt"].contains(ext) {
            pdf = try await WebDocumentRenderer.pdf(for: data, ext: ext)
        } else {
            pdf = render(try attributedString(from: data, ext: ext))
        }
        try pdf.write(to: dest, options: .atomic)
        return dest
    }

    @MainActor private static var waiters: [CheckedContinuation<Void, Never>] = []
    @MainActor private static var busy = false

    @MainActor private static func acquire() async {
        if busy {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            busy = true
        }
    }

    @MainActor private static func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }

    @MainActor
    private static func attributedString(from data: Data, ext: String) throws -> NSAttributedString {
        let type: NSAttributedString.DocumentType
        switch ext {
        case "rtf": type = .rtf
        case "html", "htm": type = .html
        case "txt", "text": type = .plain
        default: throw ConversionError.unsupported(ext)
        }

        let result: NSMutableAttributedString
        do {
            var options: [NSAttributedString.DocumentReadingOptionKey: Any] = [.documentType: type]
            if type == .plain { options[.characterEncoding] = String.Encoding.utf8.rawValue }
            result = NSMutableAttributedString(attributedString: try NSAttributedString(data: data, options: options, documentAttributes: nil))
        } catch {
            throw ConversionError.unreadable(error.localizedDescription)
        }

        let full = NSRange(location: 0, length: result.length)
        if type == .plain {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 3
            let font = UIFont(name: "TimesNewRomanPSMT", size: 13) ?? .systemFont(ofSize: 13)
            result.addAttributes([.font: font, .paragraphStyle: style], range: full)
        }
        // Make sure every run has an explicit colour so text never disappears.
        result.enumerateAttribute(.foregroundColor, in: full) { value, range, _ in
            if value == nil { result.addAttribute(.foregroundColor, value: UIColor.black, range: range) }
        }
        return result
    }

    /// Paginates attributed text onto A4 pages with TextKit and draws it into a real, selectable-text PDF.
    private static func render(_ text: NSAttributedString) -> Data {
        let page = CGRect(x: 0, y: 0, width: 595.2, height: 841.8)
        let margin: CGFloat = 64
        let contentSize = CGSize(width: page.width - margin * 2, height: page.height - margin * 2)

        let storage = NSTextStorage(attributedString: text)
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)

        var containers: [NSTextContainer] = []
        while containers.count < 3000 {
            let container = NSTextContainer(size: contentSize)
            container.lineFragmentPadding = 0
            layout.addTextContainer(container)
            containers.append(container)
            let range = layout.glyphRange(for: container)
            if range.length == 0 || NSMaxRange(range) >= layout.numberOfGlyphs { break }
        }

        let format = UIGraphicsPDFRendererFormat()
        let renderer = UIGraphicsPDFRenderer(bounds: page, format: format)
        return renderer.pdfData { context in
            for container in containers {
                context.beginPage()
                let range = layout.glyphRange(for: container)
                let origin = CGPoint(x: margin, y: margin)
                layout.drawBackground(forGlyphRange: range, at: origin)
                layout.drawGlyphs(forGlyphRange: range, at: origin)
            }
        }
    }
}

/// Renders first-page thumbnails and caches them in memory.
@MainActor
final class ThumbnailStore {
    static let shared = ThumbnailStore()
    private let cache = NSCache<NSString, UIImage>()

    func image(for entry: FileEntry) async -> UIImage? {
        let key = "\(entry.id)|\(entry.modified.timeIntervalSince1970)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard entry.isDownloaded else { return nil }

        var pdfURL = entry.url
        if entry.kind != .pdf {
            guard entry.kind == .word || entry.kind == .text,
                  let converted = try? await DocumentConverter.convertedPDF(for: entry.url) else { return nil }
            pdfURL = converted
        }
        let target = pdfURL
        let image = await Task.detached(priority: .utility) { () -> UIImage? in
            guard let page = PDFDocument(url: target)?.page(at: 0) else { return nil }
            var box = page.bounds(for: .cropBox)
            if page.rotation % 180 != 0 { box = CGRect(x: 0, y: 0, width: box.height, height: box.width) }
            guard box.width > 0, box.height > 0 else { return nil }
            let width: CGFloat = 380
            return page.thumbnail(of: CGSize(width: width, height: width * box.height / box.width), for: .cropBox)
        }.value
        if let image { cache.setObject(image, forKey: key) }
        return image
    }
}

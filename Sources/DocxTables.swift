import Foundation
import Compression

/// WebKit's .docx import flattens tables into plain paragraphs. This reads the real
/// tables straight out of word/document.xml so the reader can put them back.
enum DocxTables {
    /// Each table is a list of rows; each row a list of cells; each cell a list of paragraph texts.
    static func extract(from data: Data) -> [[[[String]]]] {
        guard let xml = entry(named: "word/document.xml", in: data) else { return [] }
        let parser = XMLParser(data: xml)
        let delegate = Parser()
        parser.delegate = delegate
        parser.parse()
        return delegate.tables
    }

    private final class Parser: NSObject, XMLParserDelegate {
        var tables: [[[[String]]]] = []
        private var depth = 0
        private var rows: [[[String]]] = []
        private var cells: [[String]] = []
        private var paras: [String] = []
        private var text = ""
        private var inText = false

        func parser(_ p: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
            switch name {
            case "w:tbl": depth += 1; if depth == 1 { rows = [] }
            case "w:tr" where depth == 1: cells = []
            case "w:tc" where depth == 1: paras = []
            case "w:p": text = ""
            case "w:t": inText = true
            case "w:tab": text += "\t"
            case "w:br": text += " "
            default: break
            }
        }
        func parser(_ p: XMLParser, foundCharacters s: String) { if inText { text += s } }
        func parser(_ p: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            switch name {
            case "w:t": inText = false
            case "w:p": if depth == 1 { paras.append(text) }
            case "w:tc" where depth == 1: cells.append(paras)
            case "w:tr" where depth == 1: rows.append(cells)
            case "w:tbl": if depth == 1 { tables.append(rows) }; depth -= 1
            default: break
            }
        }
    }

    // MARK: Minimal zip reader

    private static func entry(named wanted: String, in zip: Data) -> Data? {
        let bytes = [UInt8](zip)
        func u16(_ i: Int) -> Int { Int(bytes[i]) | Int(bytes[i + 1]) << 8 }
        func u32(_ i: Int) -> Int { u16(i) | u16(i + 2) << 16 }
        guard bytes.count > 22 else { return nil }
        var eocd = bytes.count - 22
        while eocd >= 0, !(bytes[eocd] == 0x50 && bytes[eocd + 1] == 0x4B && bytes[eocd + 2] == 5 && bytes[eocd + 3] == 6) { eocd -= 1 }
        guard eocd >= 0 else { return nil }
        let count = u16(eocd + 10)
        var p = u32(eocd + 16)
        for _ in 0..<count {
            guard p + 46 <= bytes.count, u32(p) == 0x02014B50 else { return nil }
            let method = u16(p + 10), csize = u32(p + 20), usize = u32(p + 24)
            let nlen = u16(p + 28), elen = u16(p + 30), clen = u16(p + 32), local = u32(p + 42)
            let name = String(decoding: bytes[(p + 46)..<(p + 46 + nlen)], as: UTF8.self)
            if name == wanted {
                guard local + 30 <= bytes.count else { return nil }
                let start = local + 30 + u16(local + 26) + u16(local + 28)
                guard start + csize <= bytes.count else { return nil }
                let raw = Data(bytes[start..<(start + csize)])
                if method == 0 { return raw }
                guard method == 8 else { return nil }
                var out = [UInt8](repeating: 0, count: usize)
                let n = raw.withUnsafeBytes { src in
                    compression_decode_buffer(&out, usize, src.bindMemory(to: UInt8.self).baseAddress!, csize, nil, COMPRESSION_ZLIB)
                }
                return n > 0 ? Data(out[0..<n]) : nil
            }
            p += 46 + nlen + elen + clen
        }
        return nil
    }
}

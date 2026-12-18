import UIKit
import WebKit

/// Word files are rendered by WebKit's built-in Office importer (the same engine Quick Look uses),
/// then printed page by page into a normal PDF with real, selectable text.
@MainActor
final class WebDocumentRenderer: NSObject, WKNavigationDelegate {
    let webView: WKWebView
    private var continuation: CheckedContinuation<Void, Error>?

    private override init() {
        let config = WKWebViewConfiguration()
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 595, height: 842), configuration: config)
        super.init()
        webView.navigationDelegate = self
    }

    /// The document as clean, reflowable HTML (images inlined, fixed layout stripped).
    static func html(for data: Data, ext: String) async throws -> String {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("document.\(ext)")
        try data.write(to: file)
        let renderer = WebDocumentRenderer()
        try await renderer.load(file, readAccess: folder)
        let tables: [[[[String]]]] = ext == "docx" ? DocxTables.extract(from: data) : []
        let script = #"""
        const root = document.body;
        if (!root) return '';
        // Body text size = the most common size, weighted by text length.
        const weights = {};
        const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
        while (walker.nextNode()) {
          const n = walker.currentNode, t = n.nodeValue.trim();
          if (!t || !n.parentElement || n.parentElement.closest('style')) continue;
          const px = Math.round(parseFloat(getComputedStyle(n.parentElement).fontSize));
          weights[px] = (weights[px] || 0) + t.length;
        }
        const base = +Object.keys(weights).sort((a, b) => weights[b] - weights[a])[0] || 16;
        const rel = px => px / base;
        const isBold = cs => (parseInt(cs.fontWeight) || 400) >= 600 || cs.fontWeight === 'bold';

        const els = Array.from(root.querySelectorAll('*')).filter(e => e.tagName !== 'STYLE');
        const info = els.map(e => {
          const cs = getComputedStyle(e);
          const st = [];
          const r = rel(parseFloat(cs.fontSize));
          if (!['P','DIV','LI','TD','TH','TR','TABLE','TBODY','UL','OL'].includes(e.tagName)) st.push('font-size:calc(var(--fs)*' + r.toFixed(2) + ')');
          if (isBold(cs) && !['P','DIV','TABLE','TR','TD','TH','UL','OL','LI','TBODY'].includes(e.tagName)) st.push('font-weight:700');
          if (cs.fontStyle === 'italic') st.push('font-style:italic');
          if ((cs.textDecorationLine || '').includes('underline')) st.push('text-decoration:underline');
          if (cs.verticalAlign === 'super' || cs.verticalAlign === 'sub') st.push('vertical-align:' + cs.verticalAlign + ';font-size:.75em');
          const block = ['P','DIV','LI','TD','TH'].includes(e.tagName);
          if (block && ['center','right','justify'].includes(cs.textAlign)) st.push('text-align:' + cs.textAlign);
          if (['P','LI'].includes(e.tagName)) {
            const ml = (parseFloat(cs.marginLeft) || 0) + (parseFloat(cs.paddingLeft) || 0);
            if (ml > 6) st.push('margin-left:' + Math.min(6, ml / base).toFixed(2) + 'em');
          }
          return { e, st, tag: e.tagName, size: r, bold: isBold(cs), text: e.textContent.trim() };
        });
        // Whole-paragraph bold / larger text becomes a heading, so Contents works.
        for (const i of info) {
          if (i.tag !== 'P' || !i.text || i.text.length > 140 || i.e.closest('td, th')) continue;
          const spans = Array.from(i.e.querySelectorAll('span'));
          const allBold = spans.length ? spans.every(s => !s.textContent.trim() || isBold(getComputedStyle(s))) : i.bold;
          const maxSize = Math.max(i.size, ...spans.map(s => rel(parseFloat(getComputedStyle(s).fontSize))));
          let level = 0;
          if (allBold && maxSize >= 1.45) level = 1; else if (allBold && maxSize >= 1.2) level = 2; else if (allBold && maxSize >= 0.98) level = 3;
          if (level) i.level = level;
        }
        for (const i of info) { i.e.setAttribute('style', i.st.join(';')); i.e.removeAttribute('class'); }
        for (const i of info) {
          if (!i.level) continue;
          const h = document.createElement('h' + i.level);
          h.setAttribute('style', (i.e.getAttribute('style') || '').replace(/font-size:[^;]+;?/, ''));
          while (i.e.firstChild) h.appendChild(i.e.firstChild);
          h.querySelectorAll('[style]').forEach(n => { n.style.removeProperty('font-size'); n.style.removeProperty('font-weight'); });
          i.e.replaceWith(h);
        }
        root.querySelectorAll('style, script, link, meta, base').forEach(n => n.remove());
        // Zero-width spacer spans only inflate line height.
        root.querySelectorAll('span').forEach(sp => {
          if (!sp.querySelector('img, br') && !sp.textContent.replace(/[\u200B]/g, '').length && sp.textContent.length) sp.remove();
        });
        // Keep a gap between list numbers / bullets and the text after them.
        root.querySelectorAll('p, li').forEach(p => {
          const marker = /^(\(?[0-9ivxlcdmIVXLCDM]{1,6}[.)]?|[a-zA-Z][.)]|•|–|-|·)$/;
          let atStart = true;
          Array.from(p.children).forEach(c => {
            if (c.tagName === 'BR') { atStart = true; return; }
            const t = c.textContent.replace(/[\u200B\s]/g, '');
            if (!t) return;
            if (atStart && c.tagName === 'SPAN' && marker.test(t)) c.style.marginRight = '.7em';
            atStart = !!c.querySelector('br') && c.lastChild && c.lastChild.tagName === 'BR';
          });
        });
        root.querySelectorAll('img').forEach(img => {
          try {
            const c = document.createElement('canvas');
            c.width = img.naturalWidth; c.height = img.naturalHeight;
            c.getContext('2d').drawImage(img, 0, 0);
            img.src = c.toDataURL('image/png');
          } catch (e) {}
          img.removeAttribute('width'); img.removeAttribute('height'); img.removeAttribute('style');
        });
        // Put real tables back where the importer flattened them into paragraphs.
        const clean = t => t.replace(/[\u200B\s]+/g, ' ').trim();
        for (const tbl of (tables || [])) {
          const flat = [];
          tbl.forEach(r => r.forEach(c => c.forEach(t => { if (clean(t)) flat.push(clean(t)); })));
          if (!flat.length) continue;
          const ps = Array.from(root.querySelectorAll('p')).filter(p => !p.closest('table'));
          const texts = ps.map(p => clean(p.textContent));
          const idx = ps.map((p, i) => i).filter(i => texts[i]);
          let hit = -1;
          for (let a = 0; a + flat.length <= idx.length && hit < 0; a++) {
            if (flat.every((t, k) => texts[idx[a + k]] === t)) hit = a;
          }
          if (hit < 0) continue;
          const first = ps[idx[hit]], last = ps[idx[hit + flat.length - 1]];
          const table = document.createElement('table');
          const body = document.createElement('tbody');
          tbl.forEach((r, ri) => {
            const tr = document.createElement('tr');
            r.forEach(c => {
              const td = document.createElement(ri === 0 ? 'th' : 'td');
              c.filter(t => clean(t)).forEach(t => { const p = document.createElement('p'); p.textContent = t; td.appendChild(p); });
              tr.appendChild(td);
            });
            body.appendChild(tr);
          });
          table.appendChild(body);
          // Remove the flattened paragraphs (including blanks in between), then insert.
          const range = document.createRange();
          range.setStartBefore(first); range.setEndAfter(last);
          range.deleteContents();
          range.insertNode(table);
        }
        root.querySelectorAll('table, td, th, tr').forEach(n => { ['width','height','border','bgcolor','color'].forEach(a => n.removeAttribute(a)); });
        return root.innerHTML;
        """#
        let result = try await renderer.webView.callAsyncJavaScript(script, arguments: ["tables": tables], contentWorld: .page)
        guard let body = result as? String, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let dump = (try? await renderer.webView.evaluateJavaScript("document.documentElement.outerHTML.slice(0, 1500) + ' || LEN=' + document.documentElement.outerHTML.length + ' bodyKids=' + (document.body ? document.body.children.length : -1) + ' iframes=' + document.querySelectorAll('iframe').length")) as? String
            try? dump?.write(to: AppPaths.documents.appendingPathComponent("debug-dump.txt"), atomically: true, encoding: .utf8)
            throw ConversionError.unreadable("the document is empty or unsupported")
        }
        return body
    }

    static func pdf(for data: Data, ext: String) async throws -> Data {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("document.\(ext)")
        try data.write(to: file)
        return try await WebDocumentRenderer().render(file, readAccess: folder)
    }

    private func render(_ file: URL, readAccess: URL) async throws -> Data {
        try await load(file, readAccess: readAccess)
        let length = (try? await webView.evaluateJavaScript("document.documentElement.innerText.length") as? Int) ?? 0
        guard length > 0 else { throw ConversionError.unreadable("the document is empty or unsupported") }
        return paginate()
    }

    private func load(_ file: URL, readAccess: URL) async throws {
        // The web view must be in a window for layout and printing to work.
        let host = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        webView.alpha = 0.01
        webView.isUserInteractionEnabled = false
        host?.insertSubview(webView, at: 0)

        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            continuation = c
            webView.loadFileURL(file, allowingReadAccessTo: readAccess)
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(40))
                self.finish(.failure(ConversionError.unreadable("timed out")))
            }
        }
        try await Task.sleep(for: .milliseconds(700))
    }

    private func paginate() -> Data {
        let paper = CGRect(x: 0, y: 0, width: 595.2, height: 841.8)
        let printable = paper.insetBy(dx: 42, dy: 54)
        let renderer = UIPrintPageRenderer()
        renderer.addPrintFormatter(webView.viewPrintFormatter(), startingAtPageAt: 0)
        renderer.setValue(NSValue(cgRect: paper), forKey: "paperRect")
        renderer.setValue(NSValue(cgRect: printable), forKey: "printableRect")

        let data = NSMutableData()
        UIGraphicsBeginPDFContextToData(data, paper, nil)
        for page in 0..<max(renderer.numberOfPages, 1) {
            UIGraphicsBeginPDFPage()
            renderer.drawPage(at: page, in: UIGraphicsGetPDFContextBounds())
        }
        UIGraphicsEndPDFContext()
        return data as Data
    }

    deinit { let v = webView; Task { @MainActor in v.removeFromSuperview() } }

    private func finish(_ result: Result<Void, Error>) {
        guard let c = continuation else { return }
        continuation = nil
        c.resume(with: result)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(.success(())) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(.failure(error)) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(.failure(error)) }
}

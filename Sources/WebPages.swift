import SwiftUI
import WebKit
import Observation

/// A web page saved as a local, readable snapshot. Highlights are anchored to the
/// snapshot's text, so they stay put even if the live page later changes or goes offline.
struct SavedPage: Codable, Identifiable, Hashable {
    var id: String
    var url: String
    var title: String
    var date: Date

    var host: String { URL(string: url)?.host?.replacingOccurrences(of: "www.", with: "") ?? url }
    var fileURL: URL { WebPageFiles.folder.appendingPathComponent("\(id).html") }
}

enum WebPageFiles {
    static var folder: URL {
        let dir = AppPaths.support.appendingPathComponent("WebPages", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

@Observable @MainActor
final class WebPageStore {
    private(set) var pages: [SavedPage] = []

    private var indexURL: URL { WebPageFiles.folder.appendingPathComponent("index.json") }

    init() {
        if let data = try? Data(contentsOf: indexURL),
           let list = try? JSONDecoder().decode([SavedPage].self, from: data) {
            pages = list.sorted { $0.date > $1.date }
        }
    }

    /// Downloads the page, keeps just its readable content, and saves it.
    func save(_ input: String) async throws -> SavedPage {
        let url = try WebPageImporter.normalize(input)
        let extracted = try await WebPageImporter.fetch(url)
        let id = UUID().uuidString.prefix(10).lowercased()
        let page = SavedPage(id: String(id), url: url.absoluteString, title: extracted.title, date: .now)
        try extracted.html.write(to: page.fileURL, atomically: true, encoding: .utf8)
        pages.insert(page, at: 0)
        persist()
        return page
    }

    func remove(_ page: SavedPage) {
        pages.removeAll { $0.id == page.id }
        try? FileManager.default.removeItem(at: page.fileURL)
        try? FileManager.default.removeItem(at: WebPageFiles.folder.appendingPathComponent("\(page.id).highlights.json"))
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(pages) { try? data.write(to: indexURL, options: .atomic) }
    }
}

enum WebPageImporter {
    static func normalize(_ input: String) throws -> URL {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ConversionError.unreadable("enter a web address") }
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, host.contains(".") else {
            throw ConversionError.unreadable("that doesn't look like a web address")
        }
        return url
    }

    @MainActor
    static func fetch(_ url: URL) async throws -> (title: String, html: String) {
        let loader = PageLoader()
        try await loader.load(url)
        let result = try await loader.webView.callAsyncJavaScript(extractScript, contentWorld: .page)
        guard let dict = result as? [String: Any], let html = dict["html"] as? String,
              html.trimmingCharacters(in: .whitespacesAndNewlines).count > 40 else {
            throw ConversionError.unreadable("no readable text was found on that page")
        }
        let title = (dict["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? url.host ?? "Web page"
        return (title, html)
    }

    private static let extractScript = #"""
    const abs = u => { try { return new URL(u, document.baseURI).href; } catch (e) { return ''; } };
    const meta = n => (document.querySelector('meta[property="' + n + '"]') || {}).content || '';
    const title = (meta('og:title') || (document.querySelector('h1') || {}).textContent || document.title || '').trim();

    // Pick the main content block.
    const len = e => (e.innerText || '').trim().length;
    let root = null;
    for (const sel of ['article', 'main', '[role=main]', '#content', '#main', '.post-content', '.entry-content', '.article-body']) {
      const c = Array.from(document.querySelectorAll(sel)).sort((a, b) => len(b) - len(a))[0];
      if (c && len(c) > 400) { root = c; break; }
    }
    if (!root) {
      let best = 0;
      document.querySelectorAll('div, section, td').forEach(e => {
        let score = 0;
        e.querySelectorAll(':scope > p').forEach(p => score += (p.innerText || '').length);
        if (score > best) { best = score; root = e; }
      });
    }
    root = root || document.body;

    const clone = root.cloneNode(true);
    clone.querySelectorAll('script, style, noscript, nav, aside, footer, form, iframe, svg, canvas, button, input, select, textarea, video, audio, object, embed, link, meta, [role=navigation], [role=banner], [role=complementary], [aria-hidden=true], [hidden]').forEach(n => n.remove());
    clone.querySelectorAll('img').forEach(img => {
      const src = img.getAttribute('src') && !img.getAttribute('src').startsWith('data:') ? img.getAttribute('src') : (img.dataset.src || img.dataset.lazySrc || img.getAttribute('src'));
      if (src) img.setAttribute('src', abs(src)); else img.remove();
    });
    clone.querySelectorAll('a[href]').forEach(a => a.setAttribute('href', abs(a.getAttribute('href'))));

    // Keep only attributes that matter for reading.
    const keep = new Set(['href', 'src', 'alt', 'colspan', 'rowspan']);
    clone.querySelectorAll('*').forEach(el => {
      Array.from(el.attributes).forEach(at => { if (!keep.has(at.name)) el.removeAttribute(at.name); });
    });
    // Drop empty wrappers and link-only clutter (menus, share bars).
    for (let pass = 0; pass < 3; pass++) {
      clone.querySelectorAll('div, span, p, li, ul, ol, section, header, figure').forEach(e => {
        if (!e.querySelector('img, table') && !(e.textContent || '').trim()) e.remove();
      });
    }
    clone.querySelectorAll('ul, ol, div').forEach(e => {
      const text = (e.textContent || '').trim().length;
      const linkText = Array.from(e.querySelectorAll('a')).reduce((n, a) => n + (a.textContent || '').trim().length, 0);
      if (text > 0 && text < 400 && linkText / text > 0.85 && !e.querySelector('p')) e.remove();
    });
    let html = clone.innerHTML;
    if (title && !clone.querySelector('h1')) html = '<h1>' + title.replace(/[<>&]/g, '') + '</h1>' + html;
    return { title, html };
    """#
}

/// Loads a live page in a hidden web view so scripts can run before we read it.
@MainActor
private final class PageLoader: NSObject, WKNavigationDelegate {
    let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 768))
    private var continuation: CheckedContinuation<Void, Error>?

    func load(_ url: URL) async throws {
        webView.navigationDelegate = self
        let host = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
        webView.alpha = 0.01
        webView.isUserInteractionEnabled = false
        host?.insertSubview(webView, at: 0)
        defer { webView.removeFromSuperview() }

        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            continuation = c
            webView.load(URLRequest(url: url, timeoutInterval: 30))
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(35))
                self.finish(.failure(ConversionError.unreadable("the page took too long to load")))
            }
        }
        try await Task.sleep(for: .milliseconds(1200))
    }

    private func finish(_ result: Result<Void, Error>) {
        guard let c = continuation else { return }
        continuation = nil
        c.resume(with: result)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(.success(())) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(.failure(error)) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(.failure(ConversionError.unreadable(error.localizedDescription)))
    }
}

// MARK: - Library list

struct WebPagesView: View {
    @Environment(WebPageStore.self) private var pages
    @Environment(AppState.self) private var app
    let onAdd: () -> Void

    var body: some View {
        Group {
            if pages.pages.isEmpty {
                ContentUnavailableView {
                    Label("No saved web pages", systemImage: "globe")
                } description: {
                    Text("Save a page to read it like a document: resize the text, highlight it, and keep your highlights.")
                } actions: {
                    Button("Save a Web Page", action: onAdd).buttonStyle(.borderedProminent)
                }
            } else {
                List {
                    ForEach(pages.pages) { page in
                        Button { app.openWeb(page) } label: {
                            HStack(spacing: 14) {
                                Image(systemName: "globe").font(.title3).foregroundStyle(Theme.accent).frame(width: 34)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(page.title).font(Theme.serif(.headline)).foregroundStyle(Theme.ink).lineLimit(2)
                                    Text("\(page.host) · \(page.date.formatted(date: .abbreviated, time: .omitted))")
                                        .font(.caption).foregroundStyle(Theme.subtle)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .swipeActions { Button(role: .destructive) { pages.remove(page) } label: { Label("Delete", systemImage: "trash") } }
                    }
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle("Web Pages")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(action: onAdd) { Label("Save a Web Page", systemImage: "plus") }
            }
        }
        .background(Theme.paper)
    }
}

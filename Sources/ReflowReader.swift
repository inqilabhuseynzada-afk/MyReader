import SwiftUI
import WebKit
import Observation

struct ReflowHighlight: Codable, Identifiable, Hashable {
    var id: String
    var start: Int
    var end: Int
    var color: String
    var text: String
    var hlColor: HighlightColor { HighlightColor(rawValue: color) ?? .yellow }
}

struct ReflowMatch: Identifiable, Hashable, Decodable {
    var id: Int { start }
    let start: Int
    let end: Int
    let snippet: String
}

struct ReflowHeading: Identifiable, Hashable, Decodable {
    var id: Int { i }
    let i: Int
    let level: Int
    let text: String
}

enum ReflowTheme: String, CaseIterable { case paper, sepia, dark }
enum ReflowPanel: String, CaseIterable, Identifiable {
    case search = "Search", contents = "Contents", highlights = "Highlights"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .search: "magnifyingglass"
        case .contents: "list.bullet.indent"
        case .highlights: "highlighter"
        }
    }
}

private final class ReaderBridge: NSObject, WKScriptMessageHandler {
    weak var model: ReflowModel?
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let dict = message.body as? [String: Any] else { return }
        MainActor.assumeIsolated { model?.handle(dict) }
    }
}

@Observable @MainActor
final class ReflowModel: Identifiable {
    enum LoadState: Equatable { case loading, ready, failed(String) }

    let id = UUID()
    let sourceURL: URL
    let title: String
    var state: LoadState = .loading
    var tool: Tool = .hand
    var color: HighlightColor = .yellow
    var highlights: [ReflowHighlight] = []
    var canUndo = false
    var panelOpen = false
    var panelTab: ReflowPanel = .highlights
    var chromeVisible = true
    var theme: ReflowTheme
    var fontSize: Double
    var toast: String?
    var searchText = ""
    var matches: [ReflowMatch] = []
    var headings: [ReflowHeading] = []

    @ObservationIgnored let webView: WKWebView
    @ObservationIgnored private let bridge = ReaderBridge()
    @ObservationIgnored private let store: LibraryStore
    @ObservationIgnored private let ownsScope: Bool
    @ObservationIgnored private var key = ""
    @ObservationIgnored private let webPage: SavedPage?
    @ObservationIgnored private var undoStack: [(added: Bool, items: [ReflowHighlight])] = []
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    convenience init(page: SavedPage, store: LibraryStore) {
        self.init(url: page.fileURL, store: store, ownsScope: false, page: page)
    }

    init(url: URL, store: LibraryStore, ownsScope: Bool, page: SavedPage? = nil) {
        self.sourceURL = url
        self.store = store
        self.ownsScope = ownsScope
        self.webPage = page
        self.title = page?.title ?? url.deletingPathExtension().lastPathComponent
        let defaults = UserDefaults.standard
        self.theme = ReflowTheme(rawValue: defaults.string(forKey: "reflow.theme") ?? "") ?? .paper
        let saved = defaults.double(forKey: "reflow.font")
        self.fontSize = saved > 0 ? saved : 19

        let config = WKWebViewConfiguration()
        webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        bridge.model = self
        config.userContentController.add(bridge, name: "reader")
    }

    // MARK: Load

    func load() async {
        do {
            let body: String, key: String
            if let page = webPage {
                body = try String(contentsOf: page.fileURL, encoding: .utf8)
                key = page.id
            } else {
                (body, key) = try await DocumentConverter.reflowHTML(for: sourceURL)
            }
            self.key = key
            highlights = loadHighlights()
            let initial = Init(theme: theme.rawValue, color: color.rawValue, font: fontSize,
                               highlights: highlights, scroll: scrollRatio)
            let json = String(decoding: try JSONEncoder().encode(initial), as: UTF8.self)
            webView.loadHTMLString(ReflowPage.html(body: body, initJSON: json), baseURL: nil)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private struct Init: Encodable {
        let theme: String, color: String, font: Double
        let highlights: [ReflowHighlight]
        let scroll: Double
    }

    private var scrollKey: String { "reflow.scroll.\(key)" }
    private var scrollRatio: Double { UserDefaults.standard.double(forKey: scrollKey) }

    func close() {
        saveTask?.cancel()
        persistHighlights()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "reader")
        if ownsScope { sourceURL.stopAccessingSecurityScopedResource() }
    }

    // MARK: Messages from the page

    func handle(_ message: [String: Any]) {
        switch message["t"] as? String {
        case "ready":
            state = .ready
            refreshHeadings()
        case "add":
            if let dict = message["h"] as? [String: Any],
               let data = try? JSONSerialization.data(withJSONObject: dict),
               let h = try? JSONDecoder().decode(ReflowHighlight.self, from: data) {
                highlights.append(h)
                highlights.sort { $0.start < $1.start }
                undoStack.append((true, [h]))
                canUndo = true
                changed()
            }
        case "remove":
            if let id = message["id"] as? String, let h = highlights.first(where: { $0.id == id }) {
                highlights.removeAll { $0.id == id }
                undoStack.append((false, [h]))
                canUndo = true
                changed()
            }
        case "font":
            if let v = message["v"] as? Double {
                fontSize = v
                UserDefaults.standard.set(v, forKey: "reflow.font")
            }
        case "scroll":
            if let v = message["v"] as? Double { UserDefaults.standard.set(v, forKey: scrollKey) }
        case "hint":
            if let v = message["v"] as? String { showToast(v) }
        default: break
        }
    }

    // MARK: Controls

    func setTool(_ new: Tool) {
        tool = new
        let mode = new == .highlight ? "highlight" : (new == .eraser ? "erase" : "read")
        webView.evaluateJavaScript("reader.setMode('\(mode)')")
    }

    func setColor(_ c: HighlightColor) {
        color = c
        webView.evaluateJavaScript("reader.setColor('\(c.rawValue)')")
    }

    func setTheme(_ t: ReflowTheme) {
        theme = t
        UserDefaults.standard.set(t.rawValue, forKey: "reflow.theme")
        webView.evaluateJavaScript("reader.setTheme('\(t.rawValue)')")
    }

    func setFontSize(_ v: Double) {
        fontSize = min(46, max(13, v.rounded()))
        UserDefaults.standard.set(fontSize, forKey: "reflow.font")
        webView.evaluateJavaScript("reader.setFont(\(fontSize))")
    }

    func bumpFont(_ delta: Double) {
        fontSize = min(46, max(13, fontSize + delta))
        UserDefaults.standard.set(fontSize, forKey: "reflow.font")
        webView.evaluateJavaScript("reader.setFont(\(fontSize))")
    }

    func openPanel(_ tab: ReflowPanel) {
        if panelOpen && panelTab == tab { panelOpen = false } else { panelTab = tab; panelOpen = true }
    }

    func toggleChrome() { withAnimation(.easeInOut(duration: 0.2)) { chromeVisible.toggle() } }

    func jump(to h: ReflowHighlight) { webView.evaluateJavaScript("reader.jump('\(h.id)')") }

    func jump(to heading: ReflowHeading) { webView.evaluateJavaScript("reader.jumpHeading(\(heading.i))") }

    func show(_ m: ReflowMatch) { webView.evaluateJavaScript("reader.show(\(m.start), \(m.end))") }

    func delete(_ h: ReflowHighlight) {
        webView.evaluateJavaScript("reader.remove('\(h.id)')")
        highlights.removeAll { $0.id == h.id }
        undoStack.append((false, [h]))
        canUndo = true
        changed()
    }

    func undo() {
        guard let action = undoStack.popLast() else { return }
        for h in action.items {
            if action.added {
                webView.evaluateJavaScript("reader.remove('\(h.id)')")
                highlights.removeAll { $0.id == h.id }
            } else {
                if let data = try? JSONEncoder().encode(h), let json = String(data: data, encoding: .utf8) {
                    webView.evaluateJavaScript("reader.add(\(json))")
                }
                highlights.append(h)
            }
        }
        highlights.sort { $0.start < $1.start }
        canUndo = !undoStack.isEmpty
        changed()
    }

    func runSearch() {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let escaped = q.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        webView.evaluateJavaScript("reader.search('\(escaped)')") { [weak self] result, _ in
            guard let self, let json = result as? String, let data = json.data(using: .utf8) else { return }
            MainActor.assumeIsolated {
                self.matches = (try? JSONDecoder().decode([ReflowMatch].self, from: data)) ?? []
            }
        }
    }

    private func refreshHeadings() {
        webView.evaluateJavaScript("reader.headings()") { [weak self] result, _ in
            guard let self, let json = result as? String, let data = json.data(using: .utf8) else { return }
            MainActor.assumeIsolated {
                self.headings = (try? JSONDecoder().decode([ReflowHeading].self, from: data)) ?? []
            }
        }
    }

    var isWeb: Bool { webPage != nil }
    var webHost: String { webPage?.host ?? "" }

    var exportText: String {
        "\(title)\n\(webPage?.url ?? "")\n\n" + highlights.map { "• \($0.text)" }.joined(separator: "\n\n")
    }

    // MARK: Persistence

    private var highlightsURL: URL { DocumentConverter.supportDir.appendingPathComponent("\(key).highlights.json") }

    private func loadHighlights() -> [ReflowHighlight] {
        guard let data = try? Data(contentsOf: highlightsURL) else { return [] }
        return (try? JSONDecoder().decode([ReflowHighlight].self, from: data)) ?? []
    }

    private func persistHighlights() {
        guard !key.isEmpty, let data = try? JSONEncoder().encode(highlights) else { return }
        try? data.write(to: highlightsURL, options: .atomic)
    }

    private func changed() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(0.5))
            guard !Task.isCancelled else { return }
            self?.persistHighlights()
        }
    }

    func showToast(_ text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.4))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }
}

// MARK: - Views

struct ReflowWebView: UIViewRepresentable {
    let model: ReflowModel
    func makeUIView(context: Context) -> WKWebView { model.webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
}

struct ReflowReaderView: View {
    @Bindable var model: ReflowModel
    @Environment(AppState.self) private var app
    @State private var showText = false

    private var pageBackground: Color {
        switch model.theme {
        case .paper: Color(hex: 0xF4F0E6)
        case .sepia: Color(hex: 0xF1E5C8)
        case .dark: Color(hex: 0x14161B)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if model.chromeVisible { topBar.transition(.move(edge: .top).combined(with: .opacity)) }
            ZStack {
                pageBackground
                ReflowWebView(model: model)
                if model.state == .loading {
                    VStack(spacing: 14) {
                        ProgressView().controlSize(.large)
                        Text("Preparing document…").font(Theme.serif(.callout, weight: .regular)).foregroundStyle(Theme.subtle)
                    }
                }
                if case .failed(let message) = model.state {
                    ContentUnavailableView {
                        Label("Couldn't open this file", systemImage: "exclamationmark.triangle")
                    } description: { Text(message) } actions: {
                        Button("Back to Library") { app.close() }.buttonStyle(.borderedProminent)
                    }
                }
                VStack {
                    Spacer()
                    if model.chromeVisible, model.state == .ready { palette.padding(.bottom, 18) }
                }
                if !model.chromeVisible { focusExit }
            }
        }
        .background(Theme.paper.ignoresSafeArea())
        .inspector(isPresented: $model.panelOpen) {
            ReflowPanelView(model: model).inspectorColumnWidth(min: 320, ideal: 380, max: 480)
        }
        .overlay(alignment: .top) {
            if let text = model.toast {
                Text(text).font(.subheadline)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.thinMaterial, in: Capsule())
                    .padding(.top, model.chromeVisible ? 70 : 20)
            }
        }
        .statusBarHidden(!model.chromeVisible)
        .task { await model.load() }
        .tint(Theme.accent)
    }

    private var topBar: some View {
        HStack(spacing: 6) {
            Button { app.close() } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.backward").font(.system(size: 17, weight: .semibold))
                    Text("Library").font(.system(size: 17))
                }
                .padding(.horizontal, 10).frame(height: 44)
            }
            Spacer(minLength: 8)
            VStack(spacing: 2) {
                Text(model.title).font(Theme.serif(.headline)).foregroundStyle(Theme.ink).lineLimit(1)
                Text(model.isWeb ? model.webHost : "Reflowable text").font(.caption).foregroundStyle(Theme.subtle)
            }
            .frame(maxWidth: 460)
            Spacer(minLength: 8)
            HStack(spacing: 0) {
                barButton("magnifyingglass", model.panelOpen && model.panelTab == .search) { model.openPanel(.search) }
                barButton("list.bullet.indent", model.panelOpen && model.panelTab == .contents) { model.openPanel(.contents) }
                barButton("highlighter", model.panelOpen && model.panelTab == .highlights) { model.openPanel(.highlights) }
                barButton("textformat.size", showText) { showText.toggle() }
                    .popover(isPresented: $showText, arrowEdge: .top) { textPopover }
                barButton("arrow.up.left.and.arrow.down.right", false) { model.toggleChrome() }
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 56)
        .background(Theme.paper)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 0.5) }
    }

    private var textPopover: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Text size").font(Theme.serif(.headline))
            HStack(spacing: 12) {
                Image(systemName: "textformat.size.smaller")
                Slider(value: Binding(get: { model.fontSize }, set: { model.setFontSize($0) }), in: 13...46, step: 1)
                Image(systemName: "textformat.size.larger")
            }
            Picker("Theme", selection: Binding(get: { model.theme }, set: { model.setTheme($0) })) {
                Text("Paper").tag(ReflowTheme.paper)
                Text("Sepia").tag(ReflowTheme.sepia)
                Text("Night").tag(ReflowTheme.dark)
            }
            .pickerStyle(.segmented)
        }
        .padding(20)
        .frame(width: 320)
        .presentationCompactAdaptation(.popover)
    }

    private func barButton(_ symbol: String, _ active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 18)).frame(width: 44, height: 44)
                .background(active ? Theme.accent.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private var palette: some View {
        HStack(spacing: 8) {
            toolButton(.hand, "hand.draw")
            toolButton(.highlight, "highlighter")
            toolButton(.eraser, "eraser")
            if model.tool == .highlight {
                Rectangle().fill(Theme.hairline).frame(width: 1, height: 26)
                ForEach(HighlightColor.allCases) { c in
                    Button { model.setColor(c) } label: {
                        Circle().fill(c.color).frame(width: 30, height: 30)
                            .overlay(Circle().strokeBorder(.white.opacity(0.9), lineWidth: model.color == c ? 3 : 0))
                            .overlay(Circle().strokeBorder(.black.opacity(0.15), lineWidth: 1))
                            .scaleEffect(model.color == c ? 1.12 : 1)
                            .frame(width: 40, height: 44)
                    }
                }
            }
            Rectangle().fill(Theme.hairline).frame(width: 1, height: 26)
            Button { model.undo() } label: {
                Image(systemName: "arrow.uturn.backward").font(.system(size: 18, weight: .medium)).frame(width: 44, height: 44)
            }
            .disabled(!model.canUndo)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
        .animation(.snappy(duration: 0.2), value: model.tool)
    }

    private func toolButton(_ tool: Tool, _ symbol: String) -> some View {
        let selected = model.tool == tool
        return Button { model.setTool(tool) } label: {
            Image(systemName: symbol).font(.system(size: 19, weight: .medium))
                .foregroundStyle(selected ? Color.white : Theme.ink)
                .frame(width: 48, height: 44)
                .background(selected ? Theme.accent : .clear, in: Capsule())
        }
    }

    private var focusExit: some View {
        VStack {
            HStack {
                Spacer()
                Button { model.toggleChrome() } label: {
                    Image(systemName: "arrow.down.right.and.arrow.up.left").font(.system(size: 16, weight: .medium))
                        .frame(width: 44, height: 44).background(.regularMaterial, in: Circle())
                }
                .padding(14)
            }
            Spacer()
        }
    }
}

private extension Color {
    init(hex: UInt32) { self.init(uiColor: UIColor(hex: hex)) }
}

struct ReflowPanelView: View {
    @Bindable var model: ReflowModel

    var body: some View {
        VStack(spacing: 0) {
            Picker("Panel", selection: $model.panelTab) {
                ForEach(ReflowPanel.allCases) { Label($0.rawValue, systemImage: $0.icon).tag($0) }
            }
            .pickerStyle(.segmented).labelStyle(.iconOnly).padding(12)

            Text(model.panelTab.rawValue).font(Theme.serif(.title3))
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.bottom, 8)

            switch model.panelTab {
            case .search: search
            case .contents: contents
            case .highlights: highlightList
            }
        }
        .background(Theme.paper)
    }

    private var search: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.subtle)
                TextField("Find in document", text: $model.searchText)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .submitLabel(.search).onSubmit { model.runSearch() }
            }
            .padding(12).background(Theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding(.horizontal, 12).padding(.bottom, 8)

            if model.matches.isEmpty {
                Spacer()
                Text(model.searchText.isEmpty ? "Type a word or phrase, then press search." : "No matches.")
                    .font(.subheadline).foregroundStyle(Theme.subtle).padding()
                Spacer()
            } else {
                List(model.matches) { m in
                    Button { model.show(m) } label: {
                        Text(m.snippet).font(Theme.serif(.subheadline, weight: .regular)).foregroundStyle(Theme.ink).lineLimit(3)
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    @ViewBuilder private var contents: some View {
        if model.headings.isEmpty {
            ContentUnavailableView("No headings", systemImage: "list.bullet.indent",
                                   description: Text("This document has no chapter headings. Use Search to move around."))
        } else {
            List(model.headings) { h in
                Button { model.jump(to: h) } label: {
                    Text(h.text)
                        .font(Theme.serif(.subheadline, weight: h.level <= 2 ? .semibold : .regular))
                        .foregroundStyle(Theme.ink)
                        .padding(.leading, CGFloat(max(0, h.level - 1)) * 14)
                }
            }
            .listStyle(.plain)
        }
    }

    @ViewBuilder private var highlightList: some View {
        if model.highlights.isEmpty {
            ContentUnavailableView("No highlights yet", systemImage: "highlighter",
                                   description: Text("Pick the highlighter below and drag over text."))
        } else {
            VStack(spacing: 0) {
                List {
                    ForEach(model.highlights) { h in
                        Button { model.jump(to: h) } label: {
                            HStack(alignment: .top, spacing: 12) {
                                RoundedRectangle(cornerRadius: 2).fill(h.hlColor.color).frame(width: 5)
                                Text(h.text).font(Theme.serif(.subheadline, weight: .regular))
                                    .foregroundStyle(Theme.ink).lineLimit(5)
                            }
                        }
                        .swipeActions { Button(role: .destructive) { model.delete(h) } label: { Label("Delete", systemImage: "trash") } }
                    }
                }
                .listStyle(.plain)
                ShareLink(item: model.exportText) {
                    Label("Export \(model.highlights.count) highlights", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent).padding(12)
            }
        }
    }
}

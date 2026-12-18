import SwiftUI
import PDFKit
import Observation

enum Tool { case hand, highlight, eraser }

enum PanelTab: String, CaseIterable, Identifiable {
    case search = "Search", contents = "Contents", highlights = "Highlights", pages = "Pages"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .search: "magnifyingglass"
        case .contents: "list.bullet.indent"
        case .highlights: "highlighter"
        case .pages: "square.grid.2x2"
        }
    }
}

struct HighlightItem: Identifiable {
    let id = UUID()
    let page: PDFPage
    let pageIndex: Int
    let annotation: PDFAnnotation
    let text: String
    let color: HighlightColor
}

struct SearchHit: Identifiable {
    let id = UUID()
    let selection: PDFSelection
    let pageIndex: Int
    let snippet: String
}

struct OutlineRow: Identifiable {
    let id = UUID()
    let label: String
    let depth: Int
    let pageIndex: Int?
    let destination: PDFDestination?
}

private enum UndoAction {
    case added([(PDFPage, PDFAnnotation)])
    case removed([(PDFPage, PDFAnnotation)])
}

private final class FindDelegate: NSObject, PDFDocumentDelegate {
    var onMatch: ((PDFSelection) -> Void)?
    var onEnd: (() -> Void)?
    func didMatchString(_ instance: PDFSelection) { onMatch?(instance) }
    func documentDidEndDocumentFind(_ notification: Notification) { onEnd?() }
}

@Observable @MainActor
final class ReaderModel: Identifiable {
    enum LoadState: Equatable { case loading, locked, ready, failed(String) }

    let id = UUID()
    let sourceURL: URL
    let title: String
    var sourceNote: String?

    var state: LoadState = .loading
    var tool: Tool = .hand
    var color: HighlightColor = .yellow
    var currentPage = 1
    var pageCount = 0
    var chromeVisible = true
    var nightMode = false
    var panelOpen = false
    var panelTab: PanelTab = .highlights
    var highlights: [HighlightItem] = []
    var outline: [OutlineRow] = []
    var searchText = ""
    var hits: [SearchHit] = []
    var isSearching = false
    var canUndo = false
    var toast: String?
    var saveStatus: String?
    var passwordWrong = false
    var shareURL: URL?

    @ObservationIgnored let pdfView = PDFView()
    @ObservationIgnored private let store: LibraryStore
    @ObservationIgnored private let ownsScope: Bool
    @ObservationIgnored private var document: PDFDocument?
    @ObservationIgnored private var pdfURL: URL?
    @ObservationIgnored private var undoStack: [UndoAction] = []
    @ObservationIgnored private var textCache: [ObjectIdentifier: String] = [:]
    @ObservationIgnored private var dirty = false
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var pageObserver: NSObjectProtocol?
    @ObservationIgnored private let findDelegate = FindDelegate()

    // current stroke
    @ObservationIgnored private var strokePage: PDFPage?
    @ObservationIgnored private var strokeAnchor = CGPoint.zero
    @ObservationIgnored private var previewSelection: PDFSelection?
    @ObservationIgnored private var strokeRemoved: [(PDFPage, PDFAnnotation)] = []

    private static let highlightAlpha: CGFloat = 0.6

    init(url: URL, store: LibraryStore, ownsScope: Bool) {
        self.sourceURL = url
        self.store = store
        self.ownsScope = ownsScope
        self.title = url.deletingPathExtension().lastPathComponent
    }

    // MARK: - Loading

    func load() async {
        guard document == nil else { return }
        do {
            var target = sourceURL
            let kind = DocumentKind(url: sourceURL)
            if kind != .pdf {
                target = try await DocumentConverter.convertedPDF(for: sourceURL)
                sourceNote = "Converted from \(sourceURL.pathExtension.uppercased()) · highlights are saved in the app"
            }
            pdfURL = target
            shareURL = target
            let readURL = target
            let data = try await Task.detached { try FileIO.coordinatedData(at: readURL) }.value
            guard let doc = PDFDocument(data: data) else { throw ConversionError.unreadable("not a valid PDF") }
            document = doc
            if doc.isLocked { state = .locked } else { finishLoading(doc) }
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func unlock(_ password: String) {
        guard let doc = document else { return }
        if doc.unlock(withPassword: password) {
            passwordWrong = false
            finishLoading(doc)
        } else {
            passwordWrong = true
        }
    }

    private func finishLoading(_ doc: PDFDocument) {
        pdfView.document = doc
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.displaysPageBreaks = true
        pdfView.autoScales = true
        pdfView.backgroundColor = Theme.readerBackground
        pdfView.maxScaleFactor = 6
        pdfView.minScaleFactor = max(pdfView.scaleFactorForSizeToFit * 0.5, 0.2)

        pageCount = doc.pageCount
        buildOutline(doc)
        refreshHighlights()

        let saved = store.savedPage(for: sourceURL)
        let startIndex = (saved > 0 && saved < doc.pageCount) ? saved : 0
        currentPage = startIndex + 1
        if let page = doc.page(at: startIndex) {
            DispatchQueue.main.async {
                self.pdfView.layoutDocumentView()
                self.pdfView.go(to: page)
            }
        }

        pageObserver = NotificationCenter.default.addObserver(
            forName: .PDFViewPageChanged, object: pdfView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.pageChanged() }
        }
        doc.delegate = findDelegate
        state = .ready
    }

    private func pageChanged() {
        guard let doc = document, let page = pdfView.currentPage else { return }
        let index = doc.index(for: page)
        currentPage = index + 1
        store.setSavedPage(index, for: sourceURL)
    }

    func close() {
        saveTask?.cancel()
        save()
        if let pageObserver { NotificationCenter.default.removeObserver(pageObserver) }
        pageObserver = nil
        document?.cancelFindString()
        if ownsScope { sourceURL.stopAccessingSecurityScopedResource() }
    }

    // MARK: - Navigation

    func goToPage(_ number: Int) {
        guard let doc = document, number >= 1, number <= doc.pageCount, let page = doc.page(at: number - 1) else { return }
        pdfView.go(to: page)
    }

    func jump(to item: HighlightItem) {
        pdfView.go(to: item.annotation.bounds.insetBy(dx: -40, dy: -90), on: item.page)
    }

    func jump(to row: OutlineRow) {
        if let destination = row.destination { pdfView.go(to: destination) }
    }

    func jump(to hit: SearchHit) {
        pdfView.setCurrentSelection(hit.selection, animate: true)
        pdfView.go(to: hit.selection)
    }

    func toggleChrome() {
        withAnimation(.easeInOut(duration: 0.2)) { chromeVisible.toggle() }
    }

    func openPanel(_ tab: PanelTab) {
        if panelOpen && panelTab == tab {
            panelOpen = false
        } else {
            panelTab = tab
            panelOpen = true
        }
    }

    // MARK: - Highlighting (text only)

    func strokeBegan(at point: CGPoint) {
        guard let page = pdfView.page(for: point, nearest: true) else { return }
        strokePage = page
        strokeAnchor = pdfView.convert(point, to: page)
        previewSelection = nil
        strokeRemoved = []
    }

    func strokeMoved(to point: CGPoint) {
        switch tool {
        case .highlight:
            guard let selection = selection(to: point) else { return }
            selection.color = color.uiColor.withAlphaComponent(0.4)
            pdfView.highlightedSelections = [selection]
            previewSelection = selection
        case .eraser:
            erase(at: point)
        case .hand:
            break
        }
    }

    func strokeEnded(at point: CGPoint) {
        strokeMoved(to: point)
        switch tool {
        case .highlight:
            let selection = previewSelection
            pdfView.highlightedSelections = nil
            previewSelection = nil
            if let selection, !commitHighlight(selection) { warnIfNoText() }
        case .eraser:
            finishErase()
        case .hand:
            break
        }
        strokePage = nil
    }

    func strokeCancelled() {
        pdfView.highlightedSelections = nil
        previewSelection = nil
        finishErase()
        strokePage = nil
    }

    func tapped(at point: CGPoint) {
        switch tool {
        case .highlight:
            guard let page = pdfView.page(for: point, nearest: false) else { return }
            let pagePoint = pdfView.convert(point, to: page)
            if let word = page.selectionForWord(at: pagePoint), commitHighlight(word) { return }
            strokePage = page
            warnIfNoText()
            strokePage = nil
        case .eraser:
            strokeRemoved = []
            erase(at: point)
            finishErase()
        case .hand:
            break
        }
    }

    private func warnIfNoText() {
        guard let page = strokePage else { return }
        if (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            showToast("This page has no selectable text — it looks like a scan.")
        }
    }

    /// Text between the touch-down point and the current point, in reading order, across pages if needed.
    private func selection(to point: CGPoint) -> PDFSelection? {
        guard let doc = document, let startPage = strokePage else { return nil }
        let endPage = pdfView.page(for: point, nearest: true) ?? startPage
        let endPoint = pdfView.convert(point, to: endPage)
        let startIndex = doc.index(for: startPage)
        let endIndex = doc.index(for: endPage)

        if startIndex == endIndex {
            return startPage.selection(from: strokeAnchor, to: endPoint)
        }

        let forward = endIndex > startIndex
        let (firstPage, firstPoint, lastPage, lastPoint) = forward
            ? (startPage, strokeAnchor, endPage, endPoint)
            : (endPage, endPoint, startPage, strokeAnchor)
        let firstIndex = min(startIndex, endIndex)
        let lastIndex = max(startIndex, endIndex)

        let firstBox = firstPage.bounds(for: .cropBox)
        let lastBox = lastPage.bounds(for: .cropBox)
        let result = firstPage.selection(from: firstPoint, to: CGPoint(x: firstBox.maxX, y: firstBox.minY))
        let tail = lastPage.selection(from: CGPoint(x: lastBox.minX, y: lastBox.maxY), to: lastPoint)
        if let tail { result?.add(tail) }
        if lastIndex - firstIndex > 1 {
            for i in (firstIndex + 1)..<min(lastIndex, firstIndex + 40) {
                if let page = doc.page(at: i), let whole = page.selection(for: page.bounds(for: .cropBox)) {
                    result?.add(whole)
                }
            }
        }
        return result ?? tail
    }

    @discardableResult
    private func commitHighlight(_ selection: PDFSelection) -> Bool {
        var rects: [PDFPage: [CGRect]] = [:]
        for line in selection.selectionsByLine() {
            for page in line.pages {
                let rect = line.bounds(for: page)
                guard rect.width > 2, rect.height > 2 else { continue }
                rects[page, default: []].append(rect)
            }
        }
        guard let doc = document, !rects.isEmpty else { return false }

        var made: [(PDFPage, PDFAnnotation)] = []
        for page in rects.keys.sorted(by: { doc.index(for: $0) < doc.index(for: $1) }) {
            guard let lineRects = rects[page] else { continue }
            let union = lineRects.dropFirst().reduce(lineRects[0]) { $0.union($1) }
            let annotation = PDFAnnotation(bounds: union, forType: .highlight, withProperties: nil)
            annotation.color = color.uiColor.withAlphaComponent(Self.highlightAlpha)
            annotation.quadrilateralPoints = lineRects.flatMap { r -> [NSValue] in
                let l = r.minX - union.minX, rr = r.maxX - union.minX
                let b = r.minY - union.minY, t = r.maxY - union.minY
                return [NSValue(cgPoint: CGPoint(x: l, y: t)), NSValue(cgPoint: CGPoint(x: rr, y: t)),
                        NSValue(cgPoint: CGPoint(x: l, y: b)), NSValue(cgPoint: CGPoint(x: rr, y: b))]
            }
            page.addAnnotation(annotation)
            pdfView.annotationsChanged(on: page)
            made.append((page, annotation))
        }
        undoStack.append(.added(made))
        canUndo = true
        changed()
        return true
    }

    // MARK: - Eraser & undo

    private func erase(at point: CGPoint) {
        guard let page = pdfView.page(for: point, nearest: false) else { return }
        let pagePoint = pdfView.convert(point, to: page)
        for annotation in page.annotations where Self.isHighlight(annotation) && Self.hit(annotation, at: pagePoint) {
            page.removeAnnotation(annotation)
            pdfView.annotationsChanged(on: page)
            strokeRemoved.append((page, annotation))
        }
    }

    private func finishErase() {
        guard !strokeRemoved.isEmpty else { return }
        undoStack.append(.removed(strokeRemoved))
        strokeRemoved = []
        canUndo = true
        changed()
    }

    func undo() {
        guard let action = undoStack.popLast() else { return }
        switch action {
        case .added(let items):
            for (page, annotation) in items {
                page.removeAnnotation(annotation)
                pdfView.annotationsChanged(on: page)
            }
        case .removed(let items):
            for (page, annotation) in items {
                page.addAnnotation(annotation)
                pdfView.annotationsChanged(on: page)
            }
        }
        canUndo = !undoStack.isEmpty
        changed()
    }

    func delete(_ item: HighlightItem) {
        item.page.removeAnnotation(item.annotation)
        pdfView.annotationsChanged(on: item.page)
        undoStack.append(.removed([(item.page, item.annotation)]))
        canUndo = true
        changed()
    }

    private static func isHighlight(_ annotation: PDFAnnotation) -> Bool {
        (annotation.type ?? "").lowercased().contains("highlight")
    }

    private static func hit(_ annotation: PDFAnnotation, at point: CGPoint) -> Bool {
        let bounds = annotation.bounds
        guard bounds.insetBy(dx: -6, dy: -6).contains(point) else { return false }
        guard let quads = annotation.quadrilateralPoints, quads.count >= 4 else { return true }
        for i in stride(from: 0, to: quads.count - 3, by: 4) {
            let pts = quads[i..<(i + 4)].map(\.cgPointValue)
            let xs = pts.map(\.x), ys = pts.map(\.y)
            guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else { continue }
            let rect = CGRect(x: bounds.minX + minX, y: bounds.minY + minY, width: maxX - minX, height: maxY - minY)
            if rect.insetBy(dx: -3, dy: -3).contains(point) { return true }
        }
        return false
    }

    // MARK: - Highlight list

    func refreshHighlights() {
        guard let doc = document else { return }
        var items: [HighlightItem] = []
        for index in 0..<doc.pageCount {
            guard let page = doc.page(at: index) else { continue }
            for annotation in page.annotations where Self.isHighlight(annotation) {
                let key = ObjectIdentifier(annotation)
                let text: String
                if let cached = textCache[key] {
                    text = cached
                } else {
                    text = Self.text(of: annotation, on: page)
                    textCache[key] = text
                }
                items.append(HighlightItem(page: page, pageIndex: index, annotation: annotation,
                                           text: text.isEmpty ? "Highlighted passage" : text,
                                           color: HighlightColor.nearest(to: annotation.color)))
            }
        }
        highlights = items.sorted {
            $0.pageIndex != $1.pageIndex ? $0.pageIndex < $1.pageIndex : $0.annotation.bounds.maxY > $1.annotation.bounds.maxY
        }
    }

    private static func text(of annotation: PDFAnnotation, on page: PDFPage) -> String {
        let bounds = annotation.bounds
        var parts: [String] = []
        if let quads = annotation.quadrilateralPoints, quads.count >= 4 {
            for i in stride(from: 0, to: quads.count - 3, by: 4) {
                let pts = quads[i..<(i + 4)].map(\.cgPointValue)
                guard let minX = pts.map(\.x).min(), let maxX = pts.map(\.x).max(),
                      let minY = pts.map(\.y).min(), let maxY = pts.map(\.y).max() else { continue }
                let rect = CGRect(x: bounds.minX + minX, y: bounds.minY + minY, width: maxX - minX, height: maxY - minY)
                if let s = page.selection(for: rect.insetBy(dx: 1.5, dy: 2.5))?.string?
                    .replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                    parts.append(s)
                }
            }
        } else if let s = page.selection(for: bounds)?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            parts.append(s)
        }
        return parts.joined(separator: " ")
    }

    var exportText: String {
        var out = "\(title)\n\n"
        for item in highlights { out += "p. \(item.pageIndex + 1) — \(item.text)\n\n" }
        return out
    }

    // MARK: - Outline

    private func buildOutline(_ doc: PDFDocument) {
        var rows: [OutlineRow] = []
        func walk(_ node: PDFOutline, depth: Int) {
            for i in 0..<node.numberOfChildren {
                guard let child = node.child(at: i) else { continue }
                let page = child.destination?.page.map { doc.index(for: $0) }
                rows.append(OutlineRow(label: child.label ?? "Untitled", depth: depth, pageIndex: page, destination: child.destination))
                walk(child, depth: depth + 1)
            }
        }
        if let root = doc.outlineRoot { walk(root, depth: 0) }
        outline = rows
    }

    // MARK: - Search

    func runSearch() {
        guard let doc = document else { return }
        doc.cancelFindString()
        pdfView.highlightedSelections = nil
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        hits = []
        guard query.count >= 2 else { isSearching = false; return }
        isSearching = true

        var found: [SearchHit] = []
        findDelegate.onMatch = { [weak self] selection in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.isSearching, let page = selection.pages.first else { return }
                    let line = (selection.copy() as? PDFSelection)
                    line?.extendForLineBoundaries()
                    let snippet = (line?.string ?? selection.string ?? "")
                        .replacingOccurrences(of: "\n", with: " ")
                        .trimmingCharacters(in: .whitespaces)
                    found.append(SearchHit(selection: selection, pageIndex: doc.index(for: page), snippet: snippet))
                    selection.color = UIColor(hex: 0xFF9F0A, alpha: 0.45)
                    if found.count % 20 == 0 || found.count < 20 { self.hits = found }
                    if found.count >= 500 { doc.cancelFindString() }
                }
            }
        }
        findDelegate.onEnd = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.hits = found
                    self.isSearching = false
                    self.pdfView.highlightedSelections = found.map(\.selection)
                }
            }
        }
        doc.beginFindString(query, withOptions: [.caseInsensitive, .diacriticInsensitive])
    }

    func clearSearch() {
        document?.cancelFindString()
        searchText = ""
        hits = []
        isSearching = false
        pdfView.highlightedSelections = nil
    }

    // MARK: - Saving

    private func changed() {
        refreshHighlights()
        dirty = true
        saveStatus = "Saving…"
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.0))
            guard !Task.isCancelled else { return }
            self?.save()
        }
    }

    func save() {
        guard dirty, let doc = document, let url = pdfURL else { return }
        guard let data = doc.dataRepresentation() else {
            saveStatus = "Couldn't save"
            showToast("Couldn't save your highlights.")
            return
        }
        do {
            try FileIO.coordinatedWrite(data, to: url)
            dirty = false
            saveStatus = "Saved"
        } catch {
            saveStatus = "Couldn't save"
            showToast("Couldn't save: \(error.localizedDescription)")
        }
    }

    // MARK: - Toast

    func showToast(_ text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.8))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }
}

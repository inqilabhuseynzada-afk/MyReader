import SwiftUI
import PDFKit

struct ReaderView: View {
    @Bindable var model: ReaderModel
    @Environment(AppState.self) private var app
    @State private var askPage = false
    @State private var pageText = ""
    @State private var password = ""

    var body: some View {
        VStack(spacing: 0) {
            if model.chromeVisible { topBar.transition(.move(edge: .top).combined(with: .opacity)) }
            ZStack {
                PDFCanvasView(model: model, tool: model.tool, night: model.nightMode)
                overlays
                VStack {
                    Spacer()
                    if model.chromeVisible, model.state == .ready { toolPalette.padding(.bottom, 18) }
                }
                .transition(.opacity)
                if !model.chromeVisible { focusExit }
            }
        }
        .background(Theme.paper.ignoresSafeArea())
        .inspector(isPresented: $model.panelOpen) {
            PanelView(model: model)
                .inspectorColumnWidth(min: 320, ideal: 380, max: 480)
        }
        .overlay(alignment: .top) { toastView }
        .statusBarHidden(!model.chromeVisible)
        .task { await model.load() }
        .alert("Go to page", isPresented: $askPage) {
            TextField("Page number", text: $pageText).keyboardType(.numberPad)
            Button("Go") { if let n = Int(pageText) { model.goToPage(n) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("1 – \(model.pageCount)")
        }
        .tint(Theme.accent)
    }

    // MARK: Top bar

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
                Text(model.title)
                    .font(Theme.serif(.headline))
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(Theme.subtle)
                    .lineLimit(1)
            }
            .frame(maxWidth: 460)
            .onTapGesture { if model.pageCount > 0 { pageText = ""; askPage = true } }

            Spacer(minLength: 8)

            HStack(spacing: 0) {
                barButton("magnifyingglass", active: model.panelOpen && model.panelTab == .search) { model.openPanel(.search) }
                barButton("list.bullet.indent", active: model.panelOpen && model.panelTab == .contents) { model.openPanel(.contents) }
                barButton("highlighter", active: model.panelOpen && model.panelTab == .highlights) { model.openPanel(.highlights) }
                barButton(model.nightMode ? "sun.max" : "moon", active: model.nightMode) { model.nightMode.toggle() }
                if let url = model.shareURL {
                    ShareLink(item: url) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 18)).frame(width: 44, height: 44)
                    }
                }
                barButton("arrow.up.left.and.arrow.down.right", active: false) { model.toggleChrome() }
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 56)
        .background(Theme.paper)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 0.5) }
    }

    private var subtitle: String {
        var parts: [String] = []
        if model.pageCount > 0 { parts.append("Page \(model.currentPage) of \(model.pageCount)") }
        if let note = model.sourceNote { parts.append(note) }
        else if let status = model.saveStatus { parts.append(status) }
        return parts.joined(separator: " · ")
    }

    private func barButton(_ symbol: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 18))
                .frame(width: 44, height: 44)
                .background(active ? Theme.accent.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    // MARK: Tool palette

    private var toolPalette: some View {
        HStack(spacing: 8) {
            toolButton(.hand, symbol: "hand.draw", label: "Read")
            toolButton(.highlight, symbol: "highlighter", label: "Highlight")
            toolButton(.eraser, symbol: "eraser", label: "Erase")

            if model.tool == .highlight {
                divider
                ForEach(HighlightColor.allCases) { c in
                    Button { model.color = c } label: {
                        Circle().fill(c.color)
                            .frame(width: 30, height: 30)
                            .overlay(Circle().strokeBorder(.white.opacity(0.9), lineWidth: model.color == c ? 3 : 0))
                            .overlay(Circle().strokeBorder(.black.opacity(0.15), lineWidth: 1))
                            .scaleEffect(model.color == c ? 1.12 : 1)
                            .frame(width: 40, height: 44)
                    }
                    .accessibilityLabel("\(c.rawValue) highlight")
                }
            }

            divider
            Button { model.undo() } label: {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: 18, weight: .medium))
                    .frame(width: 44, height: 44)
            }
            .disabled(!model.canUndo)
            .accessibilityLabel("Undo")
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.5))
        .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
        .animation(.snappy(duration: 0.2), value: model.tool)
    }

    private var divider: some View {
        Rectangle().fill(Theme.hairline).frame(width: 1, height: 26).padding(.horizontal, 2)
    }

    private func toolButton(_ tool: Tool, symbol: String, label: String) -> some View {
        let selected = model.tool == tool
        return Button { model.tool = tool } label: {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(selected ? Color.white : Theme.ink)
                .frame(width: 48, height: 44)
                .background(selected ? Theme.accent : .clear, in: Capsule())
        }
        .accessibilityLabel(label)
    }

    private var focusExit: some View {
        VStack {
            HStack {
                Spacer()
                Button { model.toggleChrome() } label: {
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                        .font(.system(size: 16, weight: .medium))
                        .frame(width: 44, height: 44)
                        .background(.regularMaterial, in: Circle())
                }
                .padding(14)
            }
            Spacer()
        }
    }

    // MARK: Overlays

    @ViewBuilder private var overlays: some View {
        switch model.state {
        case .loading:
            ZStack {
                Theme.paper
                VStack(spacing: 14) {
                    ProgressView().controlSize(.large)
                    Text(model.sourceNote == nil && DocumentKind(url: model.sourceURL) != .pdf ? "Preparing document…" : "Opening…")
                        .font(Theme.serif(.callout, weight: .regular)).foregroundStyle(Theme.subtle)
                }
            }
        case .locked:
            ZStack {
                Theme.paper
                VStack(spacing: 16) {
                    Image(systemName: "lock.doc").font(.system(size: 44)).foregroundStyle(Theme.gold)
                    Text("This document is password-protected").font(Theme.serif(.title3))
                    SecureField("Password", text: $password)
                        .textFieldStyle(.roundedBorder).frame(width: 300)
                        .onSubmit { model.unlock(password) }
                    if model.passwordWrong { Text("Wrong password").font(.footnote).foregroundStyle(.red) }
                    Button("Unlock") { model.unlock(password) }.buttonStyle(.borderedProminent)
                }
            }
        case .failed(let message):
            ZStack {
                Theme.paper
                ContentUnavailableView {
                    Label("Couldn't open this file", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    Button("Back to Library") { app.close() }.buttonStyle(.borderedProminent)
                }
            }
        case .ready:
            EmptyView()
        }
    }

    @ViewBuilder private var toastView: some View {
        if let text = model.toast {
            Text(text)
                .font(.subheadline)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(.thinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.5))
                .shadow(color: .black.opacity(0.15), radius: 10, y: 4)
                .padding(.top, model.chromeVisible ? 70 : 20)
                .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}

// MARK: - Side panel

struct PanelView: View {
    @Bindable var model: ReaderModel

    var body: some View {
        VStack(spacing: 0) {
            Picker("Panel", selection: $model.panelTab) {
                ForEach(PanelTab.allCases) { tab in
                    Label(tab.rawValue, systemImage: tab.icon).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelStyle(.iconOnly)
            .padding(12)

            Text(model.panelTab.rawValue)
                .font(Theme.serif(.title3))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.bottom, 8)

            switch model.panelTab {
            case .search: SearchPanel(model: model)
            case .contents: ContentsPanel(model: model)
            case .highlights: HighlightsPanel(model: model)
            case .pages: PDFThumbnailStrip(pdfView: model.pdfView)
            }
        }
        .background(Theme.paper)
    }
}

private struct SearchPanel: View {
    @Bindable var model: ReaderModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.subtle)
                TextField("Find in document", text: $model.searchText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit { model.runSearch() }
                if !model.searchText.isEmpty {
                    Button { model.clearSearch() } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.subtle)
                    }
                }
            }
            .padding(12)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding(.horizontal, 12).padding(.bottom, 8)

            if model.isSearching {
                HStack { ProgressView(); Text("Searching…").foregroundStyle(Theme.subtle) }.padding()
            }

            if model.hits.isEmpty && !model.isSearching {
                Spacer()
                Text(model.searchText.isEmpty ? "Type a word or phrase, then press search." : "No matches.")
                    .font(.subheadline).foregroundStyle(Theme.subtle).multilineTextAlignment(.center).padding()
                Spacer()
            } else {
                List {
                    Section {
                        ForEach(model.hits) { hit in
                            Button { model.jump(to: hit) } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Page \(hit.pageIndex + 1)").font(.caption.weight(.semibold)).foregroundStyle(Theme.accent)
                                    Text(hit.snippet).font(Theme.serif(.subheadline, weight: .regular)).foregroundStyle(Theme.ink).lineLimit(3)
                                }
                            }
                        }
                    } header: {
                        Text("\(model.hits.count)\(model.hits.count >= 500 ? "+" : "") results")
                    }
                }
                .listStyle(.plain)
            }
        }
    }
}

private struct ContentsPanel: View {
    let model: ReaderModel

    var body: some View {
        if model.outline.isEmpty {
            ContentUnavailableView("No table of contents", systemImage: "list.bullet.indent",
                                   description: Text("This document has no built-in outline. Use Search or Pages to move around."))
        } else {
            List(model.outline) { row in
                Button { model.jump(to: row) } label: {
                    HStack {
                        Text(row.label)
                            .font(Theme.serif(.subheadline, weight: row.depth == 0 ? .semibold : .regular))
                            .foregroundStyle(Theme.ink)
                            .padding(.leading, CGFloat(row.depth) * 16)
                        Spacer()
                        if let p = row.pageIndex { Text("\(p + 1)").font(.caption).foregroundStyle(Theme.subtle) }
                    }
                }
            }
            .listStyle(.plain)
        }
    }
}

private struct HighlightsPanel: View {
    let model: ReaderModel

    var body: some View {
        if model.highlights.isEmpty {
            ContentUnavailableView("No highlights yet", systemImage: "highlighter",
                                   description: Text("Pick the highlighter below and drag over text. Only text is highlighted."))
        } else {
            VStack(spacing: 0) {
                List {
                    ForEach(model.highlights) { item in
                        Button { model.jump(to: item) } label: {
                            HStack(alignment: .top, spacing: 12) {
                                RoundedRectangle(cornerRadius: 2).fill(item.color.color).frame(width: 5)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Page \(item.pageIndex + 1)").font(.caption.weight(.semibold)).foregroundStyle(Theme.subtle)
                                    Text(item.text).font(Theme.serif(.subheadline, weight: .regular)).foregroundStyle(Theme.ink).lineLimit(5)
                                }
                            }
                        }
                        .swipeActions { Button(role: .destructive) { model.delete(item) } label: { Label("Delete", systemImage: "trash") } }
                    }
                }
                .listStyle(.plain)

                ShareLink(item: model.exportText) {
                    Label("Export \(model.highlights.count) highlights", systemImage: "square.and.arrow.up")
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .padding(12)
            }
        }
    }
}

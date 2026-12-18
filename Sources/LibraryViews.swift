import SwiftUI
import UniformTypeIdentifiers

enum SidebarItem: Hashable {
    case recents, favorites, web, device
    case folder(UUID)
}

private enum ImportMode { case folder, file }

struct RootView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(AppState.self) private var app
    @Environment(WebPageStore.self) private var webPages
    @State private var showWebPrompt = false
    @State private var webAddress = ""
    @State private var webBusy = false
    @State private var webError: String?
    @State private var selection: SidebarItem? = .device
    @State private var showImporter = false
    @State private var importMode: ImportMode = .folder

    private static let fileTypes: [UTType] = [
        .pdf,
        UTType(filenameExtension: "docx"), UTType(filenameExtension: "doc"),
        UTType(filenameExtension: "rtf"), .plainText,
    ].compactMap { $0 }

    var body: some View {
        @Bindable var app = app
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        .tint(Theme.accent)
        .alert("Save a Web Page", isPresented: $showWebPrompt) {
            TextField("https://example.com/article", text: $webAddress)
                .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
            Button("Save & Read") { saveWebPage() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The text is saved on this iPad, so your highlights stay put.")
        }
        .alert("Couldn't save the page", isPresented: Binding(get: { webError != nil }, set: { if !$0 { webError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(webError ?? "") }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: importMode == .folder ? [.folder] : Self.fileTypes) { result in
            guard case .success(let url) = result else { return }
            switch importMode {
            case .folder:
                if let folder = store.addFolder(url) { selection = .folder(folder.id) }
            case .file:
                app.open(url)
            }
        }
        .fullScreenCover(item: $app.reading) { model in
            ReaderView(model: model)
        }
        .fullScreenCover(item: $app.reflowing) { model in
            ReflowReaderView(model: model)
        }
    }

    // MARK: Sidebar

    private var sidebar: some View {
        List(selection: $selection) {
            Section("Library") {
                Label("Recents", systemImage: "clock").tag(SidebarItem.recents)
                Label("Favorites", systemImage: "star").tag(SidebarItem.favorites)
                Label("Web Pages", systemImage: "globe").tag(SidebarItem.web)
            }
            Section("Folders") {
                Label("On My iPad", systemImage: "ipad").tag(SidebarItem.device)
                ForEach(store.folders) { folder in
                    Label(folder.name, systemImage: "folder")
                        .tag(SidebarItem.folder(folder.id))
                        .contextMenu {
                            Button("Remove from Library", systemImage: "minus.circle", role: .destructive) {
                                if selection == .folder(folder.id) { selection = .device }
                                store.removeFolder(folder)
                            }
                        }
                }
            }
        }
        .navigationTitle("Library")
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                Button { importMode = .folder; showImporter = true } label: {
                    Label("Add Folder", systemImage: "folder.badge.plus").frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                Button { importMode = .file; showImporter = true } label: {
                    Label("Open a File", systemImage: "doc.badge.plus").frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                Button { showWebPrompt = true } label: {
                    Label(webBusy ? "Saving page…" : "Save a Web Page", systemImage: "globe").frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.bordered).disabled(webBusy)
            }
            .padding(14)
            .background(.bar)
        }
    }

    private func saveWebPage() {
        let address = webAddress
        webAddress = ""
        webBusy = true
        Task {
            defer { webBusy = false }
            do {
                let page = try await webPages.save(address)
                selection = .web
                app.openWeb(page)
            } catch {
                webError = error.localizedDescription
            }
        }
    }

    // MARK: Detail

    @ViewBuilder private var detail: some View {
        switch selection {
        case .recents:
            RefsView(kind: .recents)
        case .favorites:
            RefsView(kind: .favorites)
        case .web:
            WebPagesView { showWebPrompt = true }
        case .device, nil:
            FolderBrowserView(root: AppPaths.documents, title: "On My iPad", emptyHint: true)
                .id("device")
        case .folder(let id):
            if let folder = store.folders.first(where: { $0.id == id }), let url = store.url(for: folder) {
                FolderBrowserView(root: url, title: folder.name, emptyHint: false).id(id)
            } else {
                ContentUnavailableView("Folder unavailable", systemImage: "folder.badge.questionmark",
                                       description: Text("Remove it from the sidebar and add it again."))
            }
        }
    }
}

// MARK: - Folder browsing

struct FolderBrowserView: View {
    let root: URL
    let title: String
    let emptyHint: Bool
    @State private var path: [URL] = []

    var body: some View {
        NavigationStack(path: $path) {
            DirectoryView(url: root, title: title, emptyHint: emptyHint)
                .navigationDestination(for: URL.self) { url in
                    DirectoryView(url: url, title: url.lastPathComponent, emptyHint: false)
                }
        }
    }
}

private enum SortKey: String, CaseIterable {
    case name = "Name", date = "Date Modified", size = "Size"
}

struct DirectoryView: View {
    let url: URL
    let title: String
    let emptyHint: Bool

    @AppStorage("sortKey") private var sortKey = SortKey.name.rawValue
    @AppStorage("sortAscending") private var ascending = true
    @AppStorage("showGrid") private var showGrid = true
    @State private var entries: [FileEntry] = []
    @State private var loaded = false
    @State private var query = ""
    @State private var loadError: String?

    private var visible: [FileEntry] {
        let q = query.trimmingCharacters(in: .whitespaces)
        let filtered = q.isEmpty ? entries : entries.filter { $0.name.localizedCaseInsensitiveContains(q) }
        let key = SortKey(rawValue: sortKey) ?? .name
        return filtered.sorted { a, b in
            let result: Bool
            switch key {
            case .name: result = a.name.localizedStandardCompare(b.name) == .orderedAscending
            case .date: result = a.modified < b.modified
            case .size: result = a.size < b.size
            }
            return ascending ? result : !result
        }
    }

    var body: some View {
        let folders = visible.filter(\.isDirectory)
        let files = visible.filter { !$0.isDirectory }

        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                if !folders.isEmpty {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 14)], spacing: 14) {
                        ForEach(folders) { folder in
                            NavigationLink(value: folder.url) { FolderTile(entry: folder) }
                                .buttonStyle(.plain)
                        }
                    }
                }
                if !files.isEmpty {
                    if showGrid {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 170, maximum: 240), spacing: 24, alignment: .top)], spacing: 30) {
                            ForEach(files) { file in FileButton(entry: file) { DocumentCard(entry: file) } }
                        }
                    } else {
                        LazyVStack(spacing: 10) {
                            ForEach(files) { file in FileButton(entry: file) { DocumentRow(entry: file) } }
                        }
                    }
                }
                if loaded && folders.isEmpty && files.isEmpty { emptyState }
            }
            .padding(24)
        }
        .background(Theme.paper.ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.large)
        .searchable(text: $query, prompt: "Search this folder")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Picker("Sort by", selection: $sortKey) {
                        ForEach(SortKey.allCases, id: \.rawValue) { Text($0.rawValue).tag($0.rawValue) }
                    }
                    Toggle(isOn: $ascending) { Label("Ascending", systemImage: "arrow.up") }
                } label: { Image(systemName: "arrow.up.arrow.down") }
                Button { showGrid.toggle() } label: {
                    Image(systemName: showGrid ? "list.bullet" : "square.grid.2x2")
                }
            }
        }
        .task(id: url) { await reload() }
        .refreshable { await reload() }
    }

    @ViewBuilder private var emptyState: some View {
        if let loadError {
            ContentUnavailableView("Can't read this folder", systemImage: "exclamationmark.triangle", description: Text(loadError))
        } else if !query.isEmpty {
            ContentUnavailableView.search(text: query)
        } else if emptyHint {
            ContentUnavailableView("Nothing here yet", systemImage: "tray",
                                   description: Text("Add a folder from the sidebar to read files from iCloud Drive or anywhere in Files. Anything you put in the “myPdf Reader” folder in the Files app shows up here too."))
        } else {
            ContentUnavailableView("No PDFs or Word files", systemImage: "doc.text.magnifyingglass")
        }
    }

    private func reload() async {
        let target = url
        do {
            let result = try await Task.detached { try DirectoryLoader.entries(in: target) }.value
            entries = result
            loadError = nil
        } catch {
            entries = []
            loadError = error.localizedDescription
        }
        loaded = true
    }
}

private struct FileButton<Content: View>: View {
    let entry: FileEntry
    @ViewBuilder let content: () -> Content
    @Environment(AppState.self) private var app
    @Environment(LibraryStore.self) private var store

    var body: some View {
        Button { app.open(entry.url) } label: { content() }
            .buttonStyle(.plain)
            .hoverEffect(.lift)
            .contextMenu {
                Button { app.open(entry.url) } label: { Label("Open", systemImage: "book") }
                Button { store.toggleFavorite(entry.url) } label: {
                    store.isFavorite(entry.url)
                        ? Label("Remove from Favorites", systemImage: "star.slash")
                        : Label("Add to Favorites", systemImage: "star")
                }
                ShareLink(item: entry.url)
            }
    }
}

private struct FolderTile: View {
    let entry: FileEntry
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "folder.fill").font(.title2).foregroundStyle(Theme.gold)
            Text(entry.name).font(Theme.serif(.body)).foregroundStyle(Theme.ink).lineLimit(1)
            Spacer()
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.subtle)
        }
        .padding(16)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.5))
    }
}

struct DocumentCard: View {
    let entry: FileEntry
    @Environment(LibraryStore.self) private var store
    @State private var image: UIImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ZStack {
                Theme.card
                if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                } else {
                    Image(systemName: entry.isDownloaded ? entry.kind.symbol : "icloud.and.arrow.down")
                        .font(.system(size: 40)).foregroundStyle(Theme.subtle.opacity(0.7))
                }
            }
            .aspectRatio(0.72, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.5))
            .shadow(color: .black.opacity(0.16), radius: 9, y: 5)
            .overlay(alignment: .topLeading) { KindBadge(kind: entry.kind).padding(8) }
            .overlay(alignment: .topTrailing) {
                if store.isFavorite(entry.url) {
                    Image(systemName: "star.fill").font(.caption).foregroundStyle(Theme.gold).padding(8)
                }
            }

            Text(entry.title)
                .font(Theme.serif(.subheadline))
                .foregroundStyle(Theme.ink)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            Text(entry.subtitle).font(.caption).foregroundStyle(Theme.subtle).lineLimit(1)
        }
        .task(id: entry.id) { image = await ThumbnailStore.shared.image(for: entry) }
    }
}

struct DocumentRow: View {
    let entry: FileEntry
    @State private var image: UIImage?

    var body: some View {
        HStack(spacing: 16) {
            ZStack {
                Theme.paper
                if let image { Image(uiImage: image).resizable().scaledToFill() }
                else { Image(systemName: entry.kind.symbol).foregroundStyle(Theme.subtle) }
            }
            .frame(width: 46, height: 62)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.5))

            VStack(alignment: .leading, spacing: 4) {
                Text(entry.title).font(Theme.serif(.body)).foregroundStyle(Theme.ink).lineLimit(1)
                Text(entry.subtitle).font(.caption).foregroundStyle(Theme.subtle)
            }
            Spacer()
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.subtle)
        }
        .padding(12)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.5))
        .task(id: entry.id) { image = await ThumbnailStore.shared.image(for: entry) }
    }
}

private struct KindBadge: View {
    let kind: DocumentKind
    var body: some View {
        if !kind.badge.isEmpty {
            Text(kind.badge)
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(kind == .pdf ? Color(hex: 0xB3372E) : Theme.accent, in: Capsule())
                .foregroundStyle(.white)
        }
    }
}

private extension Color {
    init(hex: UInt32) { self.init(uiColor: UIColor(hex: hex)) }
}

// MARK: - Recents & favorites

struct RefsView: View {
    enum Kind { case recents, favorites }
    let kind: Kind
    @Environment(LibraryStore.self) private var store
    @State private var entries: [FileEntry] = []

    private var refs: [FileRef] { kind == .recents ? store.recents : store.favorites }

    var body: some View {
        ScrollView {
            if entries.isEmpty {
                ContentUnavailableView(
                    kind == .recents ? "Nothing opened yet" : "No favorites yet",
                    systemImage: kind == .recents ? "clock" : "star",
                    description: Text(kind == .recents
                                      ? "Documents you open will appear here so you can pick up where you left off."
                                      : "Touch and hold a document, then choose Add to Favorites."))
                    .padding(.top, 80)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 170, maximum: 240), spacing: 24, alignment: .top)], spacing: 30) {
                    ForEach(entries) { entry in
                        FileButton(entry: entry) { DocumentCard(entry: entry) }
                    }
                }
                .padding(24)
            }
        }
        .background(Theme.paper.ignoresSafeArea())
        .navigationTitle(kind == .recents ? "Recents" : "Favorites")
        .task(id: refs) {
            entries = refs.compactMap { store.entry(for: $0) }
        }
    }
}

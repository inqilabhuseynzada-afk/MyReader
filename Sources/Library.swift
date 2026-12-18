import Foundation
import Observation
import SwiftUI

// MARK: - Document kinds

enum DocumentKind {
    case pdf, word, text, folder, other

    init(url: URL, isDirectory: Bool = false) {
        if isDirectory { self = .folder; return }
        switch url.pathExtension.lowercased() {
        case "pdf": self = .pdf
        case "doc", "docx", "odt": self = .word
        case "rtf", "txt", "text", "html", "htm": self = .text
        default: self = .other
        }
    }

    var isReadable: Bool { self == .pdf || self == .word || self == .text }

    var badge: String {
        switch self {
        case .pdf: "PDF"
        case .word: "DOC"
        case .text: "TXT"
        default: ""
        }
    }

    var symbol: String {
        switch self {
        case .pdf: "doc.richtext"
        case .word: "doc.text"
        case .text: "doc.plaintext"
        case .folder: "folder.fill"
        case .other: "doc"
        }
    }
}

struct FileEntry: Identifiable, Hashable {
    var id: String { url.path }
    let url: URL
    let name: String
    let kind: DocumentKind
    let size: Int
    let modified: Date
    let isDownloaded: Bool

    var isDirectory: Bool { kind == .folder }
    var title: String { isDirectory ? name : url.deletingPathExtension().lastPathComponent }

    var subtitle: String {
        let date = modified.formatted(.dateTime.day().month(.abbreviated).year())
        if isDirectory { return date }
        let bytes = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
        return "\(kind.badge) · \(bytes) · \(date)"
    }

    static func make(url: URL) -> FileEntry? {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .ubiquitousItemDownloadingStatusKey]
        guard let v = try? url.resourceValues(forKeys: keys) else { return nil }
        let isDir = v.isDirectory ?? false
        let kind = DocumentKind(url: url, isDirectory: isDir)
        let downloaded: Bool
        if let status = v.ubiquitousItemDownloadingStatus { downloaded = status == .current } else { downloaded = true }
        return FileEntry(url: url, name: url.lastPathComponent, kind: kind, size: v.fileSize ?? 0,
                         modified: v.contentModificationDate ?? .distantPast, isDownloaded: downloaded)
    }
}

enum DirectoryLoader {
    static func entries(in url: URL) throws -> [FileEntry] {
        let urls = try FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        return urls.compactMap { FileEntry.make(url: $0) }
            .filter { $0.kind == .folder || $0.kind.isReadable }
    }
}

enum AppPaths {
    static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    static var support: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

// MARK: - Coordinated file I/O (also triggers iCloud downloads)

enum FileIO {
    static func coordinatedData(at url: URL) throws -> Data {
        var coordinationError: NSError?
        var result: Result<Data, Error> = .failure(CocoaError(.fileReadUnknown))
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
            result = Result { try Data(contentsOf: readURL) }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }

    static func coordinatedWrite(_ data: Data, to url: URL) throws {
        var coordinationError: NSError?
        var result: Result<Void, Error> = .success(())
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { writeURL in
            result = Result { try data.write(to: writeURL, options: .atomic) }
        }
        if let coordinationError { throw coordinationError }
        try result.get()
    }
}

// MARK: - Persistent library (folders, favourites, recents)

struct SavedFolder: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var bookmark: Data
}

struct FileRef: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var bookmark: Data
    var lastOpened: Date?
    var isFavorite: Bool
}

@Observable @MainActor
final class LibraryStore {
    var folders: [SavedFolder] = []
    var refs: [FileRef] = []

    @ObservationIgnored private var scoped: [String: URL] = [:]
    private let foldersKey = "library.folders.v1"
    private let refsKey = "library.refs.v1"

    init() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: foldersKey),
           let decoded = try? JSONDecoder().decode([SavedFolder].self, from: data) { folders = decoded }
        if let data = defaults.data(forKey: refsKey),
           let decoded = try? JSONDecoder().decode([FileRef].self, from: data) { refs = decoded }
    }

    private func persist() {
        let defaults = UserDefaults.standard
        defaults.set(try? JSONEncoder().encode(folders), forKey: foldersKey)
        defaults.set(try? JSONEncoder().encode(refs), forKey: refsKey)
    }

    // MARK: Folders

    func addFolder(_ url: URL) -> SavedFolder? {
        _ = url.startAccessingSecurityScopedResource()
        guard let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else {
            url.stopAccessingSecurityScopedResource()
            return nil
        }
        let folder = SavedFolder(name: url.lastPathComponent, bookmark: bookmark)
        folders.append(folder)
        scoped[folder.id.uuidString] = url
        persist()
        return folder
    }

    func removeFolder(_ folder: SavedFolder) {
        scoped.removeValue(forKey: folder.id.uuidString)?.stopAccessingSecurityScopedResource()
        folders.removeAll { $0.id == folder.id }
        persist()
    }

    func url(for folder: SavedFolder) -> URL? {
        if let url = scoped[folder.id.uuidString] { return url }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: folder.bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        _ = url.startAccessingSecurityScopedResource()
        scoped[folder.id.uuidString] = url
        if stale, let fresh = try? url.bookmarkData(), let i = folders.firstIndex(where: { $0.id == folder.id }) {
            folders[i].bookmark = fresh
            persist()
        }
        return url
    }

    // MARK: Files

    static func id(for url: URL) -> String { url.standardizedFileURL.path }

    func noteOpened(_ url: URL) {
        let id = Self.id(for: url)
        if let i = refs.firstIndex(where: { $0.id == id }) {
            refs[i].lastOpened = .now
        } else if let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            refs.append(FileRef(id: id, name: url.lastPathComponent, bookmark: bookmark, lastOpened: .now, isFavorite: false))
        }
        persist()
    }

    func isFavorite(_ url: URL) -> Bool {
        let id = Self.id(for: url)
        return refs.first { $0.id == id }?.isFavorite ?? false
    }

    func toggleFavorite(_ url: URL) {
        let id = Self.id(for: url)
        if let i = refs.firstIndex(where: { $0.id == id }) {
            refs[i].isFavorite.toggle()
        } else if let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            refs.append(FileRef(id: id, name: url.lastPathComponent, bookmark: bookmark, lastOpened: nil, isFavorite: true))
        }
        cleanUp()
        persist()
    }

    func forget(_ ref: FileRef) {
        guard let i = refs.firstIndex(where: { $0.id == ref.id }) else { return }
        refs[i].lastOpened = nil
        cleanUp()
        persist()
    }

    private func cleanUp() {
        refs.removeAll { $0.lastOpened == nil && !$0.isFavorite }
    }

    var recents: [FileRef] {
        refs.filter { $0.lastOpened != nil }
            .sorted { ($0.lastOpened ?? .distantPast) > ($1.lastOpened ?? .distantPast) }
            .prefix(60).map { $0 }
    }

    var favorites: [FileRef] {
        refs.filter(\.isFavorite).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func entry(for ref: FileRef) -> FileEntry? {
        if let url = scoped[ref.id] ?? resolve(ref) { return FileEntry.make(url: url) }
        return nil
    }

    private func resolve(_ ref: FileRef) -> URL? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: ref.bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        _ = url.startAccessingSecurityScopedResource()
        scoped[ref.id] = url
        return url
    }

    // MARK: Reading position

    func savedPage(for url: URL) -> Int {
        UserDefaults.standard.integer(forKey: "page.\(Self.id(for: url))")
    }

    func setSavedPage(_ page: Int, for url: URL) {
        UserDefaults.standard.set(page, forKey: "page.\(Self.id(for: url))")
    }
}

// MARK: - App-wide state

@Observable @MainActor
final class AppState {
    var reading: ReaderModel?
    var reflowing: ReflowModel?
    let store: LibraryStore

    init(store: LibraryStore) { self.store = store }

    func open(_ url: URL) {
        guard DocumentKind(url: url).isReadable else { return }
        let started = url.startAccessingSecurityScopedResource()
        store.noteOpened(url)
        if DocumentKind(url: url) == .pdf {
            reading = ReaderModel(url: url, store: store, ownsScope: started)
        } else {
            reflowing = ReflowModel(url: url, store: store, ownsScope: started)
        }
    }

    func openWeb(_ page: SavedPage) {
        reflowing = ReflowModel(page: page, store: store)
    }

    func close() {
        reading?.close()
        reading = nil
        reflowing?.close()
        reflowing = nil
    }
}

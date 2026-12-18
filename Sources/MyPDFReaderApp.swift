import SwiftUI

@main
struct MyPDFReaderApp: App {
    @State private var store: LibraryStore
    @State private var app: AppState
    @State private var webPages = WebPageStore()

    init() {
        let store = LibraryStore()
        _store = State(initialValue: store)
        _app = State(initialValue: AppState(store: store))
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(store)
                .environment(app)
                .environment(webPages)
                .onOpenURL { app.open($0) }
        }
    }
}

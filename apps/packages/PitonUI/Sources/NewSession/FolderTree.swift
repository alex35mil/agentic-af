import PitonKit
import SwiftUI

/// The folders under the host's roots, one level at a time: grouping folders to open, and projects to choose (the host
/// leaves workers out). Choosing one returns it to the picker.
struct FolderTree: View {
    let store: Store
    let choose: (String) -> Void

    var body: some View {
        NavigationStack {
            Level(store: store, path: nil, choose: choose)
        }
        #if os(macOS)
            .frame(minWidth: 460, idealWidth: 520, minHeight: 380, idealHeight: 480)
        #endif
    }
}

private struct Level: View {
    let store: Store
    let path: String?
    let choose: (String) -> Void
    @State private var load = Load.loading
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme

    enum Load {
        case loading
        case loaded([WorkspaceEntry])
        /// The host refused (no roots configured) or the connection failed.
        case failed(String)
    }

    var body: some View {
        PitonList {
            switch load {
            case .loading:
                ProgressView()
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(theme.secondary)
            case .loaded(let entries):
                if entries.isEmpty {
                    Text("Nothing here").foregroundStyle(theme.secondary)
                }
                ForEach(entries) { entry in
                    switch entry {
                    case .group(let name, let path):
                        NavigationLink {
                            Level(store: store, path: path, choose: choose)
                        } label: {
                            Label(name, systemImage: "folder")
                        }
                    case .workspace(let name, let path):
                        Button {
                            choose(path)
                        } label: {
                            Label(name, systemImage: "shippingbox")
                        }
                    }
                }
            }
        }
        .navigationTitle(path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Projects")
        .toolbar {
            if path == nil {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .task {
            do {
                load = .loaded(try await store.browse(path))
            } catch {
                load = .failed(String(describing: error))
            }
        }
    }
}

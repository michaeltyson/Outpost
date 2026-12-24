import SwiftUI

@MainActor @Observable
private final class WorkspaceBrowserModel {
    var columns = [String]()
    var root: String? { columns.first }
    var hidden = false
    var folders = [String: WorkspaceDirectory]()
    var failures = [String: String]()
    var revision = 0
    var openRequest = 0
    var visible: String?
    var active: String? { visible.flatMap { columns.contains($0) ? $0 : nil } ?? columns.last }
    var selectedNames = [String: String]()

    func refresh() {
        folders.removeAll()
        failures.removeAll()
        revision += 1
    }

    func open(_ entry: WorkspaceDirectory.Entry, from parent: String) {
        guard let index = columns.firstIndex(of: parent) else { return }
        columns = Array(columns.prefix(index + 1))
        // A symlink can point back to an already visible ancestor.
        if let ancestor = columns.firstIndex(of: entry.path) {
            columns = Array(columns.prefix(ancestor + 1))
        } else {
            selectedNames[parent] = entry.name
            columns.append(entry.path)
        }
        openRequest += 1
    }

    var preview: WorkspaceFilePreviewRequest?

    func load(_ codex: CodexService, cwd: String, path: String?, more: Bool = false) async {
        let generation = revision
        let key = path ?? cwd
        failures[key] = nil
        let previous = more ? path.flatMap { folders[$0] } : nil
        do {
            let page = try await codex.workspaceDirectory(cwd: root ?? cwd, path: path,
                                                         hidden: hidden, offset: previous?.entries.count ?? 0)
            guard !Task.isCancelled, generation == revision else { return }
            if let path, page.path != path {
                failures[key] = "This folder moved. Go back and refresh its parent folder."
                return
            }
            if root == nil {
                var cursor = page.path
                var ancestors = [String]()
                while cursor != page.root {
                    selectedNames[(cursor as NSString).deletingLastPathComponent] = (cursor as NSString).lastPathComponent
                    ancestors.append(cursor)
                    let parent = (cursor as NSString).deletingLastPathComponent
                    guard parent != cursor else { throw CodexServiceError.invalidResponse("Invalid workspace root.") }
                    cursor = parent
                }
                columns = [page.root] + ancestors.reversed()
                visible = page.path
            }
            if var folder = previous {
                let existing = Set(folder.entries.map(\.id))
                guard !page.entries.contains(where: { existing.contains($0.id) }) else {
                    failures[key] = "Folder changed. Refresh to load the latest files."
                    return
                }
                folder.entries += page.entries
                folder.hasMore = page.hasMore
                folders[folder.path] = folder
            } else {
                folders[page.path] = page
            }
        } catch {
            if !Task.isCancelled && generation == revision { failures[key] = error.localizedDescription }
        }
    }
}

struct WorkspaceBrowserScreen: View {
    let cwd: String
    let addToChat: (String, String) -> Void
    @Environment(CodexService.self) private var codex
    @Environment(\.dismiss) private var dismiss
    @State private var model = WorkspaceBrowserModel()
    private var ready: Bool { codex.isConnected && codex.isInitialized }

    @State private var position = ScrollPosition(edge: .trailing)
    @State private var query = ""
    @State private var matches = [WorkspaceDirectory.Entry]()
    @State private var searching = false
    @State private var searchError: String?
    @State private var pendingReference: WorkspaceDirectory.Entry?
    @State private var referenceError: String?


    var body: some View {
        NavigationStack {
            ZStack {
                if !ready {
                    Text("Reconnect to your Mac to browse files.")
                } else if model.root == nil {
                    if let failure = model.failures[cwd] {
                        VStack {
                            Text(failure)
                            Button("Retry") { model.refresh() }
                        }
                    } else { ProgressView() }
                } else {
                    columns
                        .opacity(query.isEmpty ? 1 : 0)
                        .accessibilityHidden(!query.isEmpty)
                        .allowsHitTesting(query.isEmpty)
                    if !query.isEmpty, let root = model.root {
                        List {
                            if searching {
                                ProgressView()
                            } else if let searchError {
                                Text(searchError)
                            } else if matches.isEmpty {
                                Text("No matches. Ignored files may be omitted from search.")
                            } else {
                                ForEach(matches, id: \.path) { entry in
                                    row(entry, root: root, parent: nil)
                                }
                            }
                        }
                        .listStyle(.plain)
                    }
                }
            }
            .navigationTitle(((model.active ?? cwd) as NSString).lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "Search workspace files")
            .toolbar {
                if let active = model.active, active != model.root && query.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Parent Folder", systemImage: "chevron.left") {
                            guard let index = model.columns.firstIndex(of: active), index > 0 else { return }
                            withAnimation(.snappy) {
                                model.columns.removeSubrange(index...)
                                model.openRequest += 1
                            }
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("Options", systemImage: "ellipsis.circle") {
                        Toggle("Show Hidden Files", isOn: $model.hidden)
                        Button("Refresh", systemImage: "arrow.clockwise") { model.refresh() }
                    }
                    .disabled(!ready)
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .onChange(of: model.hidden) { model.refresh() }
        .onChange(of: ready) { if ready { model.refresh() } }
        .task(id: "\(ready)|\(model.revision)") {
            if ready && model.root == nil { await model.load(codex, cwd: cwd, path: nil) }
        }
        .task(id: pendingReference?.path) {
            guard let entry = pendingReference, let root = model.root else { return }
            do {
                _ = try await codex.browserFileInfo(path: entry.path, root: root)
                try Task.checkCancellation()
                addToChat(entry.path, entry.name)
                dismiss()
            } catch {
                if !Task.isCancelled {
                    pendingReference = nil
                    referenceError = error.localizedDescription
                }
            }
        }
        .alert("Couldn’t add file", isPresented: Binding(
            get: { referenceError != nil }, set: { if !$0 { referenceError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(referenceError ?? "")
        }
        .fullScreenCover(item: $model.preview) { request in
            WorkspaceLinkedFilePreviewScreen(request: request, onDismiss: { model.preview = nil })
        }
        .task(id: "\(ready)|\(model.root ?? "")|\(model.revision)|\(query)") {
            guard ready, !query.isEmpty, let root = model.root else { return }
            searching = true
            searchError = nil
            do {
                try await Task.sleep(for: .milliseconds(250))
                let results = try await codex.fuzzyFileSearch(query: query, roots: [root],
                                                             cancellationToken: UUID().uuidString,
                                                             preserveExactPaths: true)
                try Task.checkCancellation()
                var seen = Set<String>()
                let entries: [WorkspaceDirectory.Entry] = results.compactMap { match in
                    guard match.root == root || match.root == root + "/" else { return nil }
                    let relative = match.path.hasPrefix(root + "/")
                        ? String(match.path.dropFirst(root.count + 1)) : match.path
                    let components = relative.split(separator: "/")
                    guard !relative.hasPrefix("/"), !components.contains(".."), !components.contains(".git"),
                          model.hidden || !components.contains(where: { $0.hasPrefix(".") }),
                          let name = components.last, seen.insert(relative).inserted else { return nil }
                    return WorkspaceDirectory.Entry(name: String(name), path: root + "/" + relative, kind: .file, size: nil)
                }
                matches = entries
                searching = false
                let links = try? await codex.browserSearchLinks(root: root, paths: entries.map(\.path))
                try Task.checkCancellation()
                if let links, !links.isEmpty {
                    matches = entries.map { entry in
                        guard let available = links[entry.path] else { return entry }
                        return WorkspaceDirectory.Entry(name: entry.name, path: entry.path,
                            kind: available ? .file : .unavailable, size: nil, isSymlink: true)
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                searchError = error.localizedDescription
            }
            searching = false
        }
    }

    private var columns: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let request = model.openRequest
            let columnWidth = width / max(1, floor(width / 250))
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(model.columns, id: \.self) { path in
                        column(path)
                            .frame(width: columnWidth, height: geometry.size.height)
                            .overlay(alignment: .trailing) { Divider() }
                            .id(path)
                    }
                }
                .scrollTargetLayout()
                // Wait for the new stack width before scrolling. Selecting a sibling
                // or reopening the same folder also needs a fresh scroll request.
                .onGeometryChange(for: Int.self) { geometry in
                    geometry.size.width > 0 ? request : -1
                } action: { request in
                    guard request > 0 else { return }
                    model.visible = model.columns.last
                    withAnimation(.snappy) { position.scrollTo(edge: .trailing) }
                }
            }
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition($position)
            .onScrollGeometryChange(for: Int.self) { metrics in
                guard columnWidth > 0 else { return 0 }
                return max(0, Int((metrics.visibleRect.maxX / columnWidth).rounded()) - 1)
            } action: { _, index in
                if model.columns.indices.contains(index) { model.visible = model.columns[index] }
            }
        }
    }

    private func column(_ path: String) -> some View {
        VStack(spacing: 0) {
            Text((path as NSString).lastPathComponent)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.bar)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    if let failure = model.failures[path] {
                        Text(failure).foregroundStyle(.secondary)
                        Button("Retry") { model.refresh() }
                    }
                    if let folder = model.folders[path] {
                        if folder.entries.isEmpty { Text("Empty folder").foregroundStyle(.secondary) }
                        ForEach(folder.entries) { entry in
                            row(entry, root: folder.root, parent: path)
                        }
                        if folder.hasMore && model.failures[path] == nil {
                            ProgressView()
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .task(id: folder.entries.count) {
                                    await model.load(codex, cwd: cwd, path: path, more: true)
                                }
                        }
                    } else if model.failures[path] == nil {
                        ProgressView()
                    }
                }
                .padding(6)
            }
        }
        .task(id: model.revision) {
            if model.folders[path] == nil { await model.load(codex, cwd: cwd, path: path) }
        }
    }

    private func row(_ entry: WorkspaceDirectory.Entry, root: String, parent: String?) -> some View {
        // Directory links navigate by resolved target, but copying should preserve the displayed path.
        let displayedPath = parent.map { $0 + "/" + entry.name } ?? entry.path
        let selected = parent.map { $0 != model.columns.last && model.selectedNames[$0] == entry.name } ?? false
        return Button {
            if entry.kind == .directory, let parent {
                model.open(entry, from: parent)
            } else {
                model.preview = WorkspaceFilePreviewRequest(browser: true, path: entry.path, currentWorkingDirectory: root)
            }
        } label: {
            HStack(spacing: 7) {
                Group {
                    if entry.kind == .file {
                        let style = WorkspaceFileTypeStyle.style(for: entry.name)
                        OutpostIcon.image(systemName: style.symbolName).foregroundStyle(style.tint)
                    } else {
                        Image(systemName: entry.kind == .directory ? "folder.fill" : "link")
                            .foregroundStyle(.tint)
                    }
                }
                .frame(width: 20)
                .overlay(alignment: .bottomLeading) {
                    if entry.isSymlink == true {
                        Image(systemName: "arrow.turn.up.right")
                            .font(.system(size: 9, weight: .heavy))
                            .foregroundStyle(.primary)
                            .frame(width: 13, height: 13)
                            .background(Color(uiColor: .systemBackground), in: Circle())
                            .offset(x: -3, y: 3)
                    }
                }
                .accessibilityHidden(true)
                VStack(alignment: .leading) {
                    Text(entry.name).lineLimit(1).truncationMode(.middle)
                    if parent == nil {
                        Text(String(entry.path.dropFirst(root.count + 1)))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if entry.kind == .directory {
                    Image(systemName: "chevron.right").font(.caption2.bold()).foregroundStyle(.secondary)
                }
            }
            .font(.subheadline)
            .padding(.horizontal, 8)
            .frame(minHeight: 36)
            .background(selected ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(entry.isSymlink == true ? "Symbolic link" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(entry.kind == .unavailable)
        .contextMenu {
            if entry.isSymlink == true { Text("Symbolic link") }
            if let size = entry.size {
                Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
            }
            if entry.kind == .file {
                Button("Add to Chat", systemImage: "text.bubble") {
                    if parent == nil {
                        pendingReference = entry
                    } else {
                        addToChat(entry.path, entry.name)
                        dismiss()
                    }
                }
            }
            Button("Copy Relative Path", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = String(displayedPath.dropFirst(root.count + 1))
            }
            Button("Copy Absolute Path", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = displayedPath
            }
        }
    }
}

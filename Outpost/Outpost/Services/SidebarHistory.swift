import Foundation
import Observation

enum SidebarHistoryQuery: Hashable {
    case chats
    case folder([String])
    case project(String, legacyPaths: [String])
    case unassigned([String])
    case section(String)
    case search(String)
}

// One cursor per folder, section or search. The sidebar owns these for the current Mac.
@MainActor @Observable
final class SidebarHistory {
    private(set) var cursor: JSONValue = .null
    private(set) var loading = false
    private(set) var failed = false
    private(set) var exhausted = false
    private(set) var matches: [CodexThread] = []
    private(set) var query: SidebarHistoryQuery

    init(_ query: SidebarHistoryQuery) {
        self.query = query
    }

    func load(using codex: CodexService, projectlessRootPaths: [String] = []) async {
        guard codex.isConnected, !loading, !exhausted else { return }
        let mac = codex.currentMacScopedPersistenceDeviceId
        loading = true
        failed = false
        defer { loading = false }
        do {
            // Skip pages already present in the recent window.
            repeat {
                try Task.checkCancellation()
                let previous = matches
                let page = try await codex.sidebarPage(query, cursor: cursor) { rows in
                    guard mac == codex.currentMacScopedPersistenceDeviceId, codex.isConnected else { return }
                    let hidden = codex.locallyDeletedThreadIDs.union(codex.locallyArchivedThreadIDs)
                    var seen = Set(self.matches.map(\.id))
                    self.matches += rows.filter { !hidden.contains($0.id) && seen.insert($0.id).inserted }
                }
                try Task.checkCancellation()
                guard mac == codex.currentMacScopedPersistenceDeviceId, codex.isConnected else { return }
                exhausted = page.nextCursor == .null || page.nextCursor == cursor
                cursor = page.nextCursor
                // Fetch assigned chats first, then older chats that only have a cwd.
                if exhausted, case .project(_, let paths) = query, !paths.isEmpty {
                    query = .unassigned(paths)
                    cursor = .null
                    exhausted = false
                }
                let hidden = codex.locallyDeletedThreadIDs.union(codex.locallyArchivedThreadIDs)
                var seen = Set(previous.map(\.id))
                // Unassigned threads can also belong to legacy project folders.
                // Filter before checking for new rows so those pages don't stop pagination.
                let candidates = query == .chats
                    ? SidebarThreadGrouping.threadsForScope(.chats, from: page.threads, projectlessRootPaths: projectlessRootPaths)
                    : page.threads
                let rows = candidates.filter { !hidden.contains($0.id) && seen.insert($0.id).inserted }
                if case .search = query {
                    // Partial hits can fall outside the final sorted page.
                    matches = previous + rows
                    break
                }
                let added = rows.filter { codex.thread(for: $0.id) == nil }
                if !added.isEmpty {
                    codex.appendSidebarHistory(added)
                    break
                }
            } while !exhausted
        } catch {
            failed = !Task.isCancelled
        }
    }
}

// Search the device snapshot independently of the Mac's thread/list results.
@concurrent
func sidebarMessageMatches(_ query: String, in histories: [String: [CodexMessage]]) async throws -> Set<String> {
    guard !query.isEmpty else { return [] }
    var matches = Set<String>()
    for (id, messages) in histories {
        for message in messages.reversed() {
            try Task.checkCancellation()
            guard message.role != .system else { continue }
            if message.text.localizedCaseInsensitiveContains(query) {
                matches.insert(id)
                break
            }
        }
    }
    return matches
}

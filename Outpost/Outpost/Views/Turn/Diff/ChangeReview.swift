import Foundation

// A captured turn must never fall back to the current working tree for a missing patch.
struct ChangeReview {
    let files: [GitFileDiffSummary]
    let additions: Int
    let deletions: Int
    let loadPatch: (String) async throws -> String?

    init(files: [GitFileDiffSummary], loadPatch: @escaping (String) async throws -> String?) {
        self.files = files
        additions = files.reduce(0) { $0 + $1.additions }
        deletions = files.reduce(0) { $0 + $1.deletions }
        self.loadPatch = loadPatch
    }

    static func repository(_ git: GitActionsService, commit: String? = nil) async throws -> Self {
        let files = try await git.changedFiles(commit: commit)
        return Self(files: files) { try await git.filePatch(file: $0, commit: commit) }
    }

    static func lastTurn(codex: CodexService, threadID: String) async -> Self {
        let messages = codex.messages(for: threadID)
        var parts: [TurnDiffPresentationBuilder.UnifiedDiffChunk] = []
        if let message = messages.last(where: { $0.turnId?.isEmpty == false }), let turnID = message.turnId {
            if let patch = codex.aiChangeSet(forAssistantMessage: message)?.forwardUnifiedPatch, !patch.isEmpty {
                parts = await Task.detached {
                    TurnDiffPresentationBuilder.splitUnifiedDiffByFile(patch)
                }.value
            }
            if parts.isEmpty, let snapshot = FileChangeStatusSnapshot.turnSnapshot(from: messages, turnID: turnID) {
                parts = PerFileDiffChunkCache.chunks(messageID: snapshot.messageID, bodyText: snapshot.detailBodyText,
                                                    entries: snapshot.entries).map {
                    .init(path: $0.path, action: $0.action, additions: $0.additions, deletions: $0.deletions, diff: $0.diffCode)
                }
            }
        }
        // Multiple edits to a file stay together, in the order they were recorded.
        let grouped = Dictionary(grouping: parts, by: \.path)
        let files = grouped.keys.sorted().map { path in
            let edits = grouped[path] ?? []
            return GitFileDiffSummary(id: path, additions: edits.reduce(0) { $0 + $1.additions },
                                      deletions: edits.reduce(0) { $0 + $1.deletions },
                                      binary: edits.contains { $0.diff.contains("\nGIT binary patch\n") })
        }
        return Self(files: files) { path in grouped[path]?.map(\.diff).joined(separator: "\n") ?? "" }
    }
}

@Observable
final class ReviewLoad<Value> {
    private(set) var value: Value?
    private(set) var error: String?
    private var requestID = UUID()

    func load(_ fetch: () async throws -> Value) async {
        let id = UUID()
        requestID = id
        error = nil
        do {
            let result = try await fetch()
            guard id == requestID, !Task.isCancelled else { return }
            value = result
        } catch {
            guard id == requestID, !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }
}

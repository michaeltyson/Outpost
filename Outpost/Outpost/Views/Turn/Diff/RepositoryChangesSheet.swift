import SwiftUI

struct RepositoryChangesSheet: View {
    let codex: CodexService
    let branch: String
    let workingDirectory: String?
    let threadID: String?

    @Environment(\.dismiss) private var dismiss
    @State private var turn = ReviewLoad<ChangeReview>()
    @State private var local = ReviewLoad<ChangeReview>()
    @State private var history = ReviewLoad<[GitHistoryEntry]>()
    @State private var query = ""

    private var git: GitActionsService { GitActionsService(codex: codex, workingDirectory: workingDirectory) }

    var body: some View {
        NavigationStack {
            List {
                if query.isEmpty {
                    Section {
                        if threadID != nil {
                            summary("Last Turn", icon: "clock.arrow.circlepath", color: .indigo,
                                    empty: "No edits recorded", state: turn)
                        }
                        summary("Uncommitted", icon: "square.and.pencil", color: .orange,
                                empty: "Working tree clean", state: local)
                    }
                }
                Section {
                    if let error = history.error {
                        ReviewFailure(message: error) { await history.load(git.recentCommits) }
                    } else if let commits = history.value {
                        timeline(commits)
                    } else {
                        ProgressView("Loading commits…")
                    }
                } header: {
                    HStack {
                        Text("Recent Commits")
                        Spacer()
                        if !branch.isEmpty {
                            Label(branch, systemImage: "arrow.triangle.branch")
                                .lineLimit(1).truncationMode(.middle)
                        }
                    }
                    .font(AppFont.footnote(weight: .semibold))
                    .textCase(nil)
                }
            }
            .contentMargins(.top, 8, for: .scrollContent)
            .navigationTitle("Changes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
            }
            .searchable(text: $query, prompt: "Search commits, authors or hashes")
            .refreshable { await reload() }
            .task { await reload() }
        }
    }

    private func reload() async {
        async let commits: Void = history.load(git.recentCommits)
        async let working: Void = local.load { try await ChangeReview.repository(git) }
        if let threadID {
            await turn.load { await ChangeReview.lastTurn(codex: codex, threadID: threadID) }
        }
        _ = await (commits, working)
    }

    @ViewBuilder
    private func summary(_ title: String, icon: String, color: Color, empty: String, state: ReviewLoad<ChangeReview>) -> some View {
        let row = HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.body.weight(.medium))
                .foregroundStyle(color)
                .frame(width: 36, height: 36)
                .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(AppFont.body(weight: .semibold))
                if let review = state.value {
                    if review.files.isEmpty {
                        Text(empty).font(AppFont.footnote()).foregroundStyle(.secondary)
                    } else {
                        ReviewTotals(review: review)
                    }
                }
            }
            Spacer(minLength: 0)
            if state.value == nil && state.error == nil { ProgressView() }
        }
        .padding(.vertical, 6)
        if let error = state.error {
            row
            ReviewFailure(message: error) { await reload() }
        } else if let review = state.value, !review.files.isEmpty {
            NavigationLink { FileReviewScreen(title: title, review: review) } label: { row }
        } else {
            row
        }
    }

    @ViewBuilder
    private func timeline(_ commits: [GitHistoryEntry]) -> some View {
        let matches = query.isEmpty ? commits : commits.filter {
            [$0.subject, $0.author ?? "", $0.id].contains { $0.localizedCaseInsensitiveContains(query) }
        }
        if matches.isEmpty {
            if query.isEmpty {
                Text("No commits yet").foregroundStyle(.secondary)
            } else {
                ContentUnavailableView.search(text: query)
            }
        }
        ForEach(matches) { commit in
            NavigationLink {
                CommitReviewScreen(git: git, commit: commit)
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    VStack(spacing: 0) {
                        Rectangle().fill(.quaternary).frame(height: 20).opacity(commit.id == matches.first?.id ? 0 : 1)
                        Circle().strokeBorder(commit.id == commits.first?.id ? Color.accentColor : Color.secondary, lineWidth: 2)
                            .frame(width: 10, height: 10).padding(.vertical, 3)
                        Rectangle().fill(.quaternary).opacity(commit.id == matches.last?.id ? 0 : 1)
                    }
                    .frame(width: 2).padding(.horizontal, 4)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(commit.subject).font(AppFont.subheadline(weight: .medium)).lineLimit(3)
                        CommitMetadata(commit: commit)
                    }
                    .padding(.vertical, 15)
                }
            }
            .listRowInsets(EdgeInsets(top: 0, leading: 18, bottom: 0, trailing: 16))
            .listRowSeparator(.hidden)
            .contextMenu {
                Button("Copy Commit Hash", systemImage: "doc.on.doc") { UIPasteboard.general.string = commit.id }
            }
        }
    }
}

struct CommitMetadata: View {
    let commit: GitHistoryEntry

    var body: some View {
        HStack(spacing: 8) {
            Text(String(commit.id.prefix(7))).font(AppFont.mono(.caption))
            if let author = commit.author { Text(author).lineLimit(1) }
            Spacer(minLength: 0)
            if let date = commit.date {
                Text(date, format: .relative(presentation: .numeric, unitsStyle: .abbreviated))
                    .layoutPriority(1)
            }
        }
        .font(AppFont.caption())
        .foregroundStyle(.secondary)
    }
}

struct ReviewTotals: View {
    let review: ChangeReview

    var body: some View {
        HStack(spacing: 10) {
            Text(review.files.count == 1 ? "1 file" : "\(review.files.count) files")
                .font(AppFont.footnote()).foregroundStyle(.secondary)
            if review.additions + review.deletions > 0 {
                DiffCountsLabel(additions: review.additions, deletions: review.deletions).font(AppFont.mono(.caption))
            }
        }
    }
}

struct ReviewFailure: View {
    let message: String
    let retry: () async -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(message).font(AppFont.footnote()).foregroundStyle(.secondary)
            Button("Try Again") { Task { await retry() } }.buttonStyle(.borderless)
        }
    }
}

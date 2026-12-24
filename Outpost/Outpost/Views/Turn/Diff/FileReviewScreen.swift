import SwiftUI

struct CommitReviewScreen: View {
    let git: GitActionsService
    let commit: GitHistoryEntry
    @State private var state = ReviewLoad<ChangeReview>()

    var body: some View {
        Group {
            if let review = state.value {
                FileReviewScreen(title: "Commit", review: review, commit: commit)
            } else if let error = state.error {
                ReviewFailure(message: error, retry: load).padding()
            } else {
                ProgressView("Loading files…")
            }
        }
        .task {
            if state.value == nil && state.error == nil { await load() }
        }
    }

    private func load() async {
        await state.load { try await ChangeReview.repository(git, commit: commit.id) }
    }
}

struct FileReviewScreen: View {
    let title: String
    let review: ChangeReview
    var commit: GitHistoryEntry?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var query = ""
    @State private var expanded: Set<String> = []
    @State private var didOpen = false

    var body: some View {
        let files = query.isEmpty ? review.files : review.files.filter { $0.id.localizedCaseInsensitiveContains(query) }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if let commit {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(commit.subject).font(AppFont.headline(weight: .semibold)).textSelection(.enabled)
                        CommitMetadata(commit: commit)
                    }
                    Divider()
                }
                HStack {
                    if query.isEmpty {
                        ReviewTotals(review: review)
                    } else {
                        Text("\(files.count) of \(review.files.count) files").font(AppFont.footnote()).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !expanded.isEmpty && review.files.count > 1 {
                        Button("Collapse All") { expanded.removeAll() }.font(AppFont.footnote(weight: .medium))
                    }
                }
                if files.isEmpty {
                    if query.isEmpty {
                        ContentUnavailableView("No file changes", systemImage: "doc")
                    } else {
                        ContentUnavailableView.search(text: query)
                    }
                }
                ForEach(files) { file in
                    ReviewFileRow(file: file, expanded: expanded.contains(file.id)) {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                            expanded.formSymmetricDifference([file.id])
                        }
                    } load: {
                        try await review.loadPatch(file.id)
                    }
                }
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "Find a file or folder")
        .scrollDismissesKeyboard(.immediately)
        .onAppear {
            guard !didOpen else { return }
            didOpen = true
            if review.files.count <= 3, let file = review.files.first(where: { !$0.binary }) {
                expanded.insert(file.id)
            }
        }
    }
}

private struct ReviewFileRow: View {
    let file: GitFileDiffSummary
    let expanded: Bool
    let toggle: () -> Void
    let load: () async throws -> String?
    private enum Preview {
        case patch(String)
        case unavailable(String)
    }

    @State private var preview = ReviewLoad<Preview>()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if file.binary {
                header
            } else {
                Button(action: toggle) { header }
                    .buttonStyle(.plain)
                    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            }
            if expanded {
                Divider()
                if let error = preview.error {
                    ReviewFailure(message: error, retry: fetch).padding()
                } else if let content = preview.value {
                    switch content {
                    case .unavailable(let message):
                        Text(message).font(AppFont.footnote()).foregroundStyle(.secondary).padding()
                    case .patch(let patch):
                        UnifiedDiffView(diffCode: patch)
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity).padding()
                }
            }
        }
        .task(id: expanded) {
            if expanded && preview.value == nil && preview.error == nil { await fetch() }
        }
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var header: some View {
        let path = file.id as NSString
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(path.lastPathComponent).font(AppFont.subheadline(weight: .semibold))
                    .lineLimit(1).truncationMode(.middle)
                if !path.deletingLastPathComponent.isEmpty {
                    Text(path.deletingLastPathComponent).font(AppFont.caption()).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.head)
                }
            }
            Spacer(minLength: 0)
            if file.binary {
                Text("Binary").font(AppFont.caption()).foregroundStyle(.secondary)
            } else {
                if file.additions + file.deletions > 0 {
                    DiffCountsLabel(additions: file.additions, deletions: file.deletions).font(AppFont.mono(.caption))
                }
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .frame(minHeight: 50).contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func fetch() async {
        await preview.load {
            guard let patch = try await load(), TurnDiffRenderingPolicy.canRenderDetails(patch) else {
                return .unavailable("This diff is too large to preview on your phone.")
            }
            return patch.isEmpty ? .unavailable("No text preview available.") : .patch(patch)
        }
    }
}

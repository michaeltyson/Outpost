// Modified by Michael Tyson for Outpost.
// FILE: WorkspaceImagePreview.swift
// Purpose: Loads, caches, and presents workspace image/text previews from assistant links.
// Layer: Turn UI preview service
// Exports: AssistantWorkspaceImagePreviewScreen, WorkspaceLinkedFilePreviewScreen, WorkspaceImagePreviewCache
// Depends on: Foundation, ImageIO, Runestone, SwiftUI, UIKit, CodexService workspace preview APIs

import Foundation
import ImageIO
import OSLog
import QuickLook
import Runestone
import SwiftUI
import TreeSitterBashRunestone
import TreeSitterCPPRunestone
import TreeSitterCRunestone
import TreeSitterCSSRunestone
import TreeSitterCSharpRunestone
import TreeSitterGoRunestone
import TreeSitterHTMLRunestone
import TreeSitterJavaRunestone
import TreeSitterJavaScriptRunestone
import TreeSitterJSONRunestone
import TreeSitterMarkdownRunestone
import TreeSitterPythonRunestone
import TreeSitterRubyRunestone
import TreeSitterRustRunestone
import TreeSitterSQLRunestone
import TreeSitterSwiftRunestone
import TreeSitterTOMLRunestone
import TreeSitterTSXRunestone
import TreeSitterTypeScriptRunestone
import TreeSitterYAMLRunestone
import UIKit
import WebKit

struct AssistantWorkspaceImagePreviewRequest: Identifiable {
    let id = UUID()
    let reference: AssistantMarkdownImageReference
    let currentWorkingDirectory: String?
    let initialPayload: PreviewImagePayload?
}

struct WorkspaceFilePreviewRequest: Identifiable, Equatable {
    var browser = false
    let path: String
    let currentWorkingDirectory: String?

    var id: String {
        "\(currentWorkingDirectory ?? "")|\(path)"
    }
}

fileprivate enum WorkspaceLinkedFilePreviewKind {
    case attachment
    case image
    case text
}

enum WorkspaceFileLinkResolver {
    private static let textFileExtensions: Set<String> = [
        "bash", "c", "cc", "cjs", "cpp", "cs", "css", "go", "h", "htm", "html", "java",
        "js", "json", "jsx", "kt", "m", "markdown", "md", "mjs", "mm", "py", "rb", "rs",
        "scss", "sh", "sql", "swift", "toml", "ts", "tsx", "txt", "xml", "yaml",
        "yml", "zsh"
    ]
    private static let imageFileExtensions: Set<String> = [
        "gif", "heic", "heif", "jpeg", "jpg", "png", "svg", "webp"
    ]
    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    // Converts markdown link destinations into local paths the paired Mac can read.
    static func localPath(from url: URL) -> String? {
        if url.isFileURL {
            return normalizedPath(url.path)
        }

        guard url.scheme == nil else {
            return nil
        }

        let rawValue = url.absoluteString.removingPercentEncoding ?? url.absoluteString
        return normalizedPath(rawValue)
    }

    fileprivate static func preferredPreviewKind(for path: String) -> WorkspaceLinkedFilePreviewKind {
        let fileExtension = (path as NSString).pathExtension.lowercased()
        if imageFileExtensions.contains(fileExtension) { return .image }
        if textFileExtensions.contains(fileExtension) || fileExtension.isEmpty { return .text }
        return .attachment
    }

    private static func normalizedPath(_ value: String) -> String? {
        let trimmed = stripLineSuffix(from: stripFragmentAndQuery(from: value))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("#"),
              !trimmed.contains("\n"),
              !trimmed.contains("\r") else {
            return nil
        }
        guard isLocalPathCandidate(trimmed) else {
            return nil
        }
        return trimmed
    }

    private static func isLocalPathCandidate(_ value: String) -> Bool {
        if value.hasPrefix("/") || value.hasPrefix("./") || value.hasPrefix("../") {
            return true
        }
        guard !looksLikeSchemeLessWebURL(value) else {
            return false
        }

        if value.contains("/") { return true }
        let range = NSRange(value.startIndex..., in: value)
        return linkDetector?.firstMatch(in: value, range: range)?.range != range
    }

    private static func looksLikeSchemeLessWebURL(_ value: String) -> Bool {
        guard value.contains("/") else {
            return false
        }
        guard let firstComponent = value.split(separator: "/", maxSplits: 1).first else {
            return false
        }
        return firstComponent.contains(".")
            && !firstComponent.hasPrefix(".")
            && !firstComponent.hasSuffix(".")
    }

    private static func stripFragmentAndQuery(from value: String) -> String {
        guard let boundary = value.firstIndex(where: { $0 == "#" || $0 == "?" }) else {
            return value
        }
        return String(value[..<boundary])
    }

    private static func stripLineSuffix(from value: String) -> String {
        var normalized = value
        if let range = normalized.range(of: #":\d+(?::\d+)?$"#, options: .regularExpression) {
            normalized.removeSubrange(range)
        }
        return normalized
    }
}

private struct WorkspacePreviewChromeButton: View {
    let systemName: String
    let accessibilityLabel: String
    let action: () -> Void

    var body: some View {
        Button {
            HapticFeedback.shared.triggerImpactFeedback(style: .light)
            action()
        } label: {
            OutpostIcon.image(systemName: systemName)
                .font(AppFont.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 38, height: 38)
                .adaptiveGlass(.regular, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }
}

private struct WorkspacePreviewTitlePill: View {
    let title: String

    var body: some View {
        Text(title)
            .font(AppFont.subheadline(weight: .semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .padding(.horizontal, 14)
            .frame(height: 38)
            .adaptiveGlass(.regular, in: Capsule())
    }
}

private struct WorkspacePreviewRetryButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Retry", systemImage: "arrow.clockwise")
                .font(AppFont.subheadline(weight: .semibold))
                .padding(.horizontal, 16)
                .frame(height: 40)
                .adaptiveGlass(.regular, in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

struct AssistantMarkdownImagePreviewButton: View {
    let reference: AssistantMarkdownImageReference
    let currentWorkingDirectory: String?

    @Environment(CodexService.self) private var codex
    @State private var previewRequest: AssistantWorkspaceImagePreviewRequest?
    @State private var loadedPreview: PreviewImagePayload?
    @State private var isAutoLoadingPreview = false
    @State private var didAttemptAutoPreviewLoad = false

    private static let cornerRadius: CGFloat = 18
    private static let maxWidth: CGFloat = 200

    var body: some View {
        Button {
            HapticFeedback.shared.triggerImpactFeedback(style: .light)
            openPreview()
        } label: {
            content
        }
        .buttonStyle(.plain)
        .task(id: autoPreviewLoadKey) {
            await loadPreviewAfterChatSettlesIfNeeded()
        }
        .fullScreenCover(item: $previewRequest) { request in
            AssistantWorkspaceImagePreviewScreen(
                reference: request.reference,
                currentWorkingDirectory: request.currentWorkingDirectory,
                initialPayload: request.initialPayload,
                onDismiss: { previewRequest = nil }
            )
        }
    }

    @ViewBuilder
    private var content: some View {
        if let loadedPreview {
            loadedImage(loadedPreview)
        } else {
            metadataCard
        }
    }

    private func loadedImage(_ payload: PreviewImagePayload) -> some View {
        Image(uiImage: payload.image)
            .resizable()
            .scaledToFit()
            .frame(maxWidth: Self.maxWidth, alignment: .leading)
            .clipShape(RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                    .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
    }

    private var metadataCard: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color.accentColor.opacity(0.12))
                if isAutoLoadingPreview {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(Color.accentColor)
                } else {
                    OutpostIcon.image(systemName: "photo")
                        .font(AppFont.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .frame(width: 32, height: 32)

            VStack(alignment: .leading, spacing: 2) {
                Text(reference.fileName.isEmpty ? "Generated image" : reference.fileName)
                    .font(AppFont.subheadline(weight: .semibold))
                    .foregroundStyle(.primary)
                Text(reference.path)
                    .font(AppFont.mono(.caption))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 0)

            OutpostIcon.image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(AppFont.system(size: 14, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .fill(Color(.secondarySystemBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .stroke(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
    }

    private func openPreview() {
        previewRequest = AssistantWorkspaceImagePreviewRequest(
            reference: reference,
            currentWorkingDirectory: currentWorkingDirectory,
            initialPayload: loadedPreview
        )
    }

    private var autoPreviewLoadKey: String {
        "\(reference.id)|\(codex.connectionPhase)"
    }

    private var canAutoLoadPreview: Bool {
        codex.connectionPhase == .connected && reference.canAutoPreview(currentWorkingDirectory: currentWorkingDirectory)
    }

    @MainActor
    private func loadPreviewAfterChatSettlesIfNeeded() async {
        guard canAutoLoadPreview,
              loadedPreview == nil,
              !isAutoLoadingPreview,
              !didAttemptAutoPreviewLoad else {
            return
        }

        do {
            // Give post-connect UI reconciliation a beat before starting image reads.
            try await Task.sleep(nanoseconds: 300_000_000)
            guard canAutoLoadPreview, loadedPreview == nil else { return }
            didAttemptAutoPreviewLoad = true
            isAutoLoadingPreview = true
            defer { isAutoLoadingPreview = false }
            loadedPreview = try await AssistantWorkspaceImagePreviewLoader.load(
                reference: reference,
                currentWorkingDirectory: currentWorkingDirectory,
                codex: codex
            )
        } catch {
            // Inline auto-load stays silent; the fullscreen sheet owns visible errors and retry.
        }
    }
}

private enum WorkspaceLinkedFilePreviewPayload {
    case attachment(URL)
    case image(PreviewImagePayload)
    case svg(WorkspaceSVGFilePreviewPayload)
    case text(WorkspaceTextFileReadResult)
}

struct WorkspaceLinkedFilePreviewScreen: View {
    let request: WorkspaceFilePreviewRequest
    let onDismiss: () -> Void

    @Environment(CodexService.self) private var codex
    @Environment(\.reconnectAction) private var reconnectAction

    private var bridgeReady: Bool { codex.isConnected && codex.isInitialized }

    @State private var previewURL: URL?
    @State private var wantsOriginal = false
    @State private var downloadOffer: (size: Int, version: String)?
    @State private var downloadOriginal = false
    @State private var downloadProgress: Double?
    @State private var sourcePreference: Bool?
    @State private var retryCount = 0
    @State private var isLoading = false
    @State private var payload: WorkspaceLinkedFilePreviewPayload?
    @State private var errorMessage: String?

    var body: some View {
        Group {
            switch payload {
            case .image(let imagePayload):
                ZoomableImagePreviewScreen(payload: imagePayload, onDismiss: onDismiss, onDownload: showOriginal)
            case .svg(let svgPayload):
                WorkspaceSVGFilePreviewScreen(payload: svgPayload, onDismiss: onDismiss, onDownload: showOriginal, onReload: {
                    Task { await loadPreview(force: true) }
                })
            case .text(let file):
                WorkspaceTextFileViewerScreen(file: file, sourcePreference: $sourcePreference, onDismiss: onDismiss, onDownload: showOriginal, onReload: {
                    Task { await loadPreview(force: true) }
                })
            case .attachment, nil:
                loadingOrErrorScreen
            }
        }
        .task(id: "\(request.id)|\(retryCount)") {
            await loadPreview()
        }
        .onChange(of: bridgeReady) { _, ready in
            if ready && payload == nil && !isLoading {
                retryCount += 1
            }
        }
        .onDisappear {
            if case .attachment(let url) = payload {
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                payload = nil
            }
        }
    }

    private var loadingOrErrorScreen: some View {
        ZStack(alignment: .top) {
            Color(.systemBackground)
                .ignoresSafeArea()

            VStack(spacing: 16) {
                Spacer(minLength: 0)

                if case .attachment(let url) = payload {
                    Image(systemName: "doc")
                        .font(.largeTitle)
                    Text(fileName)
                        .font(AppFont.subheadline(weight: .semibold))
                    if QLPreviewController.canPreview(url as NSURL) {
                        Button("Preview") { previewURL = url }
                            .quickLookPreview($previewURL)
                    }
                    ShareLink(item: url) {
                        Label("Share or Save", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.borderedProminent)
                } else if !bridgeReady && (codex.isConnecting || codex.isConnected) {
                    ProgressView("Connecting to Mac…")
                } else if !bridgeReady {
                    Text("Connect to your Mac to open this file.")
                    if codex.hasReconnectCandidate, let reconnectAction {
                        WorkspacePreviewRetryButton(action: reconnectAction)
                    }
                } else if let downloadProgress, isLoading {
                    ProgressView("Downloading \(fileName)", value: downloadProgress)
                        .frame(maxWidth: 320)
                    Button("Cancel", action: onDismiss)
                } else if let offer = downloadOffer, !downloadOriginal, !isLoading {
                    Text(errorMessage ?? "Open the original file to view or share it.")
                        .multilineTextAlignment(.center)
                    Button("Download \(ByteCountFormatter.string(fromByteCount: Int64(offer.size), countStyle: .file))") {
                        showOriginal()
                    }
                    .buttonStyle(.borderedProminent)
                } else if isLoading || errorMessage == nil {
                    ProgressView()
                        .controlSize(.large)
                    Text("Loading file")
                        .font(AppFont.subheadline(weight: .semibold))
                } else {
                    OutpostIcon.image(systemName: "doc.text")
                        .font(AppFont.system(size: 32, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(fileName)
                        .font(AppFont.subheadline(weight: .semibold))
                        .multilineTextAlignment(.center)
                    if let errorMessage {
                        Text(errorMessage)
                            .font(AppFont.caption())
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(5)
                    }
                    WorkspacePreviewRetryButton {
                        retryCount += 1
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 28)

            previewTopBar
                .padding(.horizontal, 18)
                .padding(.top, 18)
        }
    }

    private var previewTopBar: some View {
        HStack(spacing: 14) {
            WorkspacePreviewChromeButton(systemName: "xmark", accessibilityLabel: "Close file preview") {
                onDismiss()
            }

            WorkspacePreviewTitlePill(title: fileName)

            Spacer(minLength: 0)
        }
    }

    private var fileName: String {
        let basename = (request.path as NSString).lastPathComponent
        return basename.isEmpty ? "File" : basename
    }

    @MainActor
    private func loadPreview(force: Bool = false) async {
        guard !isLoading else { return }
        if payload != nil, !force {
            return
        }

        if force {
            payload = nil
        }
        guard bridgeReady else { return }
        isLoading = true
        errorMessage = nil
        downloadProgress = nil
        defer { isLoading = false }

        if request.browser && downloadOffer != nil && !downloadOriginal { return }
        if !downloadOriginal && !wantsOriginal {
            do {
                switch WorkspaceFileLinkResolver.preferredPreviewKind(for: request.path) {
                case .image: payload = try await loadVisualPayload(force: force)
                case .text: payload = .text(try await loadTextPayload())
                case .attachment: break
                }
            } catch {
                if request.browser { errorMessage = error.localizedDescription }
            }
            if payload != nil || Task.isCancelled || !bridgeReady { return }
        }

        // Browser transfers always require an explicit tap on the current file size.
        if request.browser && downloadOffer == nil {
            do {
                guard let root = request.currentWorkingDirectory else { return }
                downloadOffer = try await codex.browserFileInfo(path: request.path, root: root)
            } catch {
                errorMessage = error.localizedDescription
            }
            return
        }

        downloadProgress = 0
        do {
            let url = try await codex.downloadWorkspaceAttachment(
                path: request.path,
                cwd: request.currentWorkingDirectory,
                userInitiated: !request.browser,
                browserVersion: downloadOffer?.version
            ) { downloadProgress = $0 }
            if Task.isCancelled {
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                return
            }
            payload = .attachment(url)
        } catch {
            if request.browser {
                downloadOriginal = false
                downloadOffer = nil
            }
            errorMessage = error.localizedDescription
        }
    }

    private func showOriginal() {
        payload = nil
        wantsOriginal = true
        downloadOriginal = !request.browser || downloadOffer != nil
        retryCount += 1
    }

    @MainActor
    private func loadVisualPayload(force: Bool) async throws -> WorkspaceLinkedFilePreviewPayload {
        if WorkspaceSVGFilePreviewPayload.isSVGPath(request.path) {
            return .svg(try await loadSVGPayload())
        }
        return .image(try await loadImagePayload(force: force))
    }

    @MainActor
    private func loadImagePayload(force: Bool) async throws -> PreviewImagePayload {
        let imageReference = AssistantMarkdownImageReference(
            path: request.path,
            altText: fileName,
            occurrenceIndex: 0
        )
        return try await AssistantWorkspaceImagePreviewLoader.load(
            reference: imageReference,
            currentWorkingDirectory: request.currentWorkingDirectory,
            codex: codex,
            userInitiated: !request.browser,
            browser: request.browser,
            force: force
        )
    }

    @MainActor
    private func loadSVGPayload() async throws -> WorkspaceSVGFilePreviewPayload {
        let result = try await codex.readWorkspaceImage(
            path: request.path,
            cwd: request.currentWorkingDirectory,
            userInitiated: !request.browser,
            browser: request.browser
        )
        guard let data = result.data,
              let source = String(data: data, encoding: .utf8) else {
            throw CodexServiceError.invalidResponse("SVG preview response did not include readable SVG data.")
        }
        return WorkspaceSVGFilePreviewPayload(
            source: source,
            title: result.fileName.isEmpty ? fileName : result.fileName,
            path: result.path
        )
    }

    @MainActor
    private func loadTextPayload() async throws -> WorkspaceTextFileReadResult {
        try await codex.readWorkspaceTextFile(
            path: request.path,
            cwd: request.currentWorkingDirectory,
            userInitiated: !request.browser,
            browser: request.browser
        )
    }
}

private struct WorkspaceTextFileViewerScreen: View {
    let file: WorkspaceTextFileReadResult
    @Binding var sourcePreference: Bool?
    @State private var loadedPreview = false
    @State private var loadedSource = false
    @State private var sections: [ReaderSection] = []

    private struct ReaderSection: Identifiable {
        let id: Int
        let title: String?
        let markdown: PreparsedMarkdown

        // Use parsed, top-level headings so fenced examples never enter the outline.
        static func split(_ value: AttributedString) -> [Self] {
            var result: [Self] = []
            var start = value.startIndex
            var title: String?
            func append(until end: AttributedString.Index) {
                guard start < end else { return }
                let slice = AttributedString(value[start..<end])
                result.append(Self(id: result.count, title: title,
                                   markdown: PreparsedMarkdown(value: slice, revision: UUID().uuidString)))
            }
            for (intent, range) in value.runs[\.presentationIntent] {
                guard let intent, intent.components.count == 1,
                      case .header = intent.components[0].kind else { continue }
                append(until: range.lowerBound)
                start = range.lowerBound
                title = String(value[range].characters)
            }
            append(until: value.endIndex)
            return result
        }
    }
    @State private var previewFailed = false
    let onDismiss: () -> Void
    let onDownload: () -> Void
    let onReload: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var showsInfo = false
    @State private var isShowingCopiedConfirmation = false
    @State private var copyResetTask: Task<Void, Never>?

    // Large Markdown files require synchronous layout. Keep preview available on demand.
    private var showsSource: Bool {
        !supportsPreview || (sourcePreference ?? (documentLanguage == "markdown" && file.byteLength > 512 * 1024))
    }

    private var content: String {
        file.content ?? ""
    }

    @State private var hidden = false
    @State private var findRequested = false
    @State private var destination: Int?
    @AppStorage("fileViewer.wrap") private var wrap = false
    @AppStorage("fileViewer.size") private var size = 15
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.dynamicTypeSize) private var dynamicType

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                if !hidden || voiceOver {
                    toolbar(wide: geometry.size.width >= 580 && !dynamicType.isAccessibilitySize)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                ZStack {
                    if supportsPreview && (!showsSource || loadedPreview) {
                        documentPreview
                            .onAppear { loadedPreview = true }
                            .opacity(showsSource ? 0 : 1)
                            .allowsHitTesting(!showsSource)
                            .accessibilityHidden(showsSource)
                    }
                    if showsSource || loadedSource {
                        WorkspaceRunestoneCodeFileView(
                            content: content,
                            fileName: file.fileName,
                            colorScheme: colorScheme,
                            wrap: wrap, size: size, findRequested: $findRequested
                        )
                        .onAppear { loadedSource = true }
                        .opacity(showsSource ? 1 : 0)
                        .allowsHitTesting(showsSource)
                        .accessibilityHidden(!showsSource)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .simultaneousGesture(DragGesture(minimumDistance: 24).onEnded { gesture in
                    let delta = gesture.translation
                    guard abs(delta.height) > max(36, abs(delta.width)), !voiceOver else { return }
                    withAnimation(.easeOut(duration: 0.2)) { hidden = delta.height < 0 }
                })
                .simultaneousGesture(TapGesture().onEnded {
                    if hidden { withAnimation { hidden = false } }
                })
                .ignoresSafeArea(edges: .bottom)
            }
            .background(Color(WorkspaceRunestoneTheme.backgroundUIColor(for: colorScheme)))
            .onDisappear { copyResetTask?.cancel() }
        }
    }

    private func toolbar(wide: Bool) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .adaptiveGlass(in: Circle())
                .accessibilityLabel("Close")
                Spacer(minLength: 0)
                WorkspaceTextFilePreviewToolbarTitle(file: file)
                Spacer(minLength: 0)
                if wide && supportsPreview {
                    modePicker
                    Spacer(minLength: 0)
                }
                if !showsSource && sections.contains(where: { $0.title != nil }) {
                    Menu {
                        ForEach(sections) { section in
                            if let title = section.title {
                                Button(title) { destination = section.id }
                            }
                        }
                    } label: {
                        Image(systemName: "list.bullet").frame(width: 44, height: 44)
                    }
                    .adaptiveGlass(in: Circle())
                    .accessibilityLabel("Document Outline")
                }
                actions
            }
            if !wide && supportsPreview { modePicker }
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial)
    }

    private var modePicker: some View {
        Picker("Display mode", selection: Binding(get: { showsSource }, set: { sourcePreference = $0 })) {
            Text("Preview").tag(false)
            Text("Source").tag(true)
        }
        .pickerStyle(.segmented)
        .frame(maxWidth: 260)
    }

    private var actions: some View {
        Menu {
            Button("Find in Source", systemImage: "magnifyingglass") {
                sourcePreference = true
                findRequested = true
            }
            Button("Copy Contents", systemImage: "doc.on.doc", action: copyFileContents)
            ShareLink("Share Text", item: content)
            Button("Open or Save Original…", systemImage: "arrow.down.doc", action: onDownload)
            Section {
                ControlGroup {
                    Button("Smaller", systemImage: "textformat.size.smaller") { size -= 1 }.disabled(size <= 11)
                    Button("Reset Size (\(size) pt)") { size = 15 }
                    Button("Larger", systemImage: "textformat.size.larger") { size += 1 }.disabled(size >= 26)
                } label: { Label("Text Size", systemImage: "textformat.size") }
                .menuActionDismissBehavior(.disabled)
                if showsSource { Toggle("Word Wrap", isOn: $wrap) }
            }
            Button("File Information", systemImage: "info.circle") { showsInfo = true }
            Button("Reload File", systemImage: "arrow.clockwise", action: onReload)
        } label: {
            Image(systemName: isShowingCopiedConfirmation ? "checkmark" : "ellipsis")
                .frame(width: 44, height: 44)
        }
        .adaptiveGlass(in: Circle())
        .accessibilityLabel("File Actions")
        .popover(isPresented: $showsInfo) {
            ScrollView { WorkspaceTextFilePreviewHeader(file: file) }
                .scrollBounceBehavior(.basedOnSize)
                .frame(idealHeight: 200, maxHeight: 320)
                .padding()
                .frame(idealWidth: 360)
                .presentationCompactAdaptation(.popover)
        }
    }

    private var supportsPreview: Bool {
        !previewFailed && ["markdown", "html"].contains(documentLanguage)
    }

    private var documentLanguage: String {
        WorkspaceRunestoneLanguageResolver.languageID(for: file.fileName)
    }

    @ViewBuilder
    private var documentPreview: some View {
        if documentLanguage == "html" {
            WorkspaceStaticWebView(html: WorkspaceStaticWebView.document(content), zoom: CGFloat(size) / 15) {
                previewFailed = true
            }
            .background(Color.white)
        } else {
            markdownPreview
        }
    }

    private var markdownPreview: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    ForEach(sections) { section in
                        MarkdownTextView(
                            preparsed: section.markdown,
                            profile: .assistantProse,
                            enablesSelection: true,
                            constrainsToAvailableWidth: true,
                            usesScrollableCodeBlocks: true,
                            readerSize: CGFloat(size)
                        )
                        .id(section.id)
                    }
                }
                .frame(maxWidth: 680, alignment: .leading)
                .padding(20)
                .frame(maxWidth: .infinity)
                .background(Color.clear.contentShape(Rectangle()).onTapGesture {
                    if !hidden { withAnimation { hidden = true } }
                })
            }
            .onChange(of: destination) { _, id in
                guard let id else { return }
                proxy.scrollTo(id, anchor: .top)
                destination = nil
            }
        }
        .background(colorScheme == .dark ? Color(white: 0.075) : Color(uiColor: .systemBackground))
        .task(id: content) {
            // Parse the original file without chat-specific link and heading rewrites.
            do {
                let value = try UncachedMarkdownParser.shared.attributedString(for: content)
                sections = ReaderSection.split(value)
            } catch {
                previewFailed = true
            }
        }
    }

    private func copyFileContents() {
        UIPasteboard.general.string = content
        HapticFeedback.shared.triggerImpactFeedback(style: .light)
        withAnimation(.easeInOut(duration: 0.18)) {
            isShowingCopiedConfirmation = true
        }
        copyResetTask?.cancel()
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.18)) {
                isShowingCopiedConfirmation = false
            }
        }
    }
}

private struct WorkspaceSVGFilePreviewPayload: Equatable {
    let source: String
    let title: String
    let path: String

    static func isSVGPath(_ path: String) -> Bool {
        (path as NSString).pathExtension.lowercased() == "svg"
    }
}

private struct WorkspaceSVGFilePreviewScreen: View {
    let payload: WorkspaceSVGFilePreviewPayload
    let onDismiss: () -> Void
    let onDownload: () -> Void
    let onReload: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack(alignment: .top) {
            Color(.systemBackground)
                .ignoresSafeArea()

            WorkspaceSVGWebView(source: payload.source, colorScheme: colorScheme)
                .ignoresSafeArea()

            topBar
                .padding(.horizontal, 18)
                .padding(.top, 18)
                .zIndex(2)
        }
        .background(Color(.systemBackground))
    }

    private var topBar: some View {
        HStack(spacing: 14) {
            WorkspacePreviewChromeButton(systemName: "xmark", accessibilityLabel: "Close SVG preview") {
                onDismiss()
            }

            WorkspacePreviewTitlePill(title: payload.title.isEmpty ? "SVG" : payload.title)

            Spacer(minLength: 0)

            WorkspacePreviewChromeButton(systemName: "arrow.down.doc", accessibilityLabel: "Download original") {
                onDownload()
            }
            WorkspacePreviewChromeButton(systemName: "arrow.clockwise", accessibilityLabel: "Reload SVG preview") {
                onReload()
            }
        }
    }
}

private struct WorkspaceStaticWebView: UIViewRepresentable {
    let html: String
    var zoom: CGFloat = 1
    var onFailure: () -> Void = {}

    // Install restrictions before any file markup can initiate subresource loads.
    static func document(_ source: String) -> String {
        """
        <!doctype html>
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:; base-uri 'none'; form-action 'none'">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        \(source)
        """
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.allowsLinkPreview = false
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.minimumZoomScale = 1
        webView.scrollView.maximumZoomScale = 8
        webView.scrollView.bouncesZoom = true
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        webView.pageZoom = zoom
        guard context.coordinator.loadedHTML != html else { return }
        context.coordinator.loadedHTML = html
        context.coordinator.prepareForHTMLLoad()
        webView.loadHTMLString(html, baseURL: nil)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onFailure: onFailure)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        private let onFailure: () -> Void

        init(onFailure: @escaping () -> Void) {
            self.onFailure = onFailure
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { onFailure() }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            onFailure()
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            onFailure()
        }

        var loadedHTML: String?
        private var didAllowInitialNavigation = false

        func prepareForHTMLLoad() {
            didAllowInitialNavigation = false
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            if WorkspaceSVGPreviewSecurity.isExternalNavigationURL(navigationAction.request.url) {
                decisionHandler(.cancel)
                return
            }

            guard !didAllowInitialNavigation, navigationAction.navigationType == .other else {
                decisionHandler(.cancel)
                return
            }

            didAllowInitialNavigation = true
            decisionHandler(.allow)
        }
    }
}

// Hosts raw SVG markup in an isolated page so vector files preview as artwork, not source text.
struct WorkspaceSVGWebView: View {
    let source: String
    let colorScheme: ColorScheme

    var body: some View {
        WorkspaceStaticWebView(html: Self.htmlDocument(svgSource: source, isDark: colorScheme == .dark))
    }

    static func htmlDocument(svgSource: String, isDark: Bool) -> String {
        let background = isDark ? "#111114" : "#f7f7f8"
        let foreground = isDark ? "#f5f5f7" : "#111114"
        let sanitizedSVG = WorkspaceSVGPreviewSecurity.sanitizedSVGSource(svgSource)
        return """
        <!doctype html>
        <html>
        <head>
        <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=8">
        <meta http-equiv="Content-Security-Policy" content="\(WorkspaceSVGPreviewSecurity.contentSecurityPolicy)">
        <style>
        html, body {
          width: 100%;
          height: 100%;
          margin: 0;
          background: \(background);
          color: \(foreground);
        }
        body {
          display: grid;
          place-items: center;
          box-sizing: border-box;
          padding: 88px 20px 28px;
        }
        svg {
          max-width: 100%;
          max-height: 100%;
          width: auto;
          height: auto;
        }
        </style>
        </head>
        <body>
        \(sanitizedSVG)
        </body>
        </html>
        """
    }
}

// Renders an inline icon + filename + folder breadcrumb so the nav bar
// keeps the file in context without truncating the basename mid-word.
private struct WorkspaceTextFilePreviewToolbarTitle: View {
    let file: WorkspaceTextFileReadResult

    var body: some View {
        VStack(spacing: 1) {
            Text(displayName)
                .font(AppFont.subheadline(weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
            if let parent = parentDirectoryName {
                Text(parent)
                    .font(AppFont.caption2())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .frame(maxWidth: 220)
        .accessibilityElement(children: .combine)
    }

    private var displayName: String {
        file.fileName.isEmpty ? "File" : file.fileName
    }

    private var parentDirectoryName: String? {
        let parent = (file.path as NSString).deletingLastPathComponent
        let lastComponent = (parent as NSString).lastPathComponent
        guard !lastComponent.isEmpty, lastComponent != "/" else { return nil }
        return lastComponent
    }
}

// File details for the toolbar popover.
private struct WorkspaceTextFilePreviewHeader: View {
    let file: WorkspaceTextFileReadResult

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            WorkspaceFileTypeIcon(fileName: displayName)

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(displayName)
                        .font(AppFont.headline(weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if let languageBadgeTitle {
                        Text(languageBadgeTitle)
                            .font(AppFont.caption2(weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(Color.primary.opacity(0.06))
                            )
                    }
                }

                Text(displayPath)
                    .font(AppFont.mono(.caption))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)

                metadataChips
                    .padding(.top, 2)
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var displayName: String {
        file.fileName.isEmpty ? "File" : file.fileName
    }

    // Collapses the device home directory to `~` so long absolute paths stay readable.
    private var displayPath: String {
        let path = file.path
        let home = NSHomeDirectory()
        if !home.isEmpty, path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        if path == home { return "~" }
        return path
    }

    private var languageBadgeTitle: String? {
        let languageID = WorkspaceRunestoneLanguageResolver.languageID(for: displayName)
        guard languageID != "plain" else { return nil }
        switch languageID {
        case "cpp": return "C++"
        case "csharp": return "C#"
        case "javascript": return "JavaScript"
        case "typescript": return "TypeScript"
        case "jsx": return "JSX"
        case "tsx": return "TSX"
        case "html": return "HTML"
        case "css": return "CSS"
        case "json": return "JSON"
        case "sql": return "SQL"
        case "yaml": return "YAML"
        case "toml": return "TOML"
        default: return languageID.capitalized
        }
    }

    @ViewBuilder
    private var metadataChips: some View {
        HStack(spacing: 6) {
            metadataChip(text: ByteCountFormatter.string(fromByteCount: Int64(file.byteLength), countStyle: .file))
            if let lineCount = file.lineCount {
                metadataChip(text: "\(lineCount) line\(lineCount == 1 ? "" : "s")")
            }
            metadataChip(text: file.encoding.uppercased())
        }
    }

    private func metadataChip(text: String) -> some View {
        Text(text)
            .font(AppFont.caption2(weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )
    }
}

// Small rounded badge with a language-aware glyph that sits next to the file name.
struct WorkspaceFileTypeIcon: View {
    let fileName: String

    var body: some View {
        let style = WorkspaceFileTypeStyle.style(for: fileName)
        ZStack {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(style.tint.opacity(0.14))
            OutpostIcon.image(systemName: style.symbolName)
                .font(AppFont.system(size: 17, weight: .semibold))
                .foregroundStyle(style.tint)
        }
        .frame(width: 38, height: 38)
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(style.tint.opacity(0.18), lineWidth: 0.5)
        )
        .accessibilityHidden(true)
    }
}

enum WorkspaceFileTypeStyle {
    struct Style {
        let symbolName: String
        let tint: Color
    }

    static func style(for fileName: String) -> Style {
        let languageID = WorkspaceRunestoneLanguageResolver.languageID(for: fileName)
        switch languageID {
        case "swift": return Style(symbolName: "swift", tint: .orange)
        case "javascript": return Style(symbolName: "curlybraces", tint: .yellow)
        case "jsx": return Style(symbolName: "curlybraces", tint: .cyan)
        case "typescript": return Style(symbolName: "curlybraces", tint: .blue)
        case "tsx": return Style(symbolName: "curlybraces", tint: .indigo)
        case "python": return Style(symbolName: "chevron.left.forwardslash.chevron.right", tint: .blue)
        case "ruby": return Style(symbolName: "diamond.fill", tint: .red)
        case "rust": return Style(symbolName: "gearshape.fill", tint: .orange)
        case "go": return Style(symbolName: "g.circle.fill", tint: .cyan)
        case "c": return Style(symbolName: "c.circle.fill", tint: .indigo)
        case "cpp": return Style(symbolName: "c.circle.fill", tint: .purple)
        case "csharp": return Style(symbolName: "c.circle.fill", tint: .green)
        case "java": return Style(symbolName: "cup.and.saucer.fill", tint: .brown)
        case "html": return Style(symbolName: "chevron.left.forwardslash.chevron.right", tint: .orange)
        case "css": return Style(symbolName: "paintbrush.pointed.fill", tint: .blue)
        case "json": return Style(symbolName: "curlybraces.square.fill", tint: .green)
        case "markdown": return Style(symbolName: "text.book.closed.fill", tint: .indigo)
        case "yaml", "toml": return Style(symbolName: "list.bullet.indent", tint: .gray)
        case "sql": return Style(symbolName: "cylinder.split.1x2.fill", tint: .teal)
        case "bash": return Style(symbolName: "terminal.fill", tint: .green)
        default: return Style(symbolName: "doc.text.fill", tint: .accentColor)
        }
    }
}

// Hosts Runestone's native code viewer so workspace files get line numbers, selection, and syntax colors.
private struct WorkspaceRunestoneCodeFileView: UIViewRepresentable {
    let content: String
    let fileName: String
    let colorScheme: ColorScheme

    let wrap: Bool
    let size: Int
    @Binding var findRequested: Bool

    private static let highlightedTextMaxUTF8Bytes = 512 * 1024

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    // Runestone constructs DefaultTheme before we can supply our own theme.
    // Its initializer force-unwraps each of these colors from Bundle.module.
    private static func canLoadDefaultTheme() -> Bool {
        let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Outpost", category: "CodePreview")
        let url = Bundle.main.bundleURL.appendingPathComponent("Runestone_Runestone.bundle")
        guard let bundle = Bundle(url: url) else {
            logger.error("Using plain text because the Runestone bundle is unavailable")
            return false
        }
        let colors = [
            "foreground", "gutter_background", "gutter_hairline", "line_number",
            "current_line", "line_number_current_line", "invisible_characters",
            "page_guide_hairline", "page_guide_background", "marked_text", "selection"
        ]
        for color in colors where UIColor(named: "theme_" + color, in: bundle, compatibleWith: nil) == nil {
            let hasCatalog = bundle.url(forResource: "Assets", withExtension: "car") != nil
            logger.error("Runestone color \(color, privacy: .public) unavailable. Assets.car present \(hasCatalog)")
            return false
        }
        return true
    }

    func makeUIView(context _: Context) -> UIScrollView {
        guard Self.canLoadDefaultTheme() else {
            let plain = UITextView()
            plain.isEditable = false
            plain.isSelectable = true
            plain.textContainerInset = UIEdgeInsets(top: 14, left: 10, bottom: 14, right: 18)
            if #available(iOS 16.0, *) {
                plain.isFindInteractionEnabled = true
            }
            return plain
        }
        let textView = TextView(frame: .zero)
        configure(textView)
        return textView
    }

    func updateUIView(_ view: UIScrollView, context: Context) {
        if findRequested {
            DispatchQueue.main.async {
                guard findRequested, view.window != nil else { return }
                findRequested = false
                let interaction = (view as? UITextView)?.findInteraction ?? (view as? TextView)?.findInteraction
                interaction?.presentFindNavigator(showingReplace: false)
            }
        }
        if let plain = view as? UITextView {
            if plain.textContainer.widthTracksTextView != wrap {
                plain.textContainer.widthTracksTextView = wrap
                if !wrap { plain.textContainer.size.width = .greatestFiniteMagnitude }
            }
            let theme = WorkspaceRunestoneTheme(colorScheme: colorScheme, size: size)
            plain.font = theme.font
            plain.textColor = theme.textColor
            plain.backgroundColor = WorkspaceRunestoneTheme.backgroundUIColor(for: colorScheme)
            if plain.text != content {
                plain.text = content
            }
            return
        }
        guard let uiView = view as? TextView else { return }
        configure(uiView)

        let renderedContent = displayContent
        // Large files remain scrollable/selectable while avoiding Tree-sitter work on the main thread.
        let shouldSyntaxHighlight = renderedContent.utf8.count <= Self.highlightedTextMaxUTF8Bytes
        let languageID = shouldSyntaxHighlight
            ? WorkspaceRunestoneLanguageResolver.languageID(for: fileName)
            : "plain"
        let signature = Coordinator.Signature(
            content: renderedContent,
            languageID: languageID,
            isDark: colorScheme == .dark, size: size
        )

        guard context.coordinator.signature != signature else {
            return
        }

        context.coordinator.signature = signature
        let theme = WorkspaceRunestoneTheme(colorScheme: colorScheme, size: size)
        let language = shouldSyntaxHighlight ? WorkspaceRunestoneLanguageResolver.language(for: fileName) : nil
        if let language {
            uiView.setState(TextViewState(text: renderedContent, theme: theme, language: language))
        } else {
            uiView.setState(TextViewState(text: renderedContent, theme: theme))
        }
    }

    private func configure(_ textView: TextView) {
        textView.isEditable = false
        textView.isSelectable = true
        textView.showLineNumbers = true
        textView.lineSelectionDisplayType = .line
        textView.isLineWrappingEnabled = wrap
        textView.lineHeightMultiplier = 1.22
        textView.textContainerInset = UIEdgeInsets(top: 14, left: 10, bottom: 14, right: 18)
        textView.backgroundColor = WorkspaceRunestoneTheme.backgroundUIColor(for: colorScheme)
        textView.selectionBarColor = .systemBlue
        textView.selectionHighlightColor = UIColor.systemBlue.withAlphaComponent(0.18)
        textView.autocorrectionType = .no
        textView.autocapitalizationType = .none
        textView.smartDashesType = .no
        textView.smartQuotesType = .no
        textView.smartInsertDeleteType = .no
        textView.spellCheckingType = .no
        textView.alwaysBounceVertical = true
        textView.alwaysBounceHorizontal = true
        textView.keyboardDismissMode = .interactive
        textView.layer.cornerRadius = 0
        textView.layer.borderWidth = 0
        // Keep Runestone's scroll layer from painting behind the fixed file header.
        textView.clipsToBounds = true
        if #available(iOS 16.0, *) {
            textView.isFindInteractionEnabled = true
        }
    }

    private var displayContent: String {
        content.isEmpty ? " " : content
    }

    final class Coordinator {
        var signature: Signature?

        struct Signature: Equatable {
            let content: String
            let languageID: String
            let isDark: Bool
            let size: Int
        }
    }
}

private enum WorkspaceRunestoneLanguageResolver {
    static func language(for fileName: String) -> TreeSitterLanguage? {
        switch languageID(for: fileName) {
        case "bash": return .bash
        case "c": return .c
        case "cpp": return .cpp
        case "csharp": return .cSharp
        case "css": return .css
        case "go": return .go
        case "html": return .html
        case "java": return .java
        case "javascript": return .javaScript
        case "jsx": return .jsx
        case "json": return .json
        case "markdown": return .markdown
        case "python": return .python
        case "ruby": return .ruby
        case "rust": return .rust
        case "sql": return .sql
        case "swift": return .swift
        case "toml": return .toml
        case "tsx": return .tsx
        case "typescript": return .typeScript
        case "yaml": return .yaml
        default: return nil
        }
    }

    static func languageID(for fileName: String) -> String {
        let lowercasedName = fileName.lowercased()
        let fileExtension = (lowercasedName as NSString).pathExtension
        let basename = (lowercasedName as NSString).lastPathComponent

        if basename == "dockerfile" {
            return "bash"
        }

        switch fileExtension {
        case "bash", "sh", "zsh": return "bash"
        case "c", "h", "m": return "c"
        case "cc", "cpp", "cxx", "hh", "hpp", "hxx", "mm": return "cpp"
        case "cs": return "csharp"
        case "css", "scss": return "css"
        case "go": return "go"
        case "html", "htm": return "html"
        case "java", "kt": return "java"
        case "js", "mjs", "cjs": return "javascript"
        case "jsx": return "jsx"
        case "json": return "json"
        case "md", "markdown": return "markdown"
        case "py": return "python"
        case "rb": return "ruby"
        case "rs": return "rust"
        case "sql": return "sql"
        case "swift": return "swift"
        case "toml": return "toml"
        case "tsx": return "tsx"
        case "ts": return "typescript"
        case "yaml", "yml": return "yaml"
        default: return "plain"
        }
    }
}

private final class WorkspaceRunestoneTheme: Runestone.Theme {
    private let isDark: Bool

    private let size: Int

    init(colorScheme: ColorScheme, size: Int) {
        self.size = size
        isDark = colorScheme == .dark
    }

    var font: UIFont {
        AppFont.monoUIFont(size: CGFloat(size - 2), textStyle: .caption1)
    }

    var textColor: UIColor {
        isDark ? UIColor(red: 0.88, green: 0.91, blue: 0.95, alpha: 1) : .label
    }

    var gutterBackgroundColor: UIColor {
        Self.backgroundUIColor(isDark: isDark)
    }

    var gutterHairlineColor: UIColor {
        UIColor.separator.withAlphaComponent(isDark ? 0.22 : 0.32)
    }

    var lineNumberColor: UIColor {
        UIColor.secondaryLabel.withAlphaComponent(isDark ? 0.70 : 0.82)
    }

    var lineNumberFont: UIFont {
        AppFont.monoUIFont(size: 12, textStyle: .caption2)
    }

    var selectedLineBackgroundColor: UIColor {
        UIColor.systemBlue.withAlphaComponent(isDark ? 0.16 : 0.10)
    }

    var selectedLinesLineNumberColor: UIColor {
        .systemBlue
    }

    var selectedLinesGutterBackgroundColor: UIColor {
        UIColor.systemBlue.withAlphaComponent(isDark ? 0.14 : 0.08)
    }

    var invisibleCharactersColor: UIColor {
        UIColor.tertiaryLabel
    }

    var pageGuideHairlineColor: UIColor {
        UIColor.separator.withAlphaComponent(0.35)
    }

    var pageGuideBackgroundColor: UIColor {
        .clear
    }

    var markedTextBackgroundColor: UIColor {
        UIColor.systemYellow.withAlphaComponent(0.25)
    }

    func textColor(for highlightName: String) -> UIColor? {
        let name = highlightName.lowercased()
        if name.contains("comment") { return isDark ? uiColor(0.45, 0.54, 0.63) : uiColor(0.45, 0.49, 0.55) }
        if name.contains("keyword") || name.contains("operator") { return isDark ? uiColor(0.94, 0.56, 0.76) : uiColor(0.73, 0.18, 0.45) }
        if name.contains("string") { return isDark ? uiColor(0.76, 0.84, 0.55) : uiColor(0.17, 0.55, 0.32) }
        if name.contains("number") || name.contains("constant") { return isDark ? uiColor(0.95, 0.67, 0.46) : uiColor(0.72, 0.38, 0.12) }
        if name.contains("function") || name.contains("method") { return isDark ? uiColor(0.50, 0.74, 1.00) : uiColor(0.00, 0.37, 0.74) }
        if name.contains("type") || name.contains("constructor") { return isDark ? uiColor(0.56, 0.86, 0.78) : uiColor(0.08, 0.52, 0.50) }
        if name.contains("property") || name.contains("field") { return isDark ? uiColor(0.84, 0.70, 1.00) : uiColor(0.43, 0.25, 0.74) }
        if name.contains("variable.builtin") { return isDark ? uiColor(1.00, 0.74, 0.47) : uiColor(0.70, 0.33, 0.08) }
        if name.contains("punctuation") { return UIColor.secondaryLabel }
        return nil
    }

    func fontTraits(for highlightName: String) -> FontTraits {
        let name = highlightName.lowercased()
        if name.contains("keyword") || name.contains("type") {
            return .bold
        }
        return []
    }

    static func backgroundUIColor(for colorScheme: ColorScheme) -> UIColor {
        backgroundUIColor(isDark: colorScheme == .dark)
    }

    private static func backgroundUIColor(isDark: Bool) -> UIColor {
        isDark
            ? UIColor(red: 0.071, green: 0.078, blue: 0.090, alpha: 1)
            : UIColor(red: 0.961, green: 0.965, blue: 0.973, alpha: 1)
    }

    private func uiColor(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> UIColor {
        UIColor(red: red, green: green, blue: blue, alpha: 1)
    }
}


struct AssistantWorkspaceImagePreviewScreen: View {
    let reference: AssistantMarkdownImageReference
    let currentWorkingDirectory: String?
    let onDismiss: () -> Void

    @Environment(CodexService.self) private var codex
    @State private var isLoading = false
    @State private var payload: PreviewImagePayload?
    @State private var errorMessage: String?

    init(
        reference: AssistantMarkdownImageReference,
        currentWorkingDirectory: String?,
        initialPayload: PreviewImagePayload? = nil,
        onDismiss: @escaping () -> Void
    ) {
        self.reference = reference
        self.currentWorkingDirectory = currentWorkingDirectory
        self.onDismiss = onDismiss
        _payload = State(initialValue: initialPayload)
    }

    var body: some View {
        Group {
            if let payload {
                ZoomableImagePreviewScreen(
                    payload: payload,
                    onDismiss: onDismiss
                )
            } else {
                loadingOrErrorScreen
            }
        }
        .task(id: reference.path) {
            await loadPreview()
        }
    }

    private var loadingOrErrorScreen: some View {
        ZStack(alignment: .top) {
            Color(.systemBackground)
                .ignoresSafeArea()

            LinearGradient(
                colors: [
                    Color(.secondarySystemBackground).opacity(0.7),
                    Color(.systemBackground)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            VStack(spacing: 18) {
                Spacer(minLength: 0)

                if isLoading || errorMessage == nil {
                    ProgressView()
                        .controlSize(.large)
                    Text(reference.fileName.isEmpty ? "Loading image" : reference.fileName)
                        .font(AppFont.subheadline(weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                } else {
                    OutpostIcon.image(systemName: "photo")
                        .font(AppFont.system(size: 32, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(reference.fileName.isEmpty ? "Image unavailable" : reference.fileName)
                        .font(AppFont.subheadline(weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                    if let errorMessage {
                        Text(errorMessage)
                            .font(AppFont.caption())
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(4)
                    }
                    WorkspacePreviewRetryButton {
                        Task { await loadPreview(force: true) }
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 28)

            topBar
                .padding(.horizontal, 18)
                .padding(.top, 18)
        }
    }

    private var topBar: some View {
        HStack(spacing: 14) {
            WorkspacePreviewChromeButton(systemName: "xmark", accessibilityLabel: "Close image preview") {
                onDismiss()
            }

            if !reference.fileName.isEmpty {
                WorkspacePreviewTitlePill(title: reference.fileName)
            }

            Spacer(minLength: 0)
        }
    }

    @MainActor
    private func loadPreview(force: Bool = false) async {
        guard !isLoading else { return }
        if payload != nil, !force {
            return
        }

        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            payload = try await AssistantWorkspaceImagePreviewLoader.load(
                reference: reference,
                currentWorkingDirectory: currentWorkingDirectory,
                codex: codex,
                userInitiated: true,
                force: force
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

enum AssistantWorkspaceImagePreviewLoader {
    @MainActor
    static func load(
        reference: AssistantMarkdownImageReference,
        currentWorkingDirectory: String?,
        codex: CodexService,
        userInitiated: Bool = false,
        browser: Bool = false,
        force: Bool = false
    ) async throws -> PreviewImagePayload {
        let cachedPreview = await WorkspaceImagePreviewCache.shared.cachedPreview(forPath: reference.path)
        let result = try await codex.readWorkspaceImage(
            path: reference.path,
            cwd: currentWorkingDirectory,
            userInitiated: userInitiated,
            browser: browser,
            cachedMetadata: force || browser ? nil : cachedPreview?.metadata
        )
        if result.isNotModified, let cachedPreview {
            return PreviewImagePayload(
                image: cachedPreview.payload.image,
                title: cachedPreview.metadata.fileName.isEmpty ? reference.fileName : cachedPreview.metadata.fileName
            )
        }

        let decodedImage = try await WorkspaceImagePreviewCache.shared.preview(for: result)
        return PreviewImagePayload(
            image: decodedImage.image,
            title: result.fileName.isEmpty ? reference.fileName : result.fileName
        )
    }
}

nonisolated struct CachedWorkspaceImagePreview: Sendable {
    let metadata: WorkspaceImageMetadata
    let payload: CommandImagePreviewPayload
}

nonisolated final class CommandImagePreviewPayload: @unchecked Sendable {
    let image: UIImage

    init(image: UIImage) {
        self.image = image
    }

    var estimatedMemoryCost: Int {
        guard let cgImage = image.cgImage else {
            return 1
        }
        return max(cgImage.bytesPerRow * cgImage.height, 1)
    }
}

actor WorkspaceImagePreviewCache {
    static let shared = WorkspaceImagePreviewCache()

    private let cache = NSCache<NSString, CommandImagePreviewPayload>()
    private var inFlightPreviews: [String: Task<CommandImagePreviewPayload, Error>] = [:]
    private var latestMetadataByPath: [String: WorkspaceImageMetadata] = [:]
    private var latestMetadataAccessOrder: [String] = []

    private init() {
        cache.countLimit = 24
        cache.totalCostLimit = 80 * 1024 * 1024
    }

    func cachedPreview(forPath path: String) -> CachedWorkspaceImagePreview? {
        guard let metadata = latestMetadataByPath[path],
              let payload = cache.object(forKey: cacheKey(for: metadata) as NSString) else {
            return nil
        }
        latestMetadataAccessOrder.removeAll { $0 == path }
        latestMetadataAccessOrder.append(path)
        return CachedWorkspaceImagePreview(metadata: metadata, payload: payload)
    }

    func preview(for result: WorkspaceImageReadResult) async throws -> CommandImagePreviewPayload {
        let key = cacheKey(for: result.metadata)
        let nsKey = key as NSString
        if let cached = cache.object(forKey: nsKey) {
            return cached
        }
        if let task = inFlightPreviews[key] {
            return try await task.value
        }

        guard let data = result.data else {
            throw CodexServiceError.invalidResponse("Cached image preview was unavailable.")
        }
        let task = Task(priority: .userInitiated) {
            try await CommandImagePreviewDecoder.decode(data)
        }
        inFlightPreviews[key] = task
        defer { inFlightPreviews[key] = nil }

        let decodedImage = try await task.value
        cache.setObject(decodedImage, forKey: nsKey, cost: decodedImage.estimatedMemoryCost)
        rememberMetadata(result.metadata)
        return decodedImage
    }

    private func cacheKey(for metadata: WorkspaceImageMetadata) -> String {
        let mtimeMs = metadata.mtimeMs.map { String($0.bitPattern) } ?? "missing"
        let previewMax = metadata.previewMaxPixelDimension.map(String.init) ?? "original"
        return "\(metadata.path)|\(metadata.byteLength)|\(mtimeMs)|\(previewMax)"
    }

    private func rememberMetadata(_ metadata: WorkspaceImageMetadata) {
        latestMetadataByPath[metadata.path] = metadata
        latestMetadataAccessOrder.removeAll { $0 == metadata.path }
        latestMetadataAccessOrder.append(metadata.path)

        while latestMetadataAccessOrder.count > 64, let evictedPath = latestMetadataAccessOrder.first {
            latestMetadataAccessOrder.removeFirst()
            latestMetadataByPath[evictedPath] = nil
        }
    }
}

nonisolated private enum CommandImagePreviewDecoder {
    private static let maxPreviewPixelDimension = 2_400

    // Downsamples and prepares the preview off the main actor before presenting it.
    static func decode(_ data: Data) async throws -> CommandImagePreviewPayload {
        try await Task.detached(priority: .userInitiated) {
            let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else {
                throw CodexServiceError.invalidResponse("The file is not a readable image.")
            }

            let thumbnailOptions = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPreviewPixelDimension,
            ] as CFDictionary

            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions) {
                return CommandImagePreviewPayload(image: UIImage(cgImage: cgImage))
            }

            guard let image = UIImage(data: data) else {
                throw CodexServiceError.invalidResponse("The file is not a readable image.")
            }
            return CommandImagePreviewPayload(image: image.preparingForDisplay() ?? image)
        }.value
    }
}

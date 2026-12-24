import SwiftUI

struct TerminalSessionPane: View {
    let key: TerminalWorkspaceKey
    let reference: TerminalReference
    let directory: String?
    let compact: Bool
    @Binding var focused: Bool
    let newShell: () -> Void
    let restore: () -> Void
    var hidden = false
    var onUnread: () -> Void = {}
    @State private var presentation = UUID()
    var stagedCode: Binding<String?> = .constant(nil)
    var didChooseTarget: () -> Void = {}
    @State private var choosingTarget = false
    var composer: TerminalComposerTarget?
    var addToChat: ((String, TerminalComposerTarget.Destination) -> Bool)? = nil
    var actionTitle = "New Terminal"

    @Environment(CodexService.self) private var codex
    @Environment(\.scenePhase) private var scene
    @State private var viewer: TerminalViewer?
    private struct Transfer {
        let readingID: UUID
        let selection: NSRange
        let output: String
        let destination: TerminalComposerTarget.Destination
    }
    @State private var transfer: Transfer?
    @State private var finding = false
    @State private var query = ""
    @State private var transferFailed = false
    @State private var preview: String?
    @State private var pasteError: String?
    @State private var retry = UUID()

    private struct Subscription: Hashable {
        let reference: TerminalReference
        let generation: UUID
        let retry: UUID
        let enabled: Bool
    }

    private func surface(enabled: Bool) -> some View {
        VStack(spacing:0) {
            if hidden { Color.clear }
            else if let viewer, scene == .active, (enabled || viewer.screen != nil), viewer.reference == reference {
                if !compact && needsStatus(viewer, enabled:enabled) {
                    HStack {
                        if let reading = viewer.reading {
                            if reading.loading { ProgressView() }
                            if let notice = reading.notice { Text(notice) }
                            Spacer()
                            if !finding && !reading.selectingAll && (reading.selection?.length ?? 0) > 0 {
                                Button("Find") { finding = true }
                            }
                            if reading.selectingAll {
                                Button("Cancel") { viewer.cancelSelectionLoad() }
                            } else if addToChat != nil, let selection = reading.selection, selection.length > 0 {
                                Button("Add to Chat") {
                                    guard NSMaxRange(selection) <= reading.text.utf16.count,
                                          let target = composer?.destination() else { transferFailed = true; return }
                                    transfer = Transfer(readingID:reading.id, selection:selection,
                                        output:(reading.text as NSString).substring(with:selection), destination:target)
                                }
                            }
                        } else {
                            if enabled { status(viewer) } else { Text("Offline · Showing last screen") }
                            if let grid = viewer.screen?.grid {
                                if let pointer = viewer.pointer(for:presentation) {
                                    Button(pointer == .mouse ? "Done · Mouse" : "Done · App Scroll") {
                                        viewer.setPointer(nil, for:presentation)
                                    }
                                } else if enabled && viewer.acceptsInput && grid.mouse && !viewer.pasting {
                                    Menu {
                                        if !grid.alternate {
                                            Button("Send Scroll to App") { viewer.setPointer(.scroll, for:presentation) }
                                        }
                                        Button("Mouse") { viewer.setPointer(.mouse, for:presentation) }
                                    } label: {
                                        Image(systemName:"computermouse")
                                    }.accessibilityLabel("Terminal mouse controls")
                                }
                            }
                        }
                    }
                        .font(.caption)
                        .padding(.horizontal,12)
                        .padding(.vertical,4)
                }
                if finding, !compact, let reading = viewer.reading {
                    HStack {
                        TextField("Find in output", text:$query)
                            .autocorrectionDisabled().textInputAutocapitalization(.never)
                            .submitLabel(.search).onSubmit { viewer.find(query, restart:true) }
                            .onChange(of:query) { viewer.cancelFind() }
                        Button("Earlier", systemImage:"chevron.up") { viewer.find(query) }
                        Button("Later", systemImage:"chevron.down") { viewer.find(query, earlier:false) }
                        Button("Close Find", systemImage:"xmark") {
                            viewer.cancelFind()
                            query = ""
                            finding = false
                        }
                    }.labelStyle(.iconOnly).padding(.horizontal)
                    if let message = reading.searchMessage { Text(message).font(.caption) }
                }
                if viewer.screen != nil {
                    TerminalLiveSurface(viewer:viewer, presentation:presentation, compact:compact, focused:$focused) { readClipboard(viewer) }
                        .id(ObjectIdentifier(viewer))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 4)
                        .background(Color(uiColor: TerminalLiveSurface.paper))
                        .overlay {
                            if compact { Color.clear.contentShape(Rectangle()).onTapGesture(perform:restore) }
                        }
                } else if viewer.state == .connecting {
                    ProgressView("Restoring terminal…")
                }
            } else if scene == .active {
                Text("Waiting for the paired Mac…").foregroundStyle(.secondary)
            }
        }
    }

    var body: some View {
        let generation = codex.managedTerminal.generation
        let enabled = scene == .active && codex.canSendTerminal(key, generation:generation)
        surface(enabled:enabled)
        .frame(maxWidth:.infinity, maxHeight:.infinity, alignment:.top)

        .task(id:Subscription(reference:reference, generation:generation, retry:retry, enabled:enabled)) {
            guard scene == .active, !Task.isCancelled else { return }
            let model = codex.terminalViewers.viewer(for:reference, key:key, create:enabled)
            if viewer !== model { viewer?.presentation(presentation, visible:nil) }
            viewer = model
            model?.presentation(presentation, visible:!hidden)
            guard enabled, let model else { focused = false; return }
            await codex.terminalViewers.observe(model, generation:generation, send:codex.terminalSender(for:key, generation:generation))
        }
        .onReceive(NotificationCenter.default.publisher(for:UIApplication.didReceiveMemoryWarningNotification)) { _ in
            codex.terminalViewers.trim(limit:0)
        }
        .onChange(of:compact) { if compact { viewer?.setPointer(nil, for:presentation) } }
        .onChange(of:generation) { viewer?.setPointer(nil, for:presentation); preview = nil; transfer = nil }
        .confirmationDialog("Add selected output to this chat draft?", isPresented:Binding(
            get:{ transfer != nil }, set:{ if !$0 { transfer = nil } }),
                            titleVisibility:.visible, presenting:transfer) { pending in
            Button("Add to Chat") {
                guard scene == .active, let reading = viewer?.reading, let range = reading.selection,
                      reading.id == pending.readingID, range == pending.selection,
                      NSMaxRange(range) <= reading.text.utf16.count,
                      (reading.text as NSString).substring(with:range) == pending.output,
                      addToChat?(pending.output, pending.destination) == true else {
                    transferFailed = true
                    return
                }
            }
        } message: {
            _ in Text("Chat drafts autosave and may retain sensitive terminal output. Review the draft before sending.")
        }
        .alert("Couldn’t add output to the draft", isPresented:$transferFailed) {
            Button("OK", role:.cancel) {}
        } message: {
            Text("Check the selection and finish any edit in the composer, then try again.")
        }
        .onChange(of:scene) { if scene != .active { viewer?.setPointer(nil, for:presentation); preview = nil; transfer = nil } }
        .onChange(of:hidden) {
            viewer?.presentation(presentation, visible:!hidden)
            if hidden {
                viewer?.setPointer(nil, for:presentation)
                if finding { viewer?.cancelFind() }
                query = ""
                finding = false
                preview = nil
                transfer = nil
                focused = false
            }
        }
        .onChange(of:viewer?.reading?.id) {
            if viewer?.reading == nil { finding = false; query = "" }
        }
        .onChange(of:viewer?.observedRevision) {
            if hidden, viewer?.observedRevision != nil { onUnread() }
        }
        .onDisappear {
            viewer?.presentation(presentation, visible:nil)
            if finding { viewer?.cancelFind() }
            query = ""
            finding = false
            transfer = nil
            preview = nil
        }
        .alert("Cannot Paste", isPresented:Binding(get:{ pasteError != nil }, set:{ if !$0 { pasteError = nil } })) {
            Button("OK", role:.cancel) {}
        } message: { Text(pasteError ?? "") }
        .sheet(isPresented:Binding(get:{ stagedCode.wrappedValue != nil }, set:{ if !$0 { stagedCode.wrappedValue = nil } })) {
            if scene == .active {
                NavigationStack {
                    VStack(alignment:.leading, spacing:12) {
                        Text(codex.currentTrustedMacRecord?.displayName ?? "Paired Mac").font(.headline)
                        Button(codex.pairedTerminals.summaries.first { $0.id == reference }?.label ??
                               "Shell · " + reference.session.prefix(6)) { choosingTarget = true }
                            .navigationDestination(isPresented:$choosingTarget) {
                                TerminalManager(key:key, directory:directory) { didChooseTarget(); choosingTarget = false }
                            }
                        Text("Newlines may run commands. Review the text and destination before pasting.")
                        TextEditor(text:Binding(get:{ stagedCode.wrappedValue ?? "" }, set:{ stagedCode.wrappedValue = $0 }))
                            .font(.body.monospaced()).autocorrectionDisabled().textInputAutocapitalization(.never)
                        if stagedCode.wrappedValue?.utf8.last == 10 || stagedCode.wrappedValue?.utf8.last == 13 {
                            Text("Ends with a newline").foregroundStyle(.orange)
                        }
                        if let code = stagedCode.wrappedValue, let problem = pasteProblem(code) {
                            Text(problem).foregroundStyle(.red)
                        }
                    }.padding().navigationTitle("Insert into Terminal").navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement:.cancellationAction) { Button("Cancel") { stagedCode.wrappedValue = nil } }
                        ToolbarItem(placement:.confirmationAction) {
                            Button("Paste") {
                                guard let viewer, viewer.reference == reference, viewer.acceptsInput, !viewer.pasting,
                                      codex.canSendTerminal(key, generation:generation),
                                      codex.pairedTerminals.workspaces[key].selected == reference,
                                      let code = stagedCode.wrappedValue, pasteProblem(code) == nil else { return }
                                viewer.latest()
                                viewer.paste(code)
                                stagedCode.wrappedValue = nil
                            }.disabled(!enabled || viewer?.acceptsInput != true || viewer?.pasting == true ||
                                       pasteProblem(stagedCode.wrappedValue ?? "") != nil)
                        }
                    }
                }.privacySensitive()
            }
        }
        .sheet(isPresented:Binding(get:{ preview != nil }, set:{ if !$0 { preview = nil } })) {
            if let preview, let viewer, enabled, viewer.reference == reference {
                NavigationStack {
                    VStack(alignment:.leading) {
                        Text(preview.hasSuffix("\n") || preview.hasSuffix("\r") || preview.hasSuffix("\r\n")
                             ? "Ends with a newline. Pasting may run commands."
                             : "Check the text before sending it to the shell.")
                        ScrollView {
                            Text(verbatim:preview.replacingOccurrences(of:"\r", with:"␍")
                                .replacingOccurrences(of:"\n", with:"↵\n").replacingOccurrences(of:"\t", with:"⇥"))
                                .font(.body.monospaced()).frame(maxWidth:.infinity, alignment:.leading)
                        }
                    }.padding().navigationTitle("Review Paste")
                    .toolbar {
                        ToolbarItem(placement:.cancellationAction) { Button("Cancel") { self.preview = nil } }
                        ToolbarItem(placement:.confirmationAction) {
                            Button("Paste") {
                                if codex.canSendTerminal(key, generation:generation) { viewer.paste(preview) }
                                self.preview = nil
                            }.disabled(!viewer.acceptsInput || viewer.pasting)
                        }
                    }
                }.privacySensitive()
            }
        }
        .privacySensitive()
    }

    private func pasteProblem(_ text: String) -> String? {
        if text.isEmpty { return "Enter text to paste." }
        if text.utf8.count > 1_048_576 { return "Paste up to 1 MiB at a time." }
        if text.unicodeScalars.contains(where: {
            ($0.value < 32 && ![9,10,13].contains($0.value)) || (127...159).contains($0.value)
        }) { return "This text contains unsafe terminal control characters." }
        return nil
    }

    private func readClipboard(_ viewer: TerminalViewer) {
        guard scene == .active, viewer.acceptsInput, !viewer.pasting,
              let text = UIPasteboard.general.string, !text.isEmpty else { return }
        if let problem = pasteProblem(text) { pasteError = problem; return }
        if text.utf8.count > 256 || text.unicodeScalars.contains(where:{ $0.value < 32 }) {
            preview = text
        } else {
            viewer.paste(text)
        }
    }

    private func needsStatus(_ model: TerminalViewer, enabled: Bool) -> Bool {
        if let reading = model.reading {
            return reading.selectingAll || reading.notice != nil || (reading.selection?.length ?? 0) > 0
        }
        if !enabled || model.state != .live { return true }
        return model.pasting || model.uncertain || model.overflow
            || (directory != nil && directory != model.directory)
            || model.pointer(for:presentation) != nil
            || (model.acceptsInput && model.screen?.grid.mouse == true)
    }

    @ViewBuilder private func status(_ model: TerminalViewer) -> some View {
        HStack {
            switch model.state {
            case .unavailable, .detached:
                Text("Terminal disconnected")
                Button("Reconnect") { retry = UUID() }
            case .connecting:
                Text("Connecting…")
            case .lost:
                Text("Session lost")
                Button(actionTitle, action:newShell)
            case .exited(let status):
                Text("Exited (\(status))")
                if model.screen?.truncated == true { Text("Output truncated") }
                Button(actionTitle, action:newShell)
            case .live:
                if model.pasting {
                    ProgressView()
                    Button("Cancel Paste") { model.cancelPaste() }
                } else if model.uncertain {
                    Text("Input may be incomplete")
                    Button("Resume Typing") { model.confirmInspection() }
                } else {
                    if directory != nil && directory != model.directory {
                        Button("New Terminal in Worktree", action:newShell)
                    }
                    if model.overflow { Text("Terminal replies interrupted") }
                }
            }
            Spacer(minLength:0)
        }
    }
}

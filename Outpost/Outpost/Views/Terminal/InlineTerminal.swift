import SwiftUI

struct InlineTerminal: ViewModifier {
    let context: TerminalWorkspaceKey.Context
    let directory: String?
    let toggle: Int
    @Binding var composerFocused: Bool
    var reviewApproval: (() -> Void)? = nil
    @Environment(\.usesVerticalToolbar) private var usesVerticalToolbar

    @Environment(CodexService.self) private var codex
    @Environment(\.scenePhase) private var scene
    private struct Insertion {
        let workspace: TerminalWorkspaceKey
        let generation: UUID
        var target: TerminalReference?
        var text: String
    }
    @State private var stagedCode: Insertion?
    @State private var mounted: TerminalWorkspaceKey?
    @State private var unread = false
    @State private var composerReveal = 0
    @State private var composer = TerminalComposerTarget()
    @State private var terminalFocused = false
    @State private var homePrompt = false
    @State private var manager = false
    @State private var message: String?

    @State private var presentation = UUID()
    @State private var failedLaunch = false
    @State private var retry = UUID()

    private struct Recovery: Equatable {
        let key: TerminalWorkspaceKey
        let ticket: String?
        let opening: Bool
        let generation: UUID?
        let retry: UUID
    }

    private var sessions: TerminalSessions { codex.pairedTerminals }
    private var key: TerminalWorkspaceKey? { codex.terminalWorkspace(context) }
    private var workspace: TerminalWorkspace { key.map { sessions.workspaces[$0] } ?? TerminalWorkspace() }
    private var layout: Binding<TerminalPanelLayout> {
        Binding(get: { workspace.layout }, set: { layout in
            guard let key else { return }
            update(key) { $0.layout = layout }
        })
    }

    func body(content: Content) -> some View {
        if let key {
            TerminalWorkspacePanel(layout:layout,
                keyboardFocus:terminalFocused ? .terminal : composerFocused ? .conversation : nil,
                conversation:content.environment(\.terminalComposer, composer)
                    .environment(\.insertIntoTerminal, { code in
                        guard scene == .active, self.key == key else { return }
                        stagedCode = Insertion(workspace:key, generation:codex.managedTerminal.generation,
                                               target:workspace.selected, text:code)
                        terminalFocused = false
                        composerFocused = false
                        if workspace.selected == nil || codex.managedTerminal.allowed != true {
                            manager = true
                        } else {
                            layout.wrappedValue.show(.split)
                        }
                    }), composerReveal:composerReveal) { state, restore in
                    if (state != .hidden || mounted == key) && scene == .active {
                        panel(key, state:state, restore:restore)
                            .onAppear { mounted = key }
                    } else {
                        Color.clear
                    }
                }
                .toolbar(workspace.layout.state == .expanded && !usesVerticalToolbar ? .hidden : .visible, for: .navigationBar)
                .toolbar {
                    if #available(iOS 27.1, *) {
                        ToolbarItem(placement: .topBarTrailing) { terminalButton(key) }
                            .axisBehavior(.verticalPreferred)
                    } else {
                        ToolbarItem(placement: .topBarTrailing) { terminalButton(key) }
                    }
                }
                .onChange(of:toggle) { tapped(key) }
                .onChange(of:terminalFocused) { if terminalFocused { composerFocused = false } }
                .onChange(of:composerFocused) { if composerFocused { terminalFocused = false } }
                .onChange(of:workspace.layout.state) {
                    if workspace.layout.state == .hidden { presentation = UUID() } else { unread = false }
                    if workspace.layout.state == .hidden || workspace.layout.state == .compact { terminalFocused = false }
                }
                .onChange(of:workspace.selected) {
                    if stagedCode?.target != workspace.selected { stagedCode = nil }
                }
                .onChange(of:scene) { if scene != .active { stagedCode = nil } }
                .onChange(of:codex.managedTerminal.generation) { stagedCode = nil }
                .onDisappear { stagedCode = nil; presentation = UUID(); message = nil; homePrompt = false }
                .onChange(of:key) { unread = false; stagedCode = nil; presentation = UUID(); homePrompt = false; manager = false; terminalFocused = false; message = nil }
                .confirmationDialog("Open a shell in your home folder?", isPresented:$homePrompt) {
                    Button("Open in Home") { create(key, cwd:nil) }
                } message: {
                    Text("This conversation has no working folder. The terminal will start in your home folder on the Mac.")
                }
                .alert("Terminal", isPresented:Binding(get:{ message != nil }, set:{ if !$0 { message = nil } })) {
                    if failedLaunch {
                        Button("Retry") { newShell(key) }
                        Button("Open in Home") { create(key, cwd:nil) }
                    } else if workspace.pending != nil {
                        Button("Check Again") { retry = UUID() }
                    }
                    Button("OK", role:.cancel) {}
                } message: { Text(message ?? "") }
                .sheet(isPresented:$manager, onDismiss:{ if workspace.selected == nil { stagedCode = nil } }) {
                    NavigationStack {
                        TerminalManager(key:key, directory:directory) {
                            stagedCode?.target = workspace.selected
                            manager = false
                        }
                            .toolbar {
                                ToolbarItem(placement:.cancellationAction) {
                                    Button("Done") { stagedCode = nil; manager = false }
                                }
                            }
                    }
                }

        } else {
            content.toolbar(.visible, for: .navigationBar)
        }
    }

    private func terminalButton(_ key: TerminalWorkspaceKey) -> some View {
        let hidden = workspace.layout.state == .hidden
        let icon = usesVerticalToolbar
            ? (hidden ? VerticalToolbarGlyph.terminal : VerticalToolbarGlyph.terminalFill)
            : Image(systemName: hidden ? "terminal" : "terminal.fill")
        return Button(action: { tapped(key) }) {
            icon
                .overlay(alignment:.topTrailing) {
                    if unread { Circle().fill(.orange).frame(width:8,height:8).offset(x:3,y:-3) }
                }
        }
        .accessibilityLabel(hidden ? "Show terminal" : "Hide terminal")
        .accessibilityValue(unread ? "New output" : "")
        .contextMenu { actions(key) }
    }

    private func insertionBinding(_ key: TerminalWorkspaceKey, _ ref: TerminalReference) -> Binding<String?> {
        let generation = codex.managedTerminal.generation
        func matches() -> Bool {
            self.key == key && stagedCode?.workspace == key && stagedCode?.target == ref &&
                workspace.selected == ref && stagedCode?.generation == generation &&
                codex.managedTerminal.generation == generation
        }
        return Binding(get:{ matches() ? stagedCode?.text : nil }, set:{ value in
            guard matches() else { return }
            if let value { stagedCode?.text = value } else { stagedCode = nil }
        })
    }

    private func update(_ key: TerminalWorkspaceKey, change: (inout TerminalWorkspace) -> Void) {
        do { try sessions.workspaces.update(key, change) }
        catch { failedLaunch = false; message = "Couldn’t save terminal settings. Unlock this device and try again." }
    }

    private func tapped(_ key: TerminalWorkspaceKey) {
        guard self.key == key else { return }
        do { try sessions.workspaces.reloadIfNeeded() }
        catch { failedLaunch = false; message = "Unlock this device to access terminal sessions."; return }
        if workspace.layout.state != .hidden {
            layout.wrappedValue.show(.hidden)
        } else if workspace.selected != nil || workspace.pending != nil || sessions.isOpening(key) {
            layout.wrappedValue.toggle()
        } else {
            newShell(key)
        }
    }

    private func newShell(_ key: TerminalWorkspaceKey) {
        if directory == nil && codex.managedTerminal.allowed == true { homePrompt = true; return }
        create(key, cwd:directory)
    }

    private func create(_ key: TerminalWorkspaceKey, cwd: String?) {
        guard !sessions.isOpening(key) else { return }
        layout.wrappedValue.show(.split)
        guard codex.managedTerminal.allowed == true else { return }
        let generation = codex.managedTerminal.generation
        let sender = codex.terminalSender(for:key, generation:generation)
        message = nil
        let token = presentation
        Task {
            do {
                try await sessions.create(in:key, directory:cwd, generation:generation, send:sender)
            } catch {
                guard presentation == token, self.key == key, workspace.pending == nil else { return }
                switch error {
                case TerminalSessions.Failure.rejected("invalidDirectory"), TerminalSessions.Failure.rejected("launchFailed"):
                    failedLaunch = cwd != nil
                default: failedLaunch = false
                }
                message = terminalFailureMessage(error)
            }
        }
    }

    @ViewBuilder private func actions(_ key: TerminalWorkspaceKey) -> some View {
        Button("New Terminal", systemImage:"plus") { newShell(key) }
            .disabled(codex.managedTerminal.allowed != true || sessions.isOpening(key))
        Button("Open Existing Terminal", systemImage:"rectangle.on.rectangle") { manager = true }
        Button("Expand", systemImage:"arrow.up.left.and.arrow.down.right") { layout.wrappedValue.show(.expanded) }
        Button("All Terminals", systemImage:"list.bullet") { manager = true }
    }

    private func panelIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .frame(width: 44, height: 40)
            .contentShape(Rectangle())
    }

    @ViewBuilder private func panel(_ key: TerminalWorkspaceKey, state: TerminalPanelLayout.State,
                                    restore: @escaping () -> Void) -> some View {
        let selected = workspace.selected
        let summary = sessions.summaries.first { $0.id == selected }
        let compact = state == .compact
        VStack(spacing:0) {
            HStack(spacing:0) {
                Menu {
                    ForEach(workspace.links, id:\.self) { ref in
                        let title = sessions.summaries.first { $0.id == ref }?.label ?? "Shell · " + ref.session.prefix(6)
                        Button {
                            terminalFocused = false
                            update(key) { $0.selected = ref }
                        } label: {
                            if selected == ref { Label(title, systemImage:"checkmark") } else { Text(title) }
                        }
                    }
                    Divider()
                    actions(key)
                    if selected != nil {
                        Button("Unlink from Conversation") {
                            terminalFocused = false
                            update(key) {
                                $0.links.removeAll { $0 == selected }
                                $0.selected = $0.links.last
                                if $0.selected == nil { $0.layout.show(.hidden) }
                            }
                        }
                    }
                } label: {
                    Label(summary?.label ?? "Terminal", systemImage:"terminal")
                        .font(.footnote.weight(.semibold)).lineLimit(1)
                }
                Spacer(minLength:0)
                Button { newShell(key) } label: { panelIcon("plus") }
                    .accessibilityLabel("New terminal")
                    .disabled(codex.managedTerminal.allowed != true || sessions.isOpening(key))
                Button {
                    if state == .expanded || compact { restore() } else { layout.wrappedValue.show(.expanded) }
                } label: {
                    panelIcon(state == .expanded ? "arrow.down.right.and.arrow.up.left" :
                        "arrow.up.left.and.arrow.down.right")
                }
                .accessibilityLabel(state == .expanded ? "Show conversation" : "Expand terminal")
                Button { layout.wrappedValue.show(.hidden) } label: { panelIcon("chevron.down") }
                    .accessibilityLabel("Hide terminal")
            }
            .font(.subheadline.weight(.medium))
            .buttonStyle(.plain)
            .padding(.leading, 12)
            .padding(.trailing, 4)
            .padding(.vertical, 2)
            Divider()
            if state == .expanded, let reviewApproval {
                Button("Review Approval") {
                    terminalFocused = false
                    layout.wrappedValue.show(.hidden)
                    reviewApproval()
                }
                .font(.subheadline).padding(.horizontal)
            }
            if codex.managedTerminal.allowed == false {
                Text("Choose Allow Terminal in the Outpost menu on your Mac.").padding()
            } else if codex.managedTerminal.allowed == nil && selected == nil {
                VStack(spacing: 8) {
                    Text(codex.isConnected
                         ? "Resumable terminals require a supported connection to the Outpost menu bar app on your Mac."
                         : "Reconnect to your Mac to resume Terminal.")
                    NavigationLink("Open a separate SSH session") {
                        TerminalScreen(preferredWorkingDirectory: directory)
                    }
                }
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .padding()
            } else if selected == nil && (workspace.pending != nil || sessions.isOpening(key)) {
                ProgressView("Checking terminal…")
            } else if let selected {
                TerminalSessionPane(key:key, reference:selected, directory:directory,
                                    compact:compact, focused:$terminalFocused,
                                    newShell:{ newShell(key) }, restore:restore,
                                    hidden:state == .hidden, onUnread:{ unread = true },
                                    stagedCode:insertionBinding(key, selected),
                                    didChooseTarget:{ stagedCode?.target = workspace.selected },
                                    composer:composer, addToChat:{ text, destination in
                                        guard self.key == key, workspace.selected == selected,
                                              composer.insert(text, at:destination) else { return false }
                                        terminalFocused = false
                                        if state == .expanded { restore() }
                                        composerReveal &+= 1
                                        composerFocused = true
                                        return true
                                    })
                    .id(selected)
            } else {
                Button("New Terminal") { newShell(key) }.padding()
            }
        }
        .frame(maxWidth:.infinity, maxHeight:.infinity, alignment:.top)
        .environment(\.colorScheme, .dark)
        .privacySensitive()
        .task(id:Recovery(key:key, ticket:workspace.pending?.ticket, opening:sessions.isOpening(key),
                          generation:codex.managedTerminal.allowed == true ? codex.managedTerminal.generation : nil,
                          retry:retry)) {
            guard codex.managedTerminal.allowed == true, workspace.pending != nil, !sessions.isOpening(key) else { return }
            let generation = codex.managedTerminal.generation
            do { try await sessions.refresh(for:key, generation:generation, send:codex.terminalSender(for:key, generation:generation)) }
            catch {
                if self.key == key && !Task.isCancelled {
                    failedLaunch = false
                    message = terminalFailureMessage(error)
                }
            }
        }
    }
}

import SwiftUI

func terminalFailureMessage(_ error: Error) -> String {
    switch error {
    case TerminalSessions.Failure.cleanupFailed:
        return "History removed. Some session links couldn’t be cleared on this device."
    case TerminalSessions.Failure.rejected("sessionLimit"):
        return "Eight shells are running. End one before starting another."
    case TerminalSessions.Failure.rejected("launchFailed"), TerminalSessions.Failure.rejected("invalidDirectory"):
        return "Couldn’t open this folder. Check its location or open a shell in Home."
    case TerminalSessions.Failure.rejected("invalidName"):
        return "Enter a name of up to 64 characters."
    case TerminalSessions.Failure.lost, TerminalSessions.Failure.unresolved:
        return "The Mac couldn’t find that session. Check All Terminals before starting another."
    case ManagedTerminalChannel.Failure.unknownDelivery:
        return "The connection changed. Check the session list before trying again."
    default:
        return "Couldn’t reach Terminal. Check the connection and terminal access on the Mac."
    }
}

extension TerminalSummary {
    var label: String { name ?? "Shell · " + id.session.prefix(6) }
    var detail: String {
        if ending { return "Ending…" }
        if let status { return "Exited (\(status))" + (truncated ? " · Output truncated" : "") }
        return "Running"
    }
}

struct TerminalManager: View {
    let key: TerminalWorkspaceKey
    let directory: String?
    var opened: () -> Void = {}

    @Environment(CodexService.self) private var codex
    @Environment(\.scenePhase) private var scene
    @State private var rename: TerminalSummary?
    @State private var proposedName = ""
    @State private var destructive: TerminalSummary?
    @State private var message: String?
    @State private var busy = false
    private var sessions: TerminalSessions { codex.pairedTerminals }
    @State private var presentation: UUID?
    private var allowed: Bool {
        codex.canSendTerminal(key, generation:codex.managedTerminal.generation)
    }

    var body: some View {
        List {
            if allowed && scene == .active {
                Section {
                    Button { perform { generation, send in
                        let token = presentation
                        let prior = sessions.workspaces[key].layout
                        try await sessions.create(in:key, directory:directory, generation:generation, send:send) { created in
                            guard token != nil, presentation == token, allowed, scene == .active,
                                  generation == codex.managedTerminal.generation,
                                  sessions.workspaces[key].layout == prior,
                                  sessions.workspaces[key].selected == created else { return }
                            do { try reveal() }
                            catch { message = "The shell is running. Open it from All Terminals." }
                        }
                    } } label: {
                        Label(directory == nil ? "New Terminal in Home" : "New Terminal Here", systemImage:"plus")
                    }
                    if let directory { Text(directory).font(.caption).foregroundStyle(.secondary) }
                }
                Section("On this Mac") {
                    if sessions.summaries.isEmpty {
                        Text(sessions.needsRefresh ? "Checking sessions…" : "No terminal sessions")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(sessions.summaries.sorted { $0.label < $1.label }) { item in
                        row(item)
                    }
                }
                Button("Refresh") { perform { try await refresh($0, $1) } }
            } else if scene == .active {
                Text(codex.managedTerminal.allowed == false
                     ? "Choose Allow Terminal in the Outpost menu on your Mac."
                     : "Connect to a paired Mac with a version of Outpost that supports resumable terminals.")
            }
            if key.context == .manager || !allowed {
                Section {
                    NavigationLink("Connect with SSH") { TerminalScreen(preferredWorkingDirectory:directory) }
                } footer: {
                    Text("Outpost keeps shells running on your paired Mac. SSH connections are separate.")
                }
            }
            if let message { Text(message).foregroundStyle(.secondary) }
        }
        .disabled(busy)
        .navigationTitle("All Terminals")
        .navigationBarTitleDisplayMode(.inline)
        .task(id:allowed ? codex.managedTerminal.generation : nil) {
            guard allowed else { return }
            let generation = codex.managedTerminal.generation
            do { try await refresh(generation, codex.terminalSender(for:key, generation:generation)) }
            catch { if !Task.isCancelled { message = terminalFailureMessage(error) } }
        }
        .onAppear { presentation = UUID() }
        .onDisappear { presentation = nil }
        .onChange(of:scene) {
            if scene != .active {
                presentation = nil
                rename = nil
                destructive = nil
                proposedName = ""
            } else { presentation = UUID() }
        }
        .onChange(of:allowed) { if !allowed { rename = nil; destructive = nil; proposedName = "" } }
        .alert("Rename Terminal", isPresented:Binding(get:{ rename != nil }, set:{ if !$0 { rename = nil } }),
               presenting:rename) { item in
            TextField("Terminal name", text:$proposedName)
            Button("Cancel", role:.cancel) {}
            Button("Save") { change(.rename(proposedName), item) }
        }
        .confirmationDialog(destructive?.status == nil ? "End this session?" : "Remove terminal history?",
                            isPresented:Binding(get:{ destructive != nil }, set:{ if !$0 { destructive = nil } }),
                            presenting:destructive) { item in
            if item.status == nil {
                Button("End Session", role:.destructive) { change(.end, item) }
            } else {
                Button("Remove History", role:.destructive) { change(.discard, item) }
            }
        } message: { item in
            Text(item.status == nil
                 ? "This ends “\(item.label)” in every linked conversation. Detached jobs may keep running on the Mac."
                 : "This deletes the output of “\(item.label)” from every linked conversation.")
        }
        .privacySensitive()
    }

    private func row(_ item: TerminalSummary) -> some View {
        HStack {
            Button {
                do { try reveal(item.id) }
                catch { message = "Couldn’t save this terminal link." }
            } label: {
                VStack(alignment:.leading) {
                    Text(item.label)
                    Text(item.detail).foregroundStyle(.secondary).font(.caption)
                }
                .frame(maxWidth:.infinity, alignment:.leading)
            }
            .buttonStyle(.plain)
            Menu {
                Button("Rename") { proposedName = item.name ?? ""; rename = item }
                Button(item.status == nil ? "End Session" : "Remove History", role:.destructive) {
                    destructive = item
                }
            } label: { Image(systemName:"ellipsis.circle").padding(8) }
            .accessibilityLabel("Actions for \(item.label)")
        }.disabled(item.ending)
    }

    private func reveal(_ reference: TerminalReference? = nil) throws {
        guard allowed, scene == .active else { throw TerminalSessions.Failure.lost }
        try sessions.workspaces.update(key) { workspace in
            if let reference {
                if !workspace.links.contains(reference) { workspace.links.append(reference) }
                workspace.selected = reference
            }
            workspace.layout.show(.split)
        }
        opened()
    }

    private func refresh(_ generation: UUID, _ send: TerminalSessions.Send) async throws {
        try await sessions.refresh(for:key, generation:generation, send:send)
    }

    private func change(_ mutation: TerminalSessions.Mutation, _ item: TerminalSummary) {
        perform { generation, send in
            try await sessions.change(mutation, for:key, ref:item.id, generation:generation, send:send,
                                      purge:codex.terminalViewers.discard)
            if case .end = mutation {
                try? await Task.sleep(for:.milliseconds(650))
                try? await refresh(generation, send)
            }
        }
    }

    private func perform(_ action: @escaping @MainActor (UUID, TerminalSessions.Send) async throws -> Void) {
        guard !busy, allowed else { return }
        busy = true
        message = nil
        let generation = codex.managedTerminal.generation
        let send = codex.terminalSender(for:key, generation:generation)
        Task {
            defer { busy = false }
            do { try await action(generation, send) }
            catch { message = terminalFailureMessage(error) }
        }
    }
}

struct TerminalManagerDestination: View {
    let key: TerminalWorkspaceKey
    let directory: String?
    @Environment(CodexService.self) private var codex
    @Environment(\.scenePhase) private var phase
    @State private var selected: TerminalReference?
    @State private var focused = false

    var body: some View {
        TerminalManager(key:key, directory:directory) {
            selected = codex.pairedTerminals.workspaces[key].selected
        }
        .navigationDestination(item:$selected) { reference in
            TerminalSessionPane(key:key, reference:reference, directory:directory,
                                compact:false, focused:$focused,
                                newShell:{ selected = nil }, restore:{}, actionTitle:"All Terminals")
                .navigationTitle(phase == .active ? (codex.pairedTerminals.summaries.first { $0.id == reference }?.label ?? "Terminal") : "Terminal")
                .navigationBarTitleDisplayMode(.inline)
                .onDisappear { focused = false }
        }
    }
}

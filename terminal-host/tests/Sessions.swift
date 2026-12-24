import Foundation

@main struct SessionTests {
    @MainActor static func main() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:file) }
        let store = fixtureWorkspaces(file)
        let sessions = TerminalSessions(workspaces:store)
        let owner = UUID()
        let draft = TerminalWorkspaceKey(macID:"mac", publicKey:"key", context:.draft(UUID().uuidString))
        let thread = TerminalWorkspaceKey(macID:"mac", publicKey:"key", context:.thread("promoted"))
        let dir = "/tmp/worktree/sub directory"
        var launches = 0
        var items: [JSONValue] = []
        let send: TerminalSessions.Send = { request in
            switch request.op {
            case "list":
                return ["host":.string("host"), "version":.string(String(launches)), "sessions":.array(items)]
            case "reserveMutation":
                try store.promote(draft, to:thread)
                try await sessions.create(in:thread, directory:dir, generation:owner) { _ in fatalError() }
                return ["ticket":.string("ticket")]
            case "create":
                precondition(request.body["cwd"] == .string(dir))
                precondition(fixtureWorkspaces(file)[thread].pending?.ticket == "ticket")
                launches += 1
                items.append(.object(["creation":.string("ticket"), "session":.string("id"), "status":.null]))
                throw ManagedTerminalChannel.Failure.unknownDelivery
            default: fatalError()
            }
        }
        do {
            try await sessions.create(in:draft, directory:dir, generation:owner, send:send)
            fatalError()
        } catch ManagedTerminalChannel.Failure.unknownDelivery {}
        let restored = TerminalSessions(workspaces:fixtureWorkspaces(file))
        try await restored.create(in:thread, directory:dir, generation:UUID(), send:send)
        precondition(launches == 1 && restored.workspaces[thread].selected == .init(host:"host", session:"id"))
        precondition(restored.workspaces[thread].layout.state == .hidden)
        try restored.workspaces.reserve(.init(host:"previous-host", ticket:"ticket"), for:thread)
        do {
            try await restored.create(in:thread, directory:dir, generation:UUID(), send:send)
            fatalError()
        } catch TerminalSessions.Failure.unresolved {}
        precondition(launches == 1 && restored.workspaces[thread].pending == nil)
        let selected = TerminalReference(host:"host", session:"id")
        let second = TerminalSessions(workspaces:restored.workspaces)
        var lists = 0
        try await second.create(in:thread, directory:nil, generation:owner) { request in
            switch request.op {
            case "list":
                lists += 1
                return ["host":.string("host"), "version":.string(lists == 1 ? "1" : "3"), "sessions":.array(items)]
            case "reserveMutation":
                try restored.workspaces.update(thread) { $0.selected = selected }
                return ["ticket":.string("later")]
            case "create":
                let item = JSONValue.object(["session":.string("new"), "creation":.string("later"), "status":.null])
                items = [item]
                return ["host":.string("host"), "version":.string("3"), "session":.string("new"), "summary":item]
            default: fatalError()
            }
        }
        precondition(lists == 2 && second.summaries.count == 1)
        precondition(second.workspaces[thread].selected == selected)
        try await second.create(in:thread, directory:nil, generation:owner) { request in
            switch request.op {
            case "list":
                lists += 1
                if lists > 3 { throw CancellationError() }
                return ["host":.string("host"), "version":.string("3"), "sessions":.array(items)]
            case "reserveMutation": return ["ticket":.string("final")]
            case "create":
                return ["host":.string("host"), "version":.string("5"), "session":.string("done"), "summary":.object(["session":.string("done"), "creation":.string("final"), "status":.null])]
            default: fatalError()
            }
        } onResolved: { created in
            precondition(lists == 3 && second.workspaces[thread].selected == created)
        }
        precondition(second.needsRefresh && second.workspaces[thread].selected?.session == "done")
        try second.workspaces.update(draft) { $0.links = [selected]; $0.selected = selected }
        launches = 5
        items.append(.object(["creation":.string("ticket"), "session":.string("id"), "status":.integer(0)]))
        try await second.refresh(for:thread, generation:owner, send:send)
        var purged = false
        try await second.change(.discard, for:thread, ref:selected, generation:owner, send:{ request in
            if request.op == "reserveMutation" { return ["ticket":.string("remove")] }
            precondition(request.op == "discard")
            return ["host":.string("host"), "session":.string("id"), "version":.string("6"), "summary":.null]
        }, purge:{ ref, key in purged = ref == selected && key == thread })
        let reopened = fixtureWorkspaces(file)
        precondition(purged && reopened[draft].selected == nil && reopened[draft].links.isEmpty)
        precondition(!reopened[thread].links.contains(selected) && reopened[thread].selected?.session == "done")
        let locked = TerminalSessions(workspaces:TerminalWorkspaces(file:file) { _, _, _ in
            throw TerminalWorkspaces.Failure.unavailable
        })
        try await locked.refresh(for:thread, generation:owner, send:send)
        do {
            try await locked.change(.discard, for:thread, ref:selected, generation:owner, send:{ request in
                if request.op == "reserveMutation" { return ["ticket":.string("remove")] }
                if request.op == "list" { throw CancellationError() }
                return ["host":.string("host"), "session":.string("id"), "version":.string("8"), "summary":.null]
            }, purge:{ _, _ in })
            preconditionFailure()
        } catch TerminalSessions.Failure.cleanupFailed {}
        precondition(locked.needsRefresh && !locked.summaries.contains { $0.id == selected })
        print("Double tap, worktree directory, promotion during reservation, lost reply and host change passed")
    }
}

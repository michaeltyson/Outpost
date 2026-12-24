import Foundation

@main struct WorkspaceTests {
    @MainActor static func main() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "links.json")
        let store = fixtureWorkspaces(file)
        let draft = TerminalWorkspaceKey(macID: "mac", publicKey: "key", context: .draft(UUID().uuidString))
        let thread = TerminalWorkspaceKey(macID: "mac", publicKey: "key", context: .thread("thread"))
        let other = TerminalWorkspaceKey(macID: "other", publicKey: "key", context: .thread("thread"))
        let ticket = TerminalCreation(host: "host", ticket: "one")
        try store.reserve(ticket, for: draft)
        do {
            try store.reserve(ticket, for: draft)
            fatalError()
        } catch TerminalWorkspaces.Failure.occupied {}
        try store.promote(draft, to: other)
        precondition(store[other].pending == nil)
        try store.promote(draft, to: thread)
        precondition(fixtureWorkspaces(file)[thread].pending == ticket)
        try store.resolve(ticket, in: draft, session: "shell")
        try store.resolve(ticket, in: draft, session: "duplicate")
        let restored = fixtureWorkspaces(file)
        precondition(restored[thread].links == [.init(host:"host", session:"shell")])
        precondition(restored[thread].layout.state == .hidden && restored[draft].links.isEmpty)
        try restored.reserve(ticket, for: other)
        try restored.forget(macID:"mac")
        precondition(restored[thread].links.isEmpty && restored[other].pending == ticket)
        let backup = try Data(contentsOf: file)
        try Data("broken".utf8).write(to:file)
        let unavailable = fixtureWorkspaces(file)
        do {
            try unavailable.reserve(ticket, for: thread)
            fatalError()
        } catch TerminalWorkspaces.Failure.unavailable {}
        try backup.write(to:file)
        try unavailable.reloadIfNeeded()
        precondition(unavailable[other].pending == ticket)
        let explicit = TerminalReference(host:"host", session:"picked")
        try unavailable.update(other) {
            $0.links.append(explicit)
            $0.selected = explicit
        }
        try unavailable.resolve(ticket, in: other, session:"late")
        precondition(unavailable[other].selected == explicit && unavailable[other].links.count == 2)
        let second = TerminalCreation(host:"host", ticket:"two")
        try unavailable.reserve(second, for:other)
        try unavailable.update(other) {
            $0.selected = $0.links.last
            $0.selected = explicit
        }
        let relaunched = fixtureWorkspaces(file)
        try relaunched.resolve(second, in:other, session:"later")
        precondition(relaunched[other].selected == explicit)
        var legacy = TerminalWorkspace()
        legacy.pending = ticket
        try JSONEncoder().encode([thread:legacy]).write(to:file)
        let previous = fixtureWorkspaces(file)
        precondition(previous[thread].pending == ticket)
        try previous.resolve(ticket, in:thread, session:"restored")
        precondition(previous[thread].selected == nil && previous[thread].links.count == 1)
        let protected = try Data(contentsOf:file)
        try Data("unreadable".utf8).write(to:file)
        do {
            try fixtureWorkspaces(file).forget(macID:"mac")
            fatalError()
        } catch TerminalWorkspaces.Failure.unavailable {}
        try protected.write(to:file)
        let cleaned = fixtureWorkspaces(file)
        precondition(cleaned.readable && cleaned[thread].links.isEmpty)
        try cleaned.authorize(macID:"mac", scope:"grant-one")
        try cleaned.reserve(ticket, for:thread)
        let offline = fixtureWorkspaces(file)
        try offline.authorize(macID:"mac", scope:"grant-one")
        precondition(offline[thread].pending == ticket)
        try offline.authorize(macID:"mac", scope:"grant-two")
        precondition(fixtureWorkspaces(file)[thread].pending == nil)
        try JSONEncoder().encode([thread:legacy]).write(to:file)
        let migrated = fixtureWorkspaces(file)
        try migrated.authorize(macID:"mac", scope:"grant-three")
        precondition(fixtureWorkspaces(file)[thread].pending == ticket)
        print("Workspace isolation, promotion, relaunch, stale replies, forget and corruption passed")
    }
}

import Foundation
import Observation

struct TerminalSummary: Identifiable {
    let id: TerminalReference
    let ticket: String
    let name: String?
    let status: Int?
    let ending: Bool
    let truncated: Bool

    init(host: String, value: JSONValue) throws {
        guard let fields = value.objectValue, let session = fields["session"]?.stringValue,
              let ticket = fields["creation"]?.stringValue, fields["status"] == .null ||
                fields["status"]?.intValue != nil else { throw TerminalSessions.Failure.invalidReply }
        id = TerminalReference(host:host, session:session)
        self.ticket = ticket
        name = fields["name"]?.stringValue
        status = fields["status"]?.intValue
        ending = fields["ending"]?.boolValue ?? false
        truncated = fields["truncated"]?.boolValue ?? false
    }
}

@MainActor @Observable final class TerminalSessions {
    typealias Key = TerminalWorkspaceKey
    typealias Send = @MainActor (ManagedTerminalFrame) async throws -> [String: JSONValue]
    enum Failure: Error, Equatable {
        case cleanupFailed, invalidReply, lost, unresolved, rejected(String)
    }

    let workspaces: TerminalWorkspaces
    private(set) var needsRefresh = true
    private(set) var summaries: [TerminalSummary] = []
    private(set) var host: String?
    private var version: UInt64 = 0
    private var generation: UUID?
    private var opening = Set<Key>()

    init(workspaces: TerminalWorkspaces) { self.workspaces = workspaces }

    func reset() {
        generation = nil
        host = nil
        version = 0
        needsRefresh = true
        summaries = []
    }

    func isOpening(_ key: Key) -> Bool {
        opening.contains { workspaces.destination($0) == workspaces.destination(key) }
    }

    private func checked(_ result: [String:JSONValue]) throws -> [String:JSONValue] {
        if let code = result["error"]?.stringValue { throw Failure.rejected(code) }
        return result
    }

    func refresh(for key: Key, generation: UUID, send: Send) async throws {
        try workspaces.reloadIfNeeded()
        let pending = workspaces[key].pending
        let reconcile = pending != nil && !isOpening(key)
        let body = try checked(await send(.init(op:"list")))
        guard let host = body["host"]?.stringValue,
              let version = body["version"]?.stringValue.flatMap(UInt64.init),
              let values = body["sessions"]?.arrayValue, values.count <= 24 else { throw Failure.invalidReply }
        let summaries = try values.map { try TerminalSummary(host:host, value:$0) }
        if self.generation == generation, self.host == host, self.version > version { return }
        self.generation = generation
        self.host = host
        self.version = version
        self.summaries = summaries
        needsRefresh = false

        // A list on the reconnected owner follows any accepted create. Never
        // resend an uncertain creation, even if its ticket has since expired.
        if reconcile, let pending, workspaces[key].pending == pending {
            let match = summaries.first { $0.id.host == pending.host && $0.ticket == pending.ticket }
            try workspaces.resolve(pending, in:key, session:match?.id.session)
            if match == nil { throw Failure.unresolved }
        }
    }

    @discardableResult
    func create(in key: Key, directory: String?, generation: UUID, send: Send,
                onResolved: (TerminalReference) -> Void = { _ in }) async throws -> TerminalReference? {
        try workspaces.reloadIfNeeded()
        guard !isOpening(key) else { return nil }
        if workspaces[key].pending != nil {
            try await refresh(for:key, generation:generation, send:send)
            return nil
        }
        let selection = workspaces[key].selectionRevision
        opening.insert(key)
        defer { opening.remove(key) }
        try await refresh(for:key, generation:generation, send:send)
        guard let host else { throw Failure.invalidReply }
        let ticket = try await reserve("create", host:host, send:send)
        let operation = TerminalCreation(host:host, ticket:ticket)
        try workspaces.reserve(operation, for:key, selectWhenReady:selection == workspaces[key].selectionRevision)
        var args: [String:JSONValue] = ["ticket":.string(ticket), "columns":.integer(80), "rows":.integer(24)]
        if let directory { args["cwd"] = .string(directory) }
        let reply = try await send(.init(op:"create", hostID:host, body:args))
        if let code = reply["error"]?.stringValue {
            if ["invalidDirectory", "launchFailed", "sessionLimit", "invalidGeometry"].contains(code) {
                try workspaces.resolve(operation, in:key, session:nil)
            }
            throw Failure.rejected(code)
        }
        guard let session = reply["session"]?.stringValue, reply["host"] == .string(host) else {
            throw Failure.invalidReply
        }
        try workspaces.resolve(operation, in:key, session:session)
        let created = TerminalReference(host:host, session:session)
        // Notify the presenting manager in the same actor turn as selection,
        // before a version gap can suspend us in a follow-up list request.
        onResolved(created)
        try await apply(reply, for:key, send:send, to:created, generation:generation)
        return created
    }

    enum Mutation {
        case rename(String), end, discard
    }

    func change(_ mutation: Mutation, for key: Key, ref: TerminalReference, generation: UUID, send: Send,
                purge: (TerminalReference, Key) -> Void) async throws {
        guard host == ref.host, self.generation == generation,
              summaries.contains(where: { $0.id == ref }) else { throw Failure.lost }
        let op: String
        var body: [String: JSONValue] = [:]
        switch mutation {
        case .rename(let name): op = "rename"; body["name"] = .string(name)
        case .end: op = "end"
        case .discard: op = "discard"
        }
        body["ticket"] = .string(try await reserve(op, host:ref.host, send:send))
        let reply = try checked(await send(.init(op:op, hostID:ref.host, sessionID:ref.session, body:body)))
        var cleanupFailed = false
        if case .discard = mutation {
            guard reply["host"] == .string(ref.host), reply["session"] == .string(ref.session),
                  reply["summary"] == .null, reply["version"]?.stringValue.flatMap(UInt64.init) != nil
            else { throw Failure.invalidReply }
            // A newer list may be unavailable even after a confirmed discard.
            if host == ref.host { summaries.removeAll { $0.id == ref } }
            purge(ref, key)
            do { try workspaces.discard(ref, for:key) }
            catch { cleanupFailed = true }
        }
        try await apply(reply, for:key, send:send, to:ref, generation:generation)
        if cleanupFailed { throw Failure.cleanupFailed }
    }

    private func reserve(_ op: String, host: String, send: Send) async throws -> String {
        let reply = try checked(await send(.init(op:"reserveMutation", hostID:host, body:["mutation":.string(op)])))
        guard let ticket = reply["ticket"]?.stringValue else { throw Failure.invalidReply }
        return ticket
    }

    private func apply(_ reply: [String:JSONValue], for key: Key, send: Send, to ref: TerminalReference, generation: UUID) async throws {
        guard self.generation == generation, host == ref.host else { return }
        guard reply["host"] == .string(ref.host), reply["session"] == .string(ref.session),
              let version = reply["version"]?.stringValue.flatMap(UInt64.init),
              let value = reply["summary"] else { throw Failure.invalidReply }
        guard version > self.version else { return }
        if needsRefresh || version - self.version > 1 {
            // The mutation already succeeded. A failed follow-up list must
            // never prompt a repeat of the action that produced this receipt.
            needsRefresh = true
            try? await refresh(for:key, generation:generation, send:send)
            return
        }
        if value == .null {
            summaries.removeAll { $0.id == ref }
        } else {
            let item = try TerminalSummary(host:ref.host, value:value)
            guard item.id == ref else { throw Failure.invalidReply }
            if let index = summaries.firstIndex(where: { $0.id == ref }) {
                summaries[index] = item
            } else {
                summaries.append(item)
            }
        }
        self.version = version
    }
}

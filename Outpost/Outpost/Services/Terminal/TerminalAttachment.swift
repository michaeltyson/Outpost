import Foundation

// All requests from one viewer carry immutable routing and lease information.
// The transport separately checks the authenticated owner before dispatch.
@MainActor struct TerminalAttachment {
    typealias Body = [String:JSONValue]
    typealias Send = TerminalSessions.Send

    struct Position: Equatable {
        let line: UInt64
        let head: String?
        let part: Int
        let grapheme: Int?
        let columns: Int
        let revision: UInt64

        func at(_ line: UInt64, part: Int = 0) -> Self {
            if self.line == line && self.part == part { return self }
            return Self(line:line, part:part, columns:columns, revision:revision, head:head)
        }

        private init(line: UInt64, part: Int, columns: Int, revision: UInt64, head: String?) {
            self.head = head
            grapheme = part == 0 ? 0 : nil
            self.line = line
            self.part = part
            self.columns = columns
            self.revision = revision
        }

        init(_ body: Body, field: String, columns: Int, revision: UInt64) throws {
            head = body["head"]?.stringValue
            guard let line = body[field]?.stringValue.flatMap(UInt64.init), line > 0, line <= UInt64(Int64.max),
                  let part = body["part"]?.intValue, (0...131072).contains(part) else { throw Failure.invalid }
            if let offset = body["grapheme"]?.intValue {
                guard offset >= 0, offset <= part * columns else { throw Failure.invalid }
                grapheme = offset
            } else {
                grapheme = part == 0 ? 0 : nil
            }
            self.line = line
            self.part = part
            self.columns = columns
            self.revision = revision
        }
    }

    struct History {
        let primaryVersion: String?
        let grid: TerminalDisplayGrid
        let first: Position
        let next: Position?
        let more: Bool
        let clipped: Bool
        let revision: UInt64
    }

    struct Screen {
        let primaryVersion: String?
        let first: Position?
        let oldest: UInt64?
        let viewport: UInt64?
        let clipped: Bool
        let grid: TerminalDisplayGrid
        let revision: UInt64
        let snapshot: String
        let exitStatus: Int?
        let truncated: Bool
    }

    enum Failure: Error, Equatable {
        case host(String), invalid, incomplete
    }

    let reference: TerminalReference
    let lease: String
    let directory: String?
    let overflow: Bool
    private(set) var sequence: UInt64
    private(set) var incomplete: Bool
    private let send: Send

    init(_ reference: TerminalReference, send: @escaping Send) async throws {
        self.reference = reference
        self.send = send
        let reply = try Self.check(await send(.init(op:"attach", hostID:reference.host, sessionID:reference.session)))
        guard let lease = reply["lease"]?.stringValue,
              let receipt = reply["receipt"]?.objectValue,
              let sequence = receipt["sequence"]?.stringValue.flatMap(UInt64.init),
              let state = receipt["state"]?.stringValue else { throw Failure.invalid }
        self.lease = lease
        directory = reply["cwd"]?.stringValue
        overflow = reply["overflow"]?.boolValue ?? false
        self.sequence = sequence
        incomplete = !["idle", "written"].contains(state)
    }

    private static func check(_ value: Body) throws -> Body {
        if let error = value["error"]?.stringValue { throw Failure.host(error) }
        return value
    }

    func call(_ op: String, _ body: Body = [:]) async throws -> Body {
        try Task.checkCancellation()
        return try Self.check(await send(.init(op:op, hostID:reference.host, sessionID:reference.session,
                                               lease:lease, body:body)))
    }

    typealias BetweenPages = @MainActor () async throws -> Void

    func read(after acknowledged: String?, base: Screen? = nil, betweenPages: BetweenPages = {}) async throws -> Screen? {
        do {
            return try await capture(after:acknowledged, base:base, betweenPages:betweenPages)
        } catch Failure.host("expired") {
            // The shell may have exited between pages. Start again from the
            // retained final screen, never splice a new page into an old grid.
            return try await capture(after:nil, base:base, betweenPages:betweenPages)
        }
    }

    private func capture(after acknowledged: String?, base: Screen? = nil, betweenPages: BetweenPages = {}) async throws -> Screen? {
        var args: Body = [:]
        if let acknowledged { args["ack"] = .string(acknowledged) }
        if let base, base.snapshot == acknowledged { args["baseRevision"] = .string(String(base.revision)) }
        let first = try await call("snapshot", args)
        if acknowledged != nil, first["unchanged"] == .bool(true) { return nil }
        guard let token = first["snapshot"]?.stringValue,
              let value = first["revision"]?.stringValue, let revision = UInt64(value),
              let firstPage = first["page"]?.objectValue,
              first["status"] == .null || first["status"]?.intValue != nil else { throw Failure.invalid }
        if let base, revision < base.revision { throw Failure.invalid }
        let grid: TerminalDisplayGrid
        if first["base"] != nil || firstPage["end"] != nil {
            guard let base, base.snapshot == acknowledged, first["base"] == .string(base.snapshot),
                  first["baseRevision"] == .string(String(base.revision)), revision > base.revision,
                  let patched = try? TerminalDisplayGrid(first:firstPage, base:base.grid) else {
                throw Failure.host("expired")
            }
            grid = patched
        } else {
            // Once exit is known, finish the final grid without draining keys
            // into a dead PTY. The viewer discards them on publication.
            grid = try await assemble(firstPage, token:token, revision:value) {
                if first["status"] == .null { try await betweenPages() }
            }
        }
        let bounds = first["history"]?.objectValue
        let start = try bounds.map { try Position($0, field:"live", columns:grid.columns, revision:revision) }
        let oldest = bounds?["oldest"]?.stringValue.flatMap(UInt64.init)
        if let start {
            guard let oldest, oldest > 0, oldest <= start.line else { throw Failure.invalid }
        }
        let viewport = grid.alternate ? (bounds?["viewport"]?.stringValue.flatMap(UInt64.init) ?? oldest) : nil
        return Screen(primaryVersion:bounds?["primaryVersion"]?.stringValue, first:start, oldest:oldest, viewport:viewport, clipped:bounds?["clipped"]?.terminalScreenFlag ?? false,
                      grid:grid, revision:revision, snapshot:token, exitStatus:first["status"]?.intValue,
                      truncated:first["truncated"]?.boolValue ?? false)
    }

    private func assemble(_ firstPage: Body, token: String, revision value: String, betweenPages: BetweenPages) async throws -> TerminalDisplayGrid {
        var grid = try TerminalDisplayGrid(first:firstPage)
        while let offset = grid.next {
            try await betweenPages()
            let page = try await call("page", ["snapshot":.string(token), "offset":.integer(offset)])
            guard page["snapshot"] == .string(token), page["revision"] == .string(value) else {
                throw Failure.invalid
            }
            try grid.append(page)
        }
        return grid
    }

    func history(before end: Position, from start: Position? = nil,
                 betweenPages: BetweenPages = {}) async throws -> History {
        var body: Body = ["columns":.integer(end.columns), "revision":.string(String(end.revision))]
        if let head = end.head { body["head"] = .string(head) }
        if let start {
            body["from"] = .string(String(start.line))
            body["part"] = .integer(start.part)
            body["until"] = .string(String(end.line))
            body["untilPart"] = .integer(end.part)
        } else {
            body["before"] = .string(String(end.line))
            body["part"] = .integer(end.part)
        }
        let result = try await call("history", body)
        guard let token = result["snapshot"]?.stringValue,
              let value = result["revision"]?.stringValue, let revision = UInt64(value), revision >= end.revision,
              let firstPage = result["page"]?.objectValue,
              let more = result["more"]?.terminalScreenFlag, let clipped = result["clipped"]?.terminalScreenFlag else {
            throw Failure.invalid
        }
        let grid = try await assemble(firstPage, token:token, revision:value, betweenPages:betweenPages)
        guard !grid.alternate, grid.columns == end.columns, grid.rows <= 64 else { throw Failure.invalid }
        let first = try Position(result, field:"line", columns:grid.columns, revision:revision)
        var line = first.line
        var part = first.part
        for row in 0..<grid.rows {
            if grid.wrapped.contains(row) { part += 1 }
            else { line += 1; part = 0 }
        }
        let next = end.at(line, part:part)
        if let start {
            guard first.line == start.line, first.part == start.part,
                  (line, part) <= (end.line, end.part) else { throw Failure.invalid }
        } else if next != end { throw Failure.invalid }
        return History(primaryVersion:result["primaryVersion"]?.stringValue, grid:grid, first:first, next:next == end ? nil : next, more:more, clipped:clipped, revision:revision)
    }

    // User has inspected the screen. Query the host high-water mark before
    // accepting fresh input. Never infer it from bytes submitted by the phone.
    mutating func acknowledgeIncompleteInput() async throws {
        let receipt = try await call("status")
        guard let cursor = receipt["sequence"]?.stringValue.flatMap(UInt64.init),
              cursor >= sequence, let state = receipt["state"]?.stringValue,
              ["idle", "written", "partial", "cancelled"].contains(state) else { throw Failure.incomplete }
        sequence = cursor
        incomplete = false
    }

    mutating func paste(_ data: Data, cancelled: @escaping @MainActor @Sendable () -> Bool) async throws {
        guard !incomplete, sequence < UInt64.max, !data.isEmpty, data.count <= 1_048_576 else {
            throw Failure.invalid
        }
        let begin = try await call("pasteBegin", ["total":.integer(data.count)])
        guard let token = begin["paste"]?.stringValue else { throw Failure.invalid }
        let field = JSONValue.string(token)
        do {
            var offset = 0
            while offset < data.count {
                if cancelled() {
                    _ = try await call("pasteCancel", ["paste":field])
                    return
                }
                let end = min(offset + 12288, data.count)
                let bytes = data.dropFirst(offset).prefix(end - offset)
                let result = try await call("pasteChunk", ["paste":field, "offset":.integer(offset),
                                                           "data":.string(bytes.base64EncodedString())])
                guard result["offset"]?.intValue == end else { throw Failure.invalid }
                offset = end
            }
            if cancelled() {
                _ = try await call("pasteCancel", ["paste":field])
                return
            }
            let number = JSONValue.string(String(sequence + 1))
            incomplete = true
            let result: Body
            do {
                result = try Self.check(await send(.init(op:"pasteCommit", hostID:reference.host,
                    sessionID:reference.session, lease:lease, body:["paste":field, "sequence":number],
                    cancelled:cancelled)))
            } catch ManagedTerminalChannel.Failure.cancelledBeforeSend {
                incomplete = false
                _ = try await call("pasteCancel", ["paste":field])
                return
            }
            try await settle(result, number:number, paste:field, cancelled:cancelled)
        } catch {
            if !incomplete && !Task.isCancelled { _ = try? await call("pasteCancel", ["paste":field]) }
            throw error
        }
    }

    enum Key: String { case up, down, left, right, pageUp, pageDown, home, end, escape, tab, backspace, enter }

    struct Mouse {
        enum Action: String { case tap, up, down }
        let action: Action
        let x, y, columns, rows: Int
        var useCursorKeys = false
    }

    mutating func write(_ text: String, key: Key? = nil, mouse: Mouse? = nil,
                        cancelled: (@MainActor @Sendable () -> Bool)? = nil) async throws {
        guard !incomplete, sequence < UInt64.max, (key != nil || mouse != nil) == text.isEmpty, key == nil || mouse == nil, text.utf16.count <= 4096 else {
            throw Failure.incomplete
        }
        let next = sequence + 1
        let number = JSONValue.string(String(next))
        // Never retry the bytes. Any ambiguous result fences this attachment.
        incomplete = true
        var body: Body = ["sequence":number]
        if let mouse, mouse.useCursorKeys {
            body["alternateScroll"] = .string(mouse.action == .up ? "up" : "down")
        } else if let mouse {
            body["mouse"] = .string(mouse.action.rawValue)
            body["x"] = .integer(mouse.x)
            body["y"] = .integer(mouse.y)
            body["columns"] = .integer(mouse.columns)
            body["rows"] = .integer(mouse.rows)
        } else if let key { body["key"] = .string(key.rawValue) } else { body["text"] = .string(text) }
        let result: Body
        do {
            try Task.checkCancellation()
            result = try Self.check(await send(.init(op:"input", hostID:reference.host,
                sessionID:reference.session, lease:lease, body:body, cancelled:cancelled)))
        } catch ManagedTerminalChannel.Failure.cancelledBeforeSend where mouse != nil {
            incomplete = false
            return
        } catch Failure.host("invalidInput") where mouse?.useCursorKeys == true {
            incomplete = false
            throw Failure.host("mouseUnavailable")
        } catch Failure.host("mouseUnavailable") where mouse != nil {
            incomplete = false
            throw Failure.host("mouseUnavailable")
        }
        try await settle(result, number:number, paste:nil, scroll:mouse?.useCursorKeys == true, cancelled:{ false })
    }

    private mutating func settle(_ result: Body, number: JSONValue, paste: JSONValue?, scroll: Bool = false,
                                 cancelled: () -> Bool) async throws {
        var reply = result
        let deadline = ContinuousClock.now.advanced(by:.seconds(paste == nil ? 15 : 35))
        while reply["sequence"] == number && reply["state"] == .string("pending") {
            guard ContinuousClock.now < deadline else { throw Failure.incomplete }
            if let paste, cancelled() {
                reply = try await call("pasteCancel", ["paste":paste])
                break
            }
            try await Task.sleep(for:.milliseconds(15))
            reply = try await call("status")
        }
        guard reply["sequence"] == number else { throw Failure.incomplete }
        if scroll, reply["state"] == .string("cancelled") {
            sequence += 1
            incomplete = false
            throw Failure.host("mouseUnavailable")
        }
        if paste != nil, reply["state"] == .string("partial") || reply["state"] == .string("cancelled") {
            sequence += 1
            incomplete = reply["state"] == .string("partial")
            return
        }
        guard reply["state"] == .string("written") else { throw Failure.incomplete }
        sequence += 1
        incomplete = false
    }
}

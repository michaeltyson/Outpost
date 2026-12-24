import Foundation

@main struct AttachmentTest {
    @MainActor static func main() async throws {
        let ref = TerminalReference(host:"host", session:"id")
        try await searchRetained(ref)
        try await searchRetained(ref, large:true)
        var pointer = try await TerminalAttachment(ref) { request in
            if request.op == "attach" {
                return ["lease":.string("p"), "receipt":.object(["sequence":.string("0"), "state":.string("idle")])]
            }
            precondition(request.body["sequence"] == .string("1"))
            if request.cancelled?() == true { throw ManagedTerminalChannel.Failure.cancelledBeforeSend }
            if request.body["mouse"] == .string("tap") {
                precondition(request.body["columns"] == .integer(80) && request.body["text"] == nil)
                return ["error":.string("mouseUnavailable")]
            }
            precondition(request.body["text"] == .string("ok"))
            return ["sequence":.string("1"), "state":.string("written")]
        }
        do {
            try await pointer.write("", mouse:.init(action:.tap, x:4, y:2, columns:80, rows:24))
            preconditionFailure()
        } catch TerminalAttachment.Failure.host("mouseUnavailable") {}
        try await pointer.write("", mouse:.init(action:.up, x:4, y:2, columns:80, rows:24)) { true }
        try await pointer.write("ok")
        var pager = try await TerminalAttachment(ref) { request in
            if request.op == "attach" {
                return ["lease":.string("p"), "receipt":.object(["sequence":.string("0"), "state":.string("idle")])]
            }
            precondition(request.body["key"] == nil && request.body["alternateScroll"] == .string("down"))
            precondition(request.body["mouse"] == nil && request.body["sequence"] == .string("1"))
            return ["sequence":.string("1"), "state":.string("written")]
        }
        try await pager.write("", mouse:.init(action:.down, x:1, y:1, columns:80, rows:24, useCursorKeys:true))
        var inputs = 0
        var captures = 0
        let run: JSONValue = .array([.integer(0), .string("a"), .integer(0), .integer(0),
                                      .null, .null, .null, .integer(1)])
        var attachment = try await TerminalAttachment(ref) { request in
            precondition(request.hostID == ref.host && request.sessionID == ref.session)
            if request.op == "attach" {
                return ["lease":.string("viewer"), "receipt":.object(["sequence":.string("5"), "state":.string("written")])]
            }
            precondition(request.lease == "viewer")
            switch request.op {
            case "input":
                inputs += 1
                if inputs > 1 { throw ManagedTerminalChannel.Failure.unknownDelivery }
                precondition(request.body["sequence"] == .string("6"))
                return ["sequence":.string("6"), "state":.string("pending")]
            case "status":
                return ["sequence":.string("6"), "state":.string("written")]
            case "snapshot", "history":
                if request.op == "snapshot" { captures += 1 }
                if request.body["ack"] == .string("2") { return ["unchanged":.bool(true)] }
                let page: [String:JSONValue] = [
                    "offset":.integer(0), "geometry":.array([.integer(2),.integer(1)]),
                    "cursor":.array([.integer(0), .integer(0), .bool(true), .integer(1), .null]),
                    "wrapped":.array([]), "cells":.array([run]), "next":.integer(1),
                    "foreground":.null, "background":.null, "alternate":.bool(false),
                    "palette":.array((0..<256).map(JSONValue.integer))]
                if request.op == "history" {
                    precondition(request.body["before"] == .string("2") || request.body["until"] == .string("3"))
                    return ["snapshot":.string("2"), "revision":.string("2"), "page":.object(page),
                            "line":.string("1"), "part":.integer(0), "more":.bool(false), "clipped":.bool(false)]
                }
                let token = JSONValue.string(captures == 4 ? "1" : String(captures))
                return ["snapshot":token, "revision":token, "page":.object(page),
                        "history":.object(["oldest":.string("1"), "live":.string("2"), "part":.integer(0)]),
                        "status":captures == 1 ? .null : .integer(42)]
            case "page":
                if captures == 1 { return ["error":.string("expired")] }
                return ["snapshot":.string("2"), "revision":.string("2"),
                        "offset":.integer(1), "cells":.array([run])]
            default: fatalError()
            }
        }
        try await attachment.write("hello")
        precondition(attachment.sequence == 6)
        do {
            try await attachment.write("uncertain")
            fatalError()
        } catch ManagedTerminalChannel.Failure.unknownDelivery {}
        do {
            try await attachment.write("blocked")
            fatalError()
        } catch TerminalAttachment.Failure.incomplete {}
        precondition(inputs == 2)
        var opportunities = 0
        let final = try await attachment.read(after:nil) { opportunities += 1 }
        precondition(opportunities == 1) // The second capture already reported exit.
        precondition(final?.exitStatus == 42 && final?.grid.cells.count == 2)
        let prior = try await attachment.history(before:final!.first!) { opportunities += 1 }
        precondition(opportunities == 2)
        precondition(prior.first.line == 1 && !prior.more && prior.grid.cells.count == 2)
        let end = final!.first!.at(3)
        let forward = try await attachment.history(before:end, from:end.at(1))
        precondition(forward.next == end.at(2))
        do {
            _ = try await attachment.history(before:end, from:end.at(2))
            preconditionFailure("Unexpected forward page start")
        } catch TerminalAttachment.Failure.invalid {}
        let newer = try TerminalAttachment.Position(["line":.string("2"), "part":.integer(0)],
                                                    field:"line", columns:2, revision:3)
        do {
            _ = try await attachment.history(before:newer)
            fatalError("Stale history was accepted")
        } catch TerminalAttachment.Failure.invalid {}
        let unchanged = try await attachment.read(after:final?.snapshot)
        precondition(unchanged == nil && captures == 3)
        do {
            _ = try await attachment.read(after:nil, base:final)
            fatalError("A regressing full snapshot replaced the current grid")
        } catch TerminalAttachment.Failure.invalid {}
        for state in ["partial", "cancelled"] {
            let receipt: JSONValue = .object(["sequence":.string("9"), "state":.string(state)])
            var resumed = try await TerminalAttachment(ref) { request in
                if request.op == "attach" { return ["lease":.string("new"), "receipt":receipt] }
                if request.op == "status" { return receipt.objectValue! }
                precondition(request.body["text"] == .string("fresh") && request.body["sequence"] == .string("10"))
                return ["sequence":.string("10"), "state":.string("written")]
            }
            precondition(resumed.incomplete)
            try await resumed.acknowledgeIncompleteInput()
            try await resumed.write("fresh")
            precondition(resumed.sequence == 10)
        }
        let viewer = TerminalViewer(ref)
        var sends = 0
        await viewer.follow { request in
            sends += 1
            if request.op == "detach" { return [:] }
            if request.op == "attach" {
                return ["lease":.string("a"), "receipt":.object(["sequence":.string("0"), "state":.string("idle")])]
            }
            precondition(request.op == "snapshot")
            viewer.stop(purge:true)
            return ["error":.string("staleHost")]
        }
        viewer.type("must not reach the host")
        precondition(sends == 2 && viewer.state == .detached && viewer.screen == nil)
        var attempts = 0
        await viewer.follow { _ in
            attempts += 1
            if attempts == 1 { throw ManagedTerminalChannel.Failure.busy }
            return ["error":.string("staleHost")]
        }
        precondition(attempts == 2)
        precondition(viewer.state == .lost && !viewer.acceptsInput)
        let payload = Data((String(repeating:"a", count:12287) + "🌎\n").utf8)
        var received = Data()
        var paste = try await TerminalAttachment(ref) { request in
            switch request.op {
            case "attach":
                return ["lease":.string("a"), "receipt":.object(["sequence":.string("0"), "state":.string("idle")])]
            case "pasteBegin":
                precondition(request.body["total"]?.intValue == payload.count)
                return ["paste":.string("p")]
            case "pasteChunk":
                precondition(request.body["offset"]?.intValue == received.count)
                received.append(Data(base64Encoded:request.body["data"]!.stringValue!)!)
                return ["offset":.integer(received.count)]
            case "pasteCommit":
                precondition(received == payload && request.body["paste"] == .string("p"))
                return ["sequence":.string("1"), "state":.string("pending")]
            case "pasteCancel":
                return ["sequence":.string("1"), "state":.string("partial")]
            default: fatalError()
            }
        }
        var polls = 0
        try await paste.paste(payload) { polls += 1; return polls == 4 }
        precondition(paste.sequence == 1)
        precondition(paste.incomplete && received == payload)
        for (clipped, alternate, unchanged) in [(false,false,false), (true,false,false), (true,true,false), (true,true,true)] {
            let reader = TerminalViewer(ref)
            var race = clipped
            let readTask = Task {
                await reader.follow { request in
                    if request.op == "attach" {
                        return ["lease":.string("x"), "receipt":.object(["sequence":.string("0"), "state":.string("idle")])]
                    }
                    if request.op == "detach" { return [:] }
                    if request.op == "input" && race {
                        race = false
                        return ["error":.string("exited")]
                    }
                    precondition(request.op == "snapshot" || request.op == "history")
                    let live = request.op == "snapshot" && reader.state == .connecting
                    if request.op == "snapshot" && !live && reader.acceptsInput {
                        reader.type("", key:.up)
                        if clipped { reader.paste("discard"); precondition(reader.pasting) }
                    }
                    var page: [String:JSONValue] = [
                        "offset":.integer(0), "geometry":.array([.integer(1),.integer(1)]),
                        "cursor":.array([.integer(0), .integer(0), .bool(false), .integer(1), .null]),
                        "wrapped":.array([]), "cells":.array([run]), "foreground":.null, "background":.null,
                        "alternate":.bool(false), "palette":.array((0..<256).map(JSONValue.integer))]
                    if unchanged && request.op == "history" { precondition(request.body["head"] == .string("1")) }
                    if alternate && request.op == "snapshot" { page["alternate"] = .bool(true) }
                    if !live && race {
                        page["geometry"] = .array([.integer(2),.integer(1)])
                        page["next"] = .integer(1)
                    }
                    return ["snapshot":.string("read"), "revision":.string(request.op == "history" && clipped ? "2" : "1"), "page":.object(page),
                            "status":live || race ? .null : .integer(0), "line":.string("1"), "part":.integer(0), "more":.bool(false),
                            "primaryVersion":.string(unchanged ? "old" : "new"), "head":.string(unchanged ? "1" : "2"),
                            "clipped":.bool(clipped), "history":.object(["head":.string("1"), "primaryVersion":.string("old"), "clipped":.bool(clipped), "oldest":.string("1"), "live":.string("2"), "part":.integer(0)])]
                }
            }
            let deadline = ContinuousClock.now.advanced(by:.seconds(2))
            while reader.state != .exited(0) && ContinuousClock.now < deadline {
                try await Task.sleep(for:.milliseconds(10))
            }
            precondition(reader.state == .exited(0) && !reader.pasting)
            precondition(reader.reading == nil)
            reader.freeze()
            precondition(reader.reading != nil)
            let pane = UUID()
            reader.presentation(pane, visible:false)
            try await Task.sleep(for:.milliseconds(150))
            reader.presentation(pane, visible:true)
            precondition(reader.reading == nil)
            reader.freeze(primary:alternate)
            reader.selectAllRetained()
            let selectionDeadline = ContinuousClock.now.advanced(by:.seconds(3))
            while reader.reading?.selectingAll == true && ContinuousClock.now < selectionDeadline {
                try await Task.sleep(for:.milliseconds(10))
            }
            if unchanged {
                precondition(reader.reading?.text == "a" && reader.reading?.notice == nil)
            } else if clipped {
                if alternate { precondition(reader.reading?.notice?.contains("primary screen changed") == true) }
                precondition(reader.reading?.notice != nil && reader.reading?.selection == nil)
            } else {
                precondition(reader.reading?.text == "a\na" && reader.reading?.before == nil)
                precondition(reader.reading?.selection == NSRange(location:0, length:3))
                reader.find("a", restart:true)
                precondition(reader.reading?.selection?.location == 2)
                reader.find("a")
                precondition(reader.reading?.selection?.location == 0)
                reader.find("a", earlier:false)
                precondition(reader.reading?.selection?.location == 2)
                reader.find("a\na", restart:true)
                precondition(reader.reading?.selection?.length == 3)
            }
            readTask.cancel()
            await readTask.value
            precondition(reader.reading != nil)
            reader.stop(purge:true)
            precondition(reader.reading == nil)
        }
        let background = TerminalViewer(ref)
        let hidden = UUID(), visible = UUID()
        background.presentation(hidden, visible:true)
        var statusReads = 0
        var screenReads = 0
        let monitoring = Task {
            await background.follow { request in
                switch request.op {
                case "attach":
                    return ["lease":.string("x"), "receipt":.object(["sequence":.string("0"), "state":.string("idle")])]
                case "status": statusReads += 1; return ["revision":.string("7")]
                case "snapshot":
                    screenReads += 1
                    if screenReads == 1 { background.presentation(hidden, visible:false) }
                    else { precondition(request.body["ack"] == nil) }
                    return ["snapshot":.string("grid"), "revision":.string("7"),
                            "status":screenReads == 1 ? .null : .integer(0),
                            "page":.object(["offset":.integer(0), "geometry":.array([.integer(1),.integer(1)]),
                              "cursor":.array([.integer(0), .integer(0), .bool(false), .integer(1), .null]),
                              "wrapped":.array([]), "cells":.array([run]), "foreground":.null, "background":.null,
                              "alternate":.bool(false), "palette":.array((0..<256).map(JSONValue.integer))])]
                case "detach": return [:]
                default: fatalError()
                }
            }
        }
        let timeout = ContinuousClock.now.advanced(by:.seconds(2))
        while statusReads == 0 && ContinuousClock.now < timeout {
            try await Task.sleep(for:.milliseconds(10))
        }
        precondition(background.observedRevision == 7 && screenReads == 1 && statusReads == 1 && !background.acceptsInput)
        background.resize(columns:80, rows:24)
        try await Task.sleep(for:.milliseconds(210))
        background.presentation(visible, visible:true)
        background.type("must not reach exited host")
        while background.state != .exited(0) && ContinuousClock.now < timeout {
            try await Task.sleep(for:.milliseconds(10))
        }
        precondition(screenReads == 2 && background.state == .exited(0))
        monitoring.cancel()
        await monitoring.value
        let pool = TerminalViewerPool()
        let key = TerminalWorkspaceKey(macID:"mac", publicKey:"pk", context:.manager)
        pool.authorize(macID:key.macID, publicKey:key.publicKey, scope:"one")
        let shared = pool.viewer(for:ref, key:key, create:true)!
        let generation = UUID()
        var leases = 0
        let send: TerminalSessions.Send = { _ in
            leases += 1
            try await Task.sleep(for:.seconds(10))
            throw CancellationError()
        }
        let first = Task { await pool.observe(shared, generation:generation, send:send) }
        while leases == 0 { await Task.yield() }
        let second = Task { await pool.observe(shared, generation:generation, send:send) }
        try await Task.sleep(for:.milliseconds(30))
        first.cancel()
        await first.value
        pool.trim(limit:0)
        precondition(shared.state == .connecting && leases == 1)
        second.cancel()
        await second.value
        precondition(shared.state == .detached && pool.viewer(for:ref, key:key, create:false) === shared)
        pool.authorize(macID:key.macID, publicKey:key.publicKey, scope:"two")
        precondition(pool.viewer(for:ref, key:key, create:false) == nil)
        pool.forget(macID:key.macID)
        precondition(pool.viewer(for:ref, key:key, create:true) == nil)
        print("Lease binding, pending writes, uncertain input and exit during snapshot passed")
    }

    @MainActor static func searchRetained(_ ref: TerminalReference, large: Bool = false) async throws {
        let viewer = TerminalViewer(ref)
        var rows = ["z", "👩🏽‍💻", "e\u{301}", "α", "x", "q", "n", "🎯", "a", "b"]
        if large {
            let cluster = "🚀" + String(repeating:"\u{E0100}", count:1023)
            rows.insert(contentsOf:Array(repeating:cluster, count:1025), at:4)
            precondition(rows.joined().utf8.count > 4 * 1024 * 1024)
        }
        var cancel = false
        var expire = false
        var historyCount = 0
        let task = Task {
            await viewer.follow { request in
                if request.op == "attach" {
                    return ["lease":.string("find"), "receipt":.object(["sequence":.string("0"), "state":.string("idle")])]
                }
                if request.op == "detach" { return [:] }
                let history = request.op == "history"
                let forward = request.body["from"] != nil
                let part = request.body["part"]?.intValue ?? rows.count - 1
                let index = history && !forward ? part - 1 : part
                if history {
                    historyCount += 1
                    if cancel { viewer.cancelFind(); cancel = false }
                    if expire { return ["error":.string("historyUnavailable")] }
                }
                let cell: JSONValue = .array([.integer(0), .string(rows[index]), .integer(0), .integer(0),
                                               .null, .null, .null, .integer(1)])
                let grid: [String:JSONValue] = [
                    "offset":.integer(0), "geometry":.array([.integer(1),.integer(1)]),
                    "cursor":.array([.integer(0), .integer(0), .bool(false), .integer(1), .null]),
                    "wrapped":.array(history ? [.integer(0)] : []), "cells":.array([cell]),
                    "foreground":.null, "background":.null, "alternate":.bool(false),
                    "palette":.array((0..<256).map(JSONValue.integer))]
                return ["snapshot":.string("search"), "revision":.string("1"), "page":.object(grid),
                        "status":.integer(0), "line":.string("1"), "part":.integer(index), "grapheme":.integer(index),
                        "more":.bool(index > 0), "clipped":.bool(false),
                        "history":.object(["oldest":.string("1"), "live":.string("1"), "part":.integer(rows.count-1), "grapheme":.integer(rows.count-1)])]
            }
        }
        defer { task.cancel() }
        func wait(_ predicate: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by:.seconds(large ? 30 : 4))
            while !predicate() && ContinuousClock.now < deadline { try await Task.sleep(for:.milliseconds(10)) }
            precondition(predicate())
        }
        try await wait { viewer.state == .exited(0) }
        viewer.freeze()
        try await wait { viewer.reading?.text == "ab" }
        let original = viewer.reading!.id
        cancel = true
        viewer.find("👩🏽‍💻e\u{301}")
        try await wait { !cancel }
        precondition(viewer.reading?.id == original && viewer.reading?.selection == nil)
        viewer.find("👩🏽‍💻e\u{301}")
        try await wait { viewer.reading?.selection != nil }
        func selected() -> String {
            let current = viewer.reading!
            return (current.text as NSString).substring(with:current.selection!)
        }
        precondition(selected() == "👩🏽‍💻e\u{301}" && viewer.reading!.chunks.count < rows.count)
        if large {
            precondition(historyCount > 1024 && viewer.reading!.text.utf8.count < 16 * 1024)
            return
        }
        let earlier = viewer.reading!.id
        expire = true
        let count = historyCount
        viewer.find("🎯a", earlier:false)
        try await wait { historyCount > count }
        precondition(viewer.reading?.id == earlier && viewer.reading?.searchMessage?.contains("expired") == true)
        expire = false
        viewer.find("🎯a", earlier:false)
        try await wait { viewer.reading?.id != earlier }
        precondition(selected() == "🎯a")
        viewer.find("👩🏽‍💻e\u{301}")
        try await wait { selected() == "👩🏽‍💻e\u{301}" }
        viewer.find("🎯a", restart:true)
        try await wait { selected() == "🎯a" }
        viewer.find("👩🏽‍💻e\u{301}")
        try await wait { selected() == "👩🏽‍💻e\u{301}" }
        viewer.find("b", restart:true)
        precondition(selected() == "b")
        viewer.selectAllRetained()
        try await wait { viewer.reading?.selectingAll == false }
        precondition(selected() == rows.joined())
    }
}

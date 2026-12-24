import Foundation
import Observation

// A viewer is shared by links to one session. Geometry, keyboard and SwiftUI
// presentation changes never allocate a lease or restart the shell.
@MainActor @Observable final class TerminalViewer {
    enum State: Equatable { case detached, connecting, live, exited(Int), lost, unavailable }
    let reference: TerminalReference
    private(set) var state = State.detached
    private(set) var screen: TerminalAttachment.Screen?
    private(set) var directory: String?
    private(set) var uncertain = false
    private(set) var overflow = false
    private(set) var writing = false
    @ObservationIgnored private var inFlight: Task<TerminalAttachment.Body, Error>?
    struct Reading {
        var id = UUID()
        let oldest: UInt64?
        let head: String?
        let viewport: UInt64?
        let primaryVersion: String?
        let revision: UInt64
        var text: String
        var origin: TerminalAttachment.Position?
        var before: TerminalAttachment.Position?
        var next: TerminalAttachment.Position?
        var limit: TerminalAttachment.Position?
        var tail = ""
        var prepended = 0
        var incomplete: Bool { before != nil || next != nil }
        let clipped: Bool
        var notice: String?
        var top: Int?
        var pixelOffset: Double = 0
        var selection: NSRange?
        var loading = false
        var selectingAll = false
        var searchMessage: String?
        var moveToMatch = false
        var selectionRequest: UUID?
        var hasFollowingRows = true

        struct Chunk {
            let first: TerminalAttachment.Position
            let units: Int
        }

        // Only offsets and cursors. The live tail is already part of the
        // frozen screen and is never requested again from the host.
        var chunks: [Chunk] = []

        // Keep whole pages at the search edge so even a match split over
        // several short pages can be selected and paged in either direction.
        mutating func trimForSearch(earlier: Bool, overlap: Int) {
            guard chunks.count > 1 else { return }
            var keep = 0, units = 0
            while keep < chunks.count && (keep == 0 || units < overlap) {
                units += chunks[earlier ? keep : chunks.count - 1 - keep].units
                keep += 1
            }
            guard keep < chunks.count else { return }
            let source = text as NSString
            if earlier {
                next = chunks[keep].first
                text = source.substring(to:units)
                chunks.removeLast(chunks.count - keep)
            } else {
                chunks.removeFirst(chunks.count - keep)
                origin = chunks[0].first
                before = origin
                text = source.substring(from:source.length - units)
            }
            prepended = 0
        }

        @MainActor mutating func include(_ page: TerminalAttachment.History,
                                         before: TerminalAttachment.Position, from: TerminalAttachment.Position?) {
            // A hidden primary viewport can be redrawn without scrolling.
            // Only the portion strictly before it is stable across revisions.
            let unchanged = page.primaryVersion != nil && page.primaryVersion == self.primaryVersion
            if let viewport = self.viewport, self.revision != page.revision, !unchanged {
                let end = page.next ?? before
                if end.line > viewport || (end.line == viewport && end.part > 0) {
                    self.notice = "The primary screen changed. Tap to return to the live terminal."
                    return
                }
            }
            let sameHead = page.first.head != nil && page.first.head == self.head
            if (from == nil || self.origin == nil) && !page.more && (self.oldest != page.first.line || self.clipped != page.clipped ||
                               (page.clipped && !sameHead && self.revision != page.revision)) {
                self.notice = "Some earlier output expired. Only loaded text can be copied."
                if from == nil { return }
            }
            if from != nil {
                let tail = self.tail
                var suffix = page.grid.readingText(continues:page.next != nil || !tail.isEmpty)
                if page.next == nil { suffix += tail }
                guard self.text.utf8.count + suffix.utf8.count <= 4 * 1024 * 1024 else {
                    self.notice = "Reading limit reached. Only loaded text can be copied."
                    return
                }
                if self.origin == nil {
                    self.origin = page.first
                    self.before = page.more ? page.first : nil
                }
                chunks.append(Chunk(first:page.first, units:suffix.utf16.count - (page.next == nil ? tail.utf16.count : 0)))
                self.text += suffix
                self.hasFollowingRows = true
                self.next = page.next
                return
            }
            let prefix = page.grid.readingText(continues:self.hasFollowingRows == true)
            guard self.text.utf8.count + prefix.utf8.count <= 4 * 1024 * 1024 else {
                self.notice = "Reading limit reached. Only loaded text can be copied."
                return
            }
            let added = prefix.utf16.count
            chunks.insert(Chunk(first:page.first, units:added), at:0)
            self.prepended += added
            self.text.insert(contentsOf:prefix, at:self.text.startIndex)
            if let top = self.top { self.top = top + prefix.utf16.count }
            if let selection = self.selection {
                self.selection = NSRange(location:selection.location + prefix.utf16.count, length:selection.length)
            }
            self.origin = page.first
            self.hasFollowingRows = true
            self.before = page.more ? page.first : nil
        }
    }

    private(set) var reading: Reading?
    private var olderRequested = false
    private var newerRequested = false

    func freeze(primary: Bool = false) {
        cancelPointerInput()
        pointer = nil
        guard let screen, !pasting, reading == nil else { return }
        let hasHistory = screen.first.map { $0.line > (screen.oldest ?? $0.line) || $0.part > 0 } ?? false
        let earlier = (primary || !screen.grid.alternate) && hasHistory ? screen.first : nil
        let separate = primary && screen.grid.alternate
        let tail = separate ? "" : screen.grid.readingText(continues:false)
        reading = Reading(oldest:screen.oldest, head:screen.first?.head, viewport:screen.viewport, primaryVersion:screen.primaryVersion,
                          revision:screen.revision, text:tail,
                          origin:screen.grid.alternate && !primary ? nil : screen.first, before:earlier,
                          limit:earlier, tail:tail, clipped:screen.clipped,
                          notice:separate && earlier == nil ? "No primary history available." : nil,
                          hasFollowingRows:!separate)
        olderRequested = earlier != nil
    }

    func rememberReading(id: UUID, top: Int, pixels: Double, selection: NSRange?) {
        guard reading?.id == id else { return }
        reading?.top = top
        reading?.pixelOffset = pixels
        reading?.selection = selection
    }

    func newer() {
        guard reading?.next != nil, reading?.loading == false, reading?.notice == nil else { return }
        newerRequested = true
    }

    func older() {
        guard reading?.before != nil, reading?.loading == false, reading?.notice == nil else { return }
        olderRequested = true
    }

    var canPage: Bool {
        switch state {
        case .live, .exited: return true
        default: return false
        }
    }

    private struct Search {
        let id = UUID()
        let query: String
        let earlier: Bool
        var window: Reading
        var overlap: Int
    }

    @ObservationIgnored private var search: Search?

    func find(_ query: String, earlier: Bool = true, restart: Bool = false) {
        cancelFind()
        guard var current = reading, !query.isEmpty, !current.selectingAll else { return }
        guard query.utf8.count <= 4096 else {
            reading?.searchMessage = "Search text is too long (4 KB maximum)."
            return
        }
        // Return starts at the frozen live boundary even after an earlier
        // result has moved the visible window deep into scrollback.
        if restart, earlier, current.next != nil, let end = current.limit {
            current = Reading(oldest:current.oldest, head:current.head, viewport:current.viewport,
                              primaryVersion:current.primaryVersion, revision:current.revision,
                              text:current.tail, origin:end, before:end, limit:end, tail:current.tail,
                              clipped:current.clipped, hasFollowingRows:current.viewport == nil)
        }
        let source = current.text as NSString
        let selection = restart ? nil : current.selection
        let start = earlier ? 0 : selection.map(NSMaxRange) ?? 0
        let end = earlier ? selection?.location ?? source.length : source.length
        guard start >= 0, start <= end, end <= source.length else { return }
        let match = source.range(of:query, options:earlier ? [.literal, .backwards] : [.literal],
                                 range:NSRange(location:start, length:end-start))
        if match.location != NSNotFound {
            current.selection = match
            current.moveToMatch = true
            current.selectionRequest = UUID()
            let moved = current.id != reading?.id
            if moved {
                current.top = match.location
                olderRequested = true
                newerRequested = false
            }
            reading = current
            return
        }
        guard (earlier ? current.before : current.next) != nil else {
            reading?.searchMessage = earlier ? "No earlier match" : "No later match"
            return
        }
        guard canPage, current.origin != nil else {
            reading?.searchMessage = "Only loaded text could be searched."
            return
        }
        current.id = UUID()
        current.selection = nil
        current.top = nil
        current.pixelOffset = 0
        current.loading = false
        current.notice = nil
        current.searchMessage = nil
        let overlap = min(query.utf16.count - 1, end - start)
        current.trimForSearch(earlier:earlier, overlap:overlap)
        search = Search(query:query, earlier:earlier, window:current, overlap:overlap)
        reading?.searchMessage = "Searching retained output…"
    }

    func cancelFind() {
        search = nil
        reading?.searchMessage = nil
    }

    private func searchPage(_ viewer: TerminalAttachment, token: UUID,
                            betweenPages: TerminalAttachment.BetweenPages) async throws {
        guard var scan = search else { return }
        let from = scan.earlier ? nil : scan.window.next
        guard let end = scan.earlier ? scan.window.before : scan.window.limit else { cancelFind(); return }
        do {
            let page = try await viewer.history(before:end, from:from) {
                try await betweenPages()
                guard self.search?.id == scan.id else { throw CancellationError() }
            }
            try validate(token)
            guard search?.id == scan.id else { return }
            let previous = scan.window.text.utf16.count
            scan.window.include(page, before:end, from:from)
            if let notice = scan.window.notice {
                cancelFind()
                reading?.searchMessage = notice
                return
            }
            let source = scan.window.text as NSString
            let length = source.length - previous + min(previous, scan.overlap)
            let range = NSRange(location:scan.earlier ? 0 : source.length - length, length:length)
            let match = source.range(of:scan.query, options:scan.earlier ? [.literal, .backwards] : [.literal], range:range)
            if match.location != NSNotFound {
                scan.window.selection = match
                scan.window.moveToMatch = true
                scan.window.selectionRequest = UUID()
                scan.window.top = match.location
                olderRequested = false
                newerRequested = false
                search = nil
                reading = scan.window
            } else if (scan.earlier ? scan.window.before : scan.window.next) != nil {
                scan.overlap = min(length, scan.query.utf16.count - 1)
                scan.window.trimForSearch(earlier:scan.earlier, overlap:scan.overlap)
                search = scan
            } else {
                cancelFind()
                reading?.searchMessage = scan.earlier ? "No earlier match" : "No later match"
            }
        } catch is CancellationError where search?.id != scan.id {
            try validate(token)
        } catch TerminalAttachment.Failure.host(let code) where ["historyUnavailable","historyLimit","expired","captureFailed","oversizedCluster"].contains(code) {
            try validate(token)
            guard search?.id == scan.id else { return }
            cancelFind()
            reading?.searchMessage = "Output expired or could not be searched."
        }
    }

    func selectAllRetained() {
        cancelFind()
        reading?.moveToMatch = false
        guard let reading, reading.notice == nil else { return }
        if !reading.incomplete {
            self.reading?.selection = NSRange(location:0, length:reading.text.utf16.count)
            self.reading?.selectionRequest = UUID()
            self.reading?.selectingAll = false
        } else {
            guard canPage else { return }
            self.reading?.selectingAll = true
            if reading.before != nil { older() } else { newer() }
        }
    }

    func cancelSelectionLoad() {
        cancelFind()
        reading?.selectingAll = false
        olderRequested = false
        newerRequested = false
    }

    func latest() {
        cancelFind()
        olderRequested = false
        newerRequested = false
        reading = nil
    }

    private func loadPage(_ viewer: TerminalAttachment, token: UUID, betweenPages: TerminalAttachment.BetweenPages) async throws {
        let from = newerRequested ? reading?.next : nil
        if from == nil { olderRequested = false }
        newerRequested = false
        guard let id = reading?.id, let before = from == nil ? reading?.before : reading?.limit else { return }
        reading?.loading = true
        defer {
            if reading?.id == id {
                reading?.loading = false
                if reading?.notice != nil { reading?.selectingAll = false }
                if reading?.selectingAll == true { selectAllRetained() }
            }
        }
        do {
            let page = try await viewer.history(before:before, from:from, betweenPages:betweenPages)
            try validate(token)
            guard reading?.id == id else { return }
            reading?.include(page, before:before, from:from)
        } catch TerminalAttachment.Failure.host(let code) where ["historyUnavailable","historyLimit","expired","captureFailed","oversizedCluster"].contains(code) {
            try validate(token)
            if reading?.id == id { reading?.notice = "Earlier output is unavailable. Only loaded text can be copied." }
        }
    }

    private var refreshOnReveal = false
    private var presentations: [UUID:Bool] = [:]
    private(set) var observedRevision: UInt64?

    func presentation(_ id: UUID, visible: Bool?) {
        presentations[id] = visible
        if visible != true {
            if !presentations.values.contains(true) {
                cancelPointerInput()
                latest()
            }
            setPointer(nil, for:id)
        }
    }

    private var hidden: Bool { !presentations.isEmpty && !presentations.values.contains(true) }
    private var activity = UUID()
    private var reviewRequested = false
    enum Pointer { case mouse, scroll }
    private var pointerGeneration = UUID()
    private struct PointerMode: Equatable {
        let owner: UUID
        let mode: Pointer
    }

    func pointer(for id: UUID) -> Pointer? { pointer?.owner == id ? pointer?.mode : nil }

    func setPointer(_ mode: Pointer?, for id: UUID) {
        if let mode {
            guard presentations[id] == true, acceptsInput, !pasting, reading == nil,
                  screen?.grid.mouse == true else { return }
            pointer = PointerMode(owner:id, mode:mode)
        } else if pointer?.owner == id {
            pointer = nil
        }
    }

    private var pointer: PointerMode? {
        didSet {
            guard oldValue != pointer else { return }
            cancelPointerInput()
        }
    }

    private func cancelPointerInput() {
        pointerGeneration = UUID()
        let count = queued.count
        queued.removeAll { $0.mouse != nil }
        queuedSize -= count - queued.count
    }

    func scrollsApp(in id: UUID) -> Bool {
        guard acceptsInput, !pasting, reading == nil else { return false }
        if let pointer { return pointer.owner == id && pointer.mode == .scroll }
        return screen?.grid.alternate == true
    }

    func point(_ action: TerminalAttachment.Mouse.Action, x: Int, y: Int, from id: UUID) {
        guard presentations[id] == true, reading == nil, acceptsInput, !pasting, let grid = screen?.grid,
              action == .tap ? pointer(for:id) == .mouse && grid.mouse : scrollsApp(in:id),
              (0..<grid.columns).contains(x), (0..<grid.rows).contains(y),
              queued.count < 8, queuedSize < 4096 else { return }
        queued.append(("", nil, .init(action:action, x:x, y:y, columns:grid.columns, rows:grid.rows,
                                      useCursorKeys:!grid.mouse)))
        queuedSize += 1
    }

    private var queued: [(text: String, key: TerminalAttachment.Key?, mouse: TerminalAttachment.Mouse?)] = []
    private var queuedSize = 0
    var canRepeatKey: Bool { acceptsInput && !pasting && reading == nil && queued.isEmpty }
    private var pendingPaste: Data?
    private var cancelRequested = false
    var pasting: Bool { pendingPaste != nil }

    func paste(_ text: String) {
        guard acceptsInput, !pasting, !text.isEmpty, text.utf8.count <= 1_048_576 else { return }
        latest()
        pendingPaste = Data(text.utf8)
        cancelRequested = false
    }

    func cancelPaste() { cancelRequested = true }
    private var requestedSize: [Int]?
    private var resizeAfter = ContinuousClock.now

    init(_ reference: TerminalReference) { self.reference = reference }

    var acceptsInput: Bool { state == .live && !uncertain && !refreshOnReveal }

    func type(_ text: String, key: TerminalAttachment.Key? = nil) {
        guard acceptsInput, !pasting, (key != nil) == text.isEmpty else { return }
        if queued.contains(where: { $0.mouse?.useCursorKeys == true }) { cancelPointerInput() }
        queuedSize += max(1, text.utf16.count)
        guard queuedSize <= 4096 else {
            uncertain = true
            queued = []
            queuedSize = 0
            return
        }
        if key == nil, !queued.isEmpty, queued.last?.key == nil, queued.last?.mouse == nil {
            queued[queued.count - 1].text += text
        } else {
            queued.append((text, key, nil))
        }
    }

    func confirmInspection() {
        if uncertain && state == .live { reviewRequested = true }
    }

    func resize(columns: Int, rows: Int) {
        guard columns > 0, rows > 0, columns <= 512, rows <= 512, columns * rows <= 65536,
              requestedSize != [columns, rows] else { return }
        requestedSize = [columns, rows]
        resizeAfter = .now.advanced(by:.milliseconds(180))
    }

    private func discardInput() {
        pointer = nil
        pendingPaste = nil
        if writing || !queued.isEmpty { uncertain = true }
        writing = false
        reviewRequested = false
        queued = []
        queuedSize = 0
    }

    func stop(purge: Bool = false) {
        activity = UUID()
        cancelSelectionLoad()
        inFlight?.cancel()
        inFlight = nil
        discardInput()
        state = .detached
        if purge {
            latest()
            observedRevision = nil
            screen = nil
            directory = nil
            uncertain = false
            overflow = false
        }
    }

    func follow(send: @escaping TerminalSessions.Send) async {
        stop()
        let token = activity
        state = .connecting
        do {
            var viewer = try await TerminalAttachment(reference) { [weak self] request in
                // A previous lease may finish detaching while its successor
                // attaches. Only retry a local refusal before counter allocation.
                let deadline = ContinuousClock.now.advanced(by:.seconds(3))
                while true {
                    do {
                        if request.op == "detach" { return try await send(request) }
                        guard let self else { throw CancellationError() }
                        try self.validate(token)
                        let transmission = Task {
                            try Task.checkCancellation()
                            return try await send(request)
                        }
                        self.inFlight = transmission
                        defer { if self.activity == token { self.inFlight = nil } }
                        return try await withTaskCancellationHandler {
                            try await transmission.value
                        } onCancel: {
                            transmission.cancel()
                        }
                    } catch ManagedTerminalChannel.Failure.busy {
                        guard ContinuousClock.now < deadline else { throw ManagedTerminalChannel.Failure.busy }
                        try await Task.sleep(for:.milliseconds(20))
                    }
                }
            }
            defer {
                let current = viewer
                Task { _ = try? await current.call("detach") }
            }
            try validate(token)
            directory = viewer.directory
            overflow = viewer.overflow
            uncertain = uncertain || viewer.incomplete
            if reading?.before != nil && reading?.notice == nil { olderRequested = true }
            var ack: String?
            var idle = 0
            // Read from a value copy of the lease while the single writer
            // advances sequence numbers between bounded grid pages.
            func drainInput() async throws -> Bool {
                try validate(token)
                for _ in 0..<4 {
                    guard acceptsInput && !queued.isEmpty else { break }
                    let input = queued.removeFirst()
                    queuedSize -= max(1, input.text.utf16.count)
                    writing = true
                    let generation = pointerGeneration
                    do {
                        if let mouse = input.mouse {
                            try await viewer.write("", mouse:mouse) { [weak self] in
                                self?.pointerGeneration != generation
                            }
                        } else {
                            try await viewer.write(input.text, key:input.key)
                        }
                    } catch TerminalAttachment.Failure.host("exited") {
                        try validate(token)
                        discardInput()
                        refreshOnReveal = true
                        return false
                    } catch TerminalAttachment.Failure.host("mouseUnavailable") where input.mouse != nil {
                        try validate(token)
                        pointer = nil
                    }
                    try validate(token)
                    writing = false
                    idle = 0
                }
                return true
            }
            func betweenPages() async throws {
                let live: Bool
                do { live = try await drainInput() }
                catch { throw TerminalAttachment.Failure.incomplete }
                if !live { throw TerminalAttachment.Failure.host("expired") }
            }
            while true {
                try validate(token)
                if reviewRequested {
                    reviewRequested = false
                    try await viewer.acknowledgeIncompleteInput()
                    try validate(token)
                    uncertain = false
                }
                _ = try await drainInput()
                if acceptsInput, queued.isEmpty, let bytes = pendingPaste {
                    if !cancelRequested {
                        writing = true
                        do {
                            try await viewer.paste(bytes) { [weak self] in
                                self?.activity != token || self?.cancelRequested != false
                            }
                        } catch TerminalAttachment.Failure.host("exited") {
                            try validate(token)
                            discardInput()
                            refreshOnReveal = true
                            continue
                        }
                        try validate(token)
                        uncertain = viewer.incomplete
                        writing = false
                    }
                    pendingPaste = nil
                    idle = 0
                }
                if hidden, case .exited = state {
                    try await Task.sleep(for:.milliseconds(80))
                    continue
                }
                if hidden && queued.isEmpty && !pasting {
                    refreshOnReveal = true
                    let summary = try await viewer.call("status")
                    try validate(token)
                    observedRevision = summary["revision"]?.stringValue.flatMap(UInt64.init)
                    for _ in 0..<25 {
                        if !hidden { break }
                        try await Task.sleep(for:.milliseconds(40))
                        try validate(token)
                    }
                    continue
                }
                if refreshOnReveal { ack = nil }
                if !refreshOnReveal {
                    if search != nil { try await searchPage(viewer, token:token, betweenPages:betweenPages) }
                    else if olderRequested || newerRequested { try await loadPage(viewer, token:token, betweenPages:betweenPages) }
                }
                if case .exited = state {
                    if search != nil || olderRequested || newerRequested { await Task.yield() }
                    else { try await Task.sleep(for:.milliseconds(80)) }
                    continue
                }
                if reading == nil, ack != nil, let size = requestedSize, ContinuousClock.now >= resizeAfter,
                   let grid = screen?.grid, size != [grid.columns, grid.rows] {
                    do {
                        _ = try await viewer.call("resize", ["columns":.integer(size[0]), "rows":.integer(size[1])])
                    } catch TerminalAttachment.Failure.host("exited") {
                        try validate(token)
                        discardInput()
                        refreshOnReveal = true
                    }
                    try validate(token)
                    ack = nil
                }
                let next = try await viewer.read(after:ack, base:screen, betweenPages:betweenPages)
                try validate(token)
                if let next {
                    refreshOnReveal = false
                    if next.grid.mouse != screen?.grid.mouse || next.grid.alternate != screen?.grid.alternate {
                        cancelPointerInput()
                        pointer = nil
                    }
                    screen = next
                    observedRevision = next.revision
                    ack = next.snapshot
                    if let status = next.exitStatus {
                        discardInput()
                        state = .exited(status)
                        continue
                    }
                    state = .live
                    idle = 0
                } else {
                    idle = min(10, idle + 1)
                }
                // Back off idle sampling. Typed input wakes it without waiting
                // for the next idle poll or interleaving writes with a snapshot.
                for _ in 0..<(idle < 3 ? 3 : 20) {
                    if !queued.isEmpty || pasting || reviewRequested || search != nil || olderRequested || newerRequested { break }
                    try await Task.sleep(for:.milliseconds(12))
                    try validate(token)
                }
            }
        } catch {
            guard token == activity else { return }
            stop()
            if Task.isCancelled { return }
            switch error {
            case TerminalAttachment.Failure.host("staleHost"), TerminalAttachment.Failure.host("unknownSession"):
                state = .lost
            default: state = .unavailable
            }
        }
    }

    private func validate(_ token: UUID) throws {
        guard token == activity else { throw CancellationError() }
        try Task.checkCancellation()
    }
}

@MainActor final class TerminalViewerPool {
    @MainActor private final class Subscription {
        let generation: UUID
        let task: Task<Void, Never>
        var consumers: [UUID: AsyncStream<Void>.Continuation] = [:]
        var finished = false

        init(generation: UUID, task: Task<Void, Never>) {
            self.generation = generation
            self.task = task
            Task { [weak self] in
                await task.value
                self?.finished = true
                self?.consumers.values.forEach { $0.finish() }
            }
        }
    }

    private var active: [TerminalReference: Subscription] = [:]
    private var cached: [TerminalViewer] = []
    private var grant: (macID: String, publicKey: String, scope: String)?

    func authorize(macID: String, publicKey: String, scope: String) {
        if grant?.macID != macID || grant?.publicKey != publicKey || grant?.scope != scope {
            purge()
            grant = (macID, publicKey, scope)
        }
    }

    func viewer(for reference: TerminalReference, key: TerminalWorkspaceKey, create: Bool) -> TerminalViewer? {
        guard grant?.macID == key.macID, grant?.publicKey == key.publicKey else { return nil }
        let viewer: TerminalViewer
        if let index = cached.firstIndex(where: { $0.reference == reference }) {
            viewer = cached.remove(at:index)
        } else {
            guard create else { return nil }
            viewer = TerminalViewer(reference)
        }
        cached.append(viewer)
        return viewer
    }

    func observe(_ viewer: TerminalViewer, generation: UUID, send: @escaping TerminalSessions.Send) async {
        guard !Task.isCancelled, cached.contains(where: { $0 === viewer }) else { return }
        let ref = viewer.reference
        let subscription: Subscription
        if let existing = active[ref], existing.generation == generation, !existing.finished {
            subscription = existing
        } else {
            active[ref]?.task.cancel()
            subscription = Subscription(generation:generation, task:Task {
                guard !Task.isCancelled else { return }
                await viewer.follow(send:send)
            })
            active[ref] = subscription
        }
        let id = UUID()
        trim()
        // Each pane waits independently. Cancelling a pane must not cancel a sibling.
        let (events, continuation) = AsyncStream<Void>.makeStream()
        subscription.consumers[id] = continuation
        if !subscription.finished {
            for await _ in events {}
        }
        subscription.consumers[id] = nil
        if subscription.consumers.isEmpty, active[ref] === subscription {
            active[ref] = nil
            subscription.task.cancel()
            if Task.isCancelled { viewer.stop() }
            trim()
        }
    }

    func trim(limit: Int = 3) {
        while cached.count > limit, let i = cached.firstIndex(where: { active[$0.reference] == nil }) {
            cached.remove(at:i).stop(purge:true)
        }
    }

    func discard(_ ref: TerminalReference, for key: TerminalWorkspaceKey) {
        guard grant?.macID == key.macID, grant?.publicKey == key.publicKey else { return }
        active.removeValue(forKey:ref)?.task.cancel()
        if let index = cached.firstIndex(where: { $0.reference == ref }) {
            cached.remove(at:index).stop(purge:true)
        }
    }

    func forget(macID: String) {
        if grant?.macID == macID { purge() }
    }

    func purge() {
        for subscription in active.values { subscription.task.cancel() }
        active = [:]
        trim(limit:0)
        grant = nil
    }
}

import Foundation
import Observation

struct TerminalWorkspaceKey: Hashable, Codable {
    enum Context: Hashable, Codable {
        case thread(String)
        case draft(String)
        case manager
    }
    let macID: String
    let publicKey: String
    let context: Context
}

struct TerminalReference: Hashable, Codable {
    let host: String
    let session: String
}

// No terminal content, input, directory or session titles are persisted.
struct TerminalWorkspace: Codable {
    var permissionScope: String?
    var layout = TerminalPanelLayout()
    var links: [TerminalReference] = []
    private(set) var selectionRevision: UUID?
    var selected: TerminalReference? {
        didSet {
            selectionRevision = UUID()
            if pending != nil { selectOnCompletion = false }
        }
    }
    var pending: TerminalCreation?
    var selectOnCompletion: Bool?
}

struct TerminalCreation: Equatable, Codable {
    let host: String
    let ticket: String
}

@MainActor @Observable final class TerminalWorkspaces {
    typealias Key = TerminalWorkspaceKey
    enum Failure: Error { case unavailable, occupied }
    private(set) var entries: [Key: TerminalWorkspace] = [:]
    private(set) var readable = false
    private let file: URL
    private let writeFile: (Data, URL, Data.WritingOptions) throws -> Void
    private var cleanupFile: URL { file.appendingPathExtension("cleanup") }
    private var deferred = Set<String>()
    private var scopes: [String:String] = [:]
    private var promotions: [Key: Key] = [:]

    init(file: URL = URL.applicationSupportDirectory.appending(path: "TerminalWorkspaces.v1.json"),
         writeFile: @escaping (Data, URL, Data.WritingOptions) throws -> Void = { try $0.write(to:$1, options:$2) }) {
        self.writeFile = writeFile
        self.file = file
        try? reloadIfNeeded()
    }

    private func readCleanup() throws -> Set<String> {
        do {
            return try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf:cleanupFile))
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
    }

    func reloadIfNeeded() throws {
        guard !readable else { return }
        do {
            deferred.formUnion(try readCleanup())
            var loaded: [Key: TerminalWorkspace] = [:]
            do {
                loaded = try JSONDecoder().decode([Key: TerminalWorkspace].self, from: Data(contentsOf:file))
            } catch CocoaError.fileReadNoSuchFile {
                // First use.
            }
            var migrated = false
            for (key, workspace) in loaded {
                guard let scope = scopes[key.macID], workspace.permissionScope != scope else { continue }
                migrated = true
                if workspace.permissionScope == nil, let ticket = workspace.pending {
                    // Keep only the opaque operation until the host confirms its
                    // result. An unscoped reference alone never restores a shell.
                    var recovery = TerminalWorkspace()
                    recovery.permissionScope = scope
                    recovery.pending = ticket
                    loaded[key] = recovery
                } else {
                    loaded[key] = nil
                }
            }
            if migrated && deferred.isEmpty { try write(loaded) }
            if !deferred.isEmpty {
                loaded = loaded.filter { !deferred.contains($0.key.macID) }
                try write(loaded)
                do { try FileManager.default.removeItem(at:cleanupFile) }
                catch CocoaError.fileNoSuchFile {}
                deferred.removeAll()
            }
            entries = loaded
            readable = true
        } catch {
            throw Failure.unavailable
        }
    }

    func destination(_ key: Key) -> Key { promotions[key] ?? key }

    subscript(_ key: Key) -> TerminalWorkspace {
        entries[destination(key)] ?? TerminalWorkspace()
    }

    private func write(_ changed: [Key: TerminalWorkspace]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writeFile(JSONEncoder().encode(changed), file, [.atomic, .completeFileProtection])
    }

    private func save(_ changed: [Key: TerminalWorkspace]) throws {
        guard readable else { throw Failure.unavailable }
        try write(changed)
        entries = changed
    }

    func discard(_ reference: TerminalReference, for owner: Key) throws {
        try reloadIfNeeded()
        var changed = entries
        for key in entries.keys where key.macID == owner.macID && key.publicKey == owner.publicKey {
            changed[key]?.links.removeAll { $0 == reference }
            if changed[key]?.selected == reference { changed[key]?.selected = nil }
        }
        try save(changed)
    }

    func update(_ key: Key, _ change: (inout TerminalWorkspace) throws -> Void) throws {
        try reloadIfNeeded()
        var changed = entries
        let target = destination(key)
        try change(&changed[target, default: TerminalWorkspace()])
        if let scope = scopes[key.macID] { changed[target]?.permissionScope = scope }
        try save(changed)
    }

    func reserve(_ pending: TerminalCreation, for key: Key, selectWhenReady: Bool = true) throws {
        try update(key) { workspace in
            guard workspace.pending == nil else { throw Failure.occupied }
            workspace.selectOnCompletion = selectWhenReady
            workspace.pending = pending
        }
    }

    // A late result follows a promoted draft. It must never show a hidden
    // panel or select a session in a different workspace.
    func resolve(_ operation: TerminalCreation, in key: Key, session: String?) throws {
        try reloadIfNeeded()
        guard self[key].pending == operation else { return }
        try update(key) { workspace in
            workspace.pending = nil
            defer { workspace.selectOnCompletion = false }
            if let session {
                let reference = TerminalReference(host: operation.host, session: session)
                if !workspace.links.contains(reference) { workspace.links.append(reference) }
                if workspace.selectOnCompletion == true { workspace.selected = reference }
            }
        }
    }

    func promote(_ draft: Key, to thread: Key) throws {
        guard case .draft = draft.context, case .thread = thread.context,
              draft.macID == thread.macID, draft.publicKey == thread.publicKey,
              promotions[draft] == nil else { return }
        try reloadIfNeeded()
        var changed = entries
        if var source = changed.removeValue(forKey: draft) {
            if let existing = changed[thread] {
                guard existing.pending == nil || source.pending == nil else { throw Failure.occupied }
                if source.pending == nil {
                    source.pending = existing.pending
                    source.selectOnCompletion = existing.selectOnCompletion
                }
                for link in existing.links where !source.links.contains(link) { source.links.append(link) }
                if source.selected == nil, let selected = existing.selected { source.selected = selected }
            }
            changed[thread] = source
            try save(changed)
        }
        promotions[draft] = thread
    }

    // A new grant after an offline revoke must not inherit the old links.
    func authorize(macID: String, scope: String) throws {
        scopes[macID] = scope
        if entries.contains(where: { $0.key.macID == macID && $0.value.permissionScope != scope }) {
            entries = entries.filter { $0.key.macID != macID || $0.value.permissionScope == scope }
            promotions = promotions.filter { $0.key.macID != macID }
            readable = false
        }
        try reloadIfNeeded()
    }

    func forget(macID: String) throws {
        scopes[macID] = nil
        promotions = promotions.filter { $0.key.macID != macID }
        entries = entries.filter { $0.key.macID != macID }
        readable = false
        deferred.insert(macID)
        // A locked device may deny access to the protected workspace file.
        // Record only which Mac to purge, then apply it before the next read.
        deferred.formUnion(try readCleanup())
        try FileManager.default.createDirectory(at:file.deletingLastPathComponent(), withIntermediateDirectories:true)
        try writeFile(JSONEncoder().encode(deferred), cleanupFile, [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try reloadIfNeeded()
    }
}

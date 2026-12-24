import Foundation

struct CodexProject: Hashable, Identifiable {
    let id: String
    let name: String
    let roots: [String]
    private let isEmpty: Bool

    // A null recency means no active members. Keep every populated project
    // because each has its own independently paginated conversation history.
    static func visibleProjects(_ projects: [Self]) -> [Self] {
        struct Folder: Hashable {
            let name: String
            let roots: [String]
        }
        func folder(_ project: Self) -> Folder {
            Folder(name: project.name, roots: project.roots)
        }
        var seen = Set(projects.filter { !$0.isEmpty }.map(folder))
        return projects.filter { project in
            !project.isEmpty || project.roots.isEmpty || seen.insert(folder(project)).inserted
        }
    }

    init(_ value: JSONValue) throws {
        guard let fields = value.objectValue, let id = fields["id"]?.stringValue,
              let name = fields["name"]?.stringValue, let paths = fields["roots"]?.arrayValue else {
            throw CodexServiceError.invalidResponse("Invalid Codex project")
        }
        isEmpty = fields["recencyAt"] == .null
        self.id = id
        self.name = name
        roots = try paths.map {
            guard let path = CodexThread.normalizedFilesystemProjectPath($0.objectValue?["path"]?.stringValue) else {
                throw CodexServiceError.invalidResponse("Invalid project folder")
            }
            return path
        }
    }
}

extension CodexService {
    var projects: [CodexProject] {
        projectCatalogMac == currentMacScopedPersistenceDeviceId ? projectCatalog : []
    }

    // Without this local record, legacy cwd grouping recreates deleted projects.
    var removedProjectRoots: Set<String> {
        get {
            let key = macScopedDefaultsKey("removedProjectRoots")
            return removedRootsByMacKey[key] ?? Set(defaults.stringArray(forKey: key) ?? [])
        }
        set {
            let key = macScopedDefaultsKey("removedProjectRoots")
            defaults.set(newValue.sorted(), forKey: key)
            removedRootsByMacKey[key] = newValue
        }
    }

    // Older servers can still provide a folder sidebar from thread/list alone.
    func refreshProjects() async {
        guard isConnected else { return }
        let mac = currentMacScopedPersistenceDeviceId
        projectRequestGeneration += 1
        let generation = projectRequestGeneration
        var result: [CodexProject] = []
        var cursor: JSONValue = .null
        var seen = Set<String>()
        do {
            repeat {
                let response = try await sendRequest(method: "project/list", params: .object(["cursor": cursor]))
                guard generation == projectRequestGeneration, mac == currentMacScopedPersistenceDeviceId,
                      isConnected, let fields = response.result?.objectValue,
                      let rows = fields["data"]?.arrayValue else { return }
                result += try rows.map(CodexProject.init)
                cursor = fields["nextCursor"] ?? .null
                if let token = cursor.stringValue, seen.insert(token).inserted { continue }
                break
            } while true
            let removed = removedProjectRoots
            let remaining = removed.subtracting(result.flatMap(\.roots))
            if remaining != removed { removedProjectRoots = remaining }
            projectCatalogMac = mac
            projectCatalog = CodexProject.visibleProjects(result)
        } catch {
            debugRuntimeLog("Project list unavailable")
        }
    }

    func registerProject(at path: String) async throws {
        try await createProjectIfNeeded(at: path)
        await refreshProjects()
    }

    private func createProjectIfNeeded(at path: String) async throws {
        guard !projects.contains(where: { $0.roots.contains(path) }) else { return }
        do {
            _ = try await sendRequest(method: "project/create", params: .object([
                "name": .string(URL(fileURLWithPath: path).lastPathComponent),
                "roots": .array([.object(["path": .string(path)])]),
                "idempotencyKey": .string(UUID().uuidString)
            ]))
        } catch CodexServiceError.rpcError(let error) where error.code == -32601 {
            // The caller can still open a folder chat with a pre-registry server.
        }
    }

    func renameProject(_ project: CodexProject, to name: String) async throws {
        try await changeProject("project/update", ["projectId": .string(project.id), "name": .string(name)])
    }

    func removeProject(_ project: CodexProject) async throws {
        let mac = currentMacScopedPersistenceDeviceId
        _ = try await sendRequest(method: "project/delete", params: .object(["projectId": .string(project.id)]))
        guard mac == currentMacScopedPersistenceDeviceId else { throw CancellationError() }
        let otherRoots = projects.filter { $0.id != project.id }.flatMap(\.roots)
        removedProjectRoots.formUnion(Set(project.roots).subtracting(otherRoots))
        projectCatalog.removeAll { $0.id == project.id }
        await refreshProjects()
    }

    func moveProject(_ project: CodexProject, before next: CodexProject?) async throws {
        try await changeProject("project/move", [
            "projectId": .string(project.id), "beforeProjectId": next.map { .string($0.id) } ?? .null
        ])
    }

    private func changeProject(_ method: String, _ params: RPCObject) async throws {
        let mac = currentMacScopedPersistenceDeviceId
        _ = try await sendRequest(method: method, params: .object(params))
        guard mac == currentMacScopedPersistenceDeviceId else { throw CancellationError() }
        await refreshProjects()
    }
}

// Keep local snapshots and pre-migration history usable while Codex refreshes.
// A verified Mac route takes precedence over a stale phone cache.
extension CodexService {
    var folderRoutes: [String: [String]] {
        let key = macScopedDefaultsKey("folderRoutes")
        if let cached = folderRouteCache[key] { return cached }
        let routes = defaults.dictionary(forKey: key) as? [String: [String]] ?? [:]
        folderRouteCache[key] = routes
        return routes
    }

    func relocationHistoryPaths(_ paths: [String]) -> [String] {
        var all = Set(paths)
        for route in folderRoutes.values where paths.contains(route.last ?? "") {
            all.formUnion(route)
        }
        return all.count == paths.count ? paths : all.sorted()
    }

    func relocatedThread(_ row: CodexThread) -> CodexThread {
        guard row.runtimeProvider == .codex, let path = row.normalizedProjectPath,
              row.metadata?["outpostRelocatedTo"]?.stringValue != path,
              let route = folderRoutes[row.id], route.contains(path),
              let destination = route.last, destination != path else { return row }
        var copy = row
        copy.cwd = destination
        copy.metadata?.removeValue(forKey: "outpostRelocatedTo")
        return copy
    }

    func relocatedDirectory(_ id: String) -> String? {
        // A resume can arrive before the thread list is restored after launch.
        guard let destination = folderRoutes[id]?.last else { return nil }
        if let row = thread(for: id), relocatedThread(row).normalizedProjectPath != destination {
            return nil
        }
        return destination
    }

    func relocateFolder(from source: String, to destination: String, project: CodexProject?) async throws {
        guard isConnected, let mac = currentMacScopedPersistenceDeviceId,
              source != destination, destination.hasPrefix("/"), destination != "/",
              project == nil || project?.roots == [source] else {
            throw CodexServiceError.invalidInput("Choose a different project folder on the connected Mac.")
        }
        func checkConnection() throws {
            guard isConnected, currentMacScopedPersistenceDeviceId == mac else {
                throw CodexServiceError.invalidInput("Reconnect to the original Mac and try again.")
            }
        }
        let listing = try await listProjectDirectory(path: destination)
        try checkConnection()
        guard listing.path == destination else {
            throw CodexServiceError.invalidInput("Choose the actual folder rather than a symbolic link.")
        }
        let rows = try await folderRelocationRows(paths: relocationHistoryPaths([source]))
        try checkConnection()
        // Take one snapshot before making a registry change. A chat opened later
        // in a replacement folder at the old path must never inherit this move.
        let candidates = (rows + threads).filter {
            $0.runtimeProvider == .codex && $0.normalizedProjectPath == source
                && !$0.isManagedWorktreeProject
                && ($0.metadata?["codexProjectId"]?.stringValue == nil
                    || $0.metadata?["codexProjectId"]?.stringValue == project?.id)
        }
        var ids = Set(candidates.map(\.id))
        guard !ids.contains(where: { threadHasActiveOrRunningTurn($0) || threadResumeTaskByThreadID[$0] != nil }) else {
            throw CodexServiceError.invalidInput("Wait for chats in this folder to finish running or reconnecting, then try again.")
        }
        let routeKey = macScopedDefaultsKey("folderRoutes")
        let previousRoutes = folderRoutes
        var params: RPCObject = [
            "source": .string(source), "destination": .string(destination),
            "threadIds": .array(ids.sorted().map(JSONValue.string))
        ]
        if let project {
            guard projects.contains(project), !projects.contains(where: { $0.roots.contains(destination) }) else {
                throw CodexServiceError.invalidInput("The project changed or the destination is already registered.")
            }
            params["projectId"] = .string(project.id)
        } else if ids.isEmpty {
            throw CodexServiceError.invalidInput("No matching Codex chats found.")
        }
        let response: RPCMessage
        do {
            response = try await sendRequest(
                method: "outpost/relocateFolder", params: .object(params),
                timeoutNanoseconds: 600_000_000_000,
                timeoutMessage: "Relocation has not been confirmed. Refresh the folder before retrying."
            )
        } catch CodexServiceError.rpcError(let error) where error.code == -32601 {
            throw CodexServiceError.invalidInput("Update the Outpost Mac companion to relocate folders.")
        }
        guard let result = response.result?.objectValue, result["verified"]?.boolValue == true,
              result["destination"]?.stringValue == destination,
              let confirmed = result["threadIds"]?.arrayValue,
              ids.isSubset(of: Set(confirmed.compactMap(\.stringValue))) else {
            throw CodexServiceError.invalidResponse("The Mac did not verify all relocated chats.")
        }
        // A retried job can include previously verified chats no longer listed at the source.
        ids.formUnion(confirmed.compactMap(\.stringValue))
        // Persist against the original Mac as soon as it acknowledges the change,
        // even if the phone switched Macs while awaiting the response.
        var routes = folderRouteCache[routeKey] ?? previousRoutes
        for id in ids {
            routes[id] = (routes[id] ?? [source]).filter { $0 != destination } + [destination]
        }
        defaults.set(routes, forKey: routeKey)
        folderRouteCache[routeKey] = routes
        guard currentMacScopedPersistenceDeviceId == mac else { return }
        for id in ids {
            clearAuthoritativeProjectPathTransition(threadId: id)
            resumedThreadIDs.remove(id)
        }
        removedProjectRoots.remove(destination)
        threads = threads.map { row in
            guard ids.contains(row.id), row.normalizedProjectPath == source else { return row }
            var moved = row
            moved.metadata?.removeValue(forKey: "outpostRelocatedTo")
            return relocatedThread(moved)
        }
        await refreshProjects()
    }
}

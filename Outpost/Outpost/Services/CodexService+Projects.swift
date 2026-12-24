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
        guard !projects.contains(where: { $0.roots.contains(path) }) else { return }
        do {
            try await changeProject("project/create", [
                "name": .string(URL(fileURLWithPath: path).lastPathComponent),
                "roots": .array([.object(["path": .string(path)])]),
                "idempotencyKey": .string(UUID().uuidString)
            ])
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

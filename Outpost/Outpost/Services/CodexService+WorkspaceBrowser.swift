import Foundation

struct WorkspaceDirectory: Decodable {
    struct Entry: Decodable, Identifiable {
        enum Kind: String, Decodable { case file, directory, unavailable }
        let name: String
        let path: String
        let kind: Kind
        let size: Int?
        var isSymlink: Bool? = nil
        var id: Data { Data(name.utf8) }
    }

    let root: String
    let path: String
    var entries: [Entry]
    var hasMore: Bool
}

extension CodexService {
    // Fuzzy search only returns names. Enrich in batches without blocking results on older bridges.
    func browserSearchLinks(root: String, paths: [String]) async throws -> [String: Bool] {
        var links = [String: Bool]()
        for start in stride(from: 0, to: paths.count, by: 100) {
            try Task.checkCancellation()
            let batch = paths[start...].prefix(100).map(JSONValue.string)
            let response = try await sendRequest(method: "workspace/browser/searchLinks", params: .object([
                "cwd": .string(root), "paths": .array(batch)
            ]))
            for value in response.result?.arrayValue ?? [] {
                if let item = value.objectValue, let path = item["path"]?.stringValue {
                    links[path] = item["available"]?.boolValue == true
                }
            }
        }
        return links
    }

    func workspaceDirectory(cwd: String, path: String? = nil, hidden: Bool, offset: Int = 0) async throws -> WorkspaceDirectory {
        var params: RPCObject = ["cwd": .string(cwd), "includeHidden": .bool(hidden), "offset": .integer(offset)]
        if let path { params["path"] = .string(path) }
        do {
            let response = try await sendRequest(method: "workspace/listDirectory", params: .object(params))
            return try JSONDecoder().decode(WorkspaceDirectory.self, from: JSONEncoder().encode(response.result))
        } catch CodexServiceError.rpcError(let error) where error.code == -32601 ||
            error.data?.objectValue?["errorCode"]?.stringValue == "unknown_method" {
            throw CodexServiceError.invalidResponse("Update the Mac companion to browse files.")
        }
    }
}

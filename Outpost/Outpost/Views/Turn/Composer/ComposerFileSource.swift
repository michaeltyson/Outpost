import Foundation
import UniformTypeIdentifiers

enum ComposerFileSource {
    case url(URL)
    case provider(NSItemProvider, String)

    static func isDocumentType(_ identifier: String) -> Bool {
        guard let type = UTType(identifier) else { return false }
        return type == .fileURL || (type.conforms(to: .data) && !type.conforms(to: .text) && !type.isDynamic)
    }

    init?(pasted provider: NSItemProvider) {
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        let hasFileURL = types.contains(.fileURL)
        guard hasFileURL || !types.contains(where: {
            $0.conforms(to: .image) || $0.conforms(to: .url)
                || ($0.conforms(to: .text) && provider.suggestedName == nil)
        }) else {
            return nil
        }
        // Prefer the actual document over a file URL or a rendered preview.
        if let type = types.first(where: {
            $0.conforms(to: .data) && !$0.conforms(to: .url)
                && (hasFileURL || Self.isDocumentType($0.identifier) || provider.suggestedName != nil)
        }) {
            self = .provider(provider, type.identifier)
        } else if hasFileURL {
            self = .provider(provider, UTType.fileURL.identifier)
        } else {
            return nil
        }
    }

    func read() async throws -> (String, Data) {
        switch self {
        case .url(let url):
            return try await Task.detached { try Self.encode(url) }.value
        case .provider(let provider, let type):
            let name = provider.suggestedName
            return try await withCheckedThrowingContinuation { continuation in
                if type == UTType.fileURL.identifier {
                    provider.loadDataRepresentation(forTypeIdentifier: type) { data, error in
                        continuation.resume(with: Result {
                            guard let data, let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL else {
                                throw error ?? CocoaError(.fileReadUnknown)
                            }
                            return try Self.encode(url)
                        })
                    }
                } else {
                    provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                        // The provider deletes this URL when the callback returns.
                        continuation.resume(with: Result {
                            guard let url else { throw error ?? CocoaError(.fileReadUnknown) }
                            return try Self.encode(url, name: name)
                        })
                    }
                }
            }
        }
    }

    private nonisolated static func encode(_ url: URL, name: String? = nil) throws -> (String, Data) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let limit = 100 * 1024 * 1024
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else {
            throw NSError(domain: "ComposerFile", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Choose a file no larger than 100 MB."
            ])
        }
        var filename = name ?? url.lastPathComponent
        if (filename as NSString).pathExtension.isEmpty && !url.pathExtension.isEmpty {
            filename += "." + url.pathExtension
        }
        return (filename, data)
    }
}

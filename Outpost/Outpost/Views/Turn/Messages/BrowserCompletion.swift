import Foundation

/// A standalone Codex browser activity marker. Never interpret directives embedded in prose or code.
enum BrowserCompletion: Equatable {
    case pending
    case finished(String)

    static func parse(_ text: String, streaming: Bool) -> Self? {
        guard text.utf8.first == 58 || text.first?.isWhitespace == true else { return nil }
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "::browser-complete{title="
        guard line.hasPrefix(prefix) else {
            return streaming && line.hasPrefix("::") && prefix.hasPrefix(line) ? .pending : nil
        }
        guard line.hasSuffix("}") else { return streaming ? .pending : nil }
        let value = line.dropFirst(prefix.count).dropLast()
        guard let title = try? JSONDecoder().decode(String.self, from: Data(value.utf8)),
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return .finished(title)
    }
}

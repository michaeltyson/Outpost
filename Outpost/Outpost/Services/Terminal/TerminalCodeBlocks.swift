import Foundation

// The renderer's copy action only exports to the system clipboard. Use
// presentation intents from the same parsed document for a local transfer.
enum TerminalCodeBlocks {
    static func removingFenceBreak(_ code: String) -> String {
        guard code.last == "\n" || code.last == "\r\n" || code.last == "\r" else { return code }
        return String(code.dropLast())
    }

    static func matching(_ document: AttributedString, language: String?) -> [String] {
        var blocks: [String] = []
        for (intent, range) in document.runs[\.presentationIntent] {
            guard let intent, let component = intent.components.first,
                  case .codeBlock(let hint) = component.kind, hint == language else { continue }
            // Mirror StructuredText.CodeBlock: the final newline separates
            // the closing fence. Preserve every intentional blank line.
            blocks.append(removingFenceBreak(String(document[range].characters)))
        }
        return blocks
    }
}

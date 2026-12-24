import SwiftUI
import UIKit

@MainActor final class TerminalComposerTarget {
    weak var editor: UITextView?

    struct Destination {
        let editor: ObjectIdentifier
        let range: NSRange
        let draft: NSAttributedString
    }

    func destination() -> Destination? {
        guard let editor, editor.markedTextRange == nil else { return nil }
        return Destination(editor:ObjectIdentifier(editor), range:editor.selectedRange,
                           draft:NSAttributedString(attributedString:editor.attributedText))
    }

    func insert(_ output: String, at target: Destination) -> Bool {
        guard let editor, editor.window != nil, editor.isEditable, editor.markedTextRange == nil,
              ObjectIdentifier(editor) == target.editor, editor.selectedRange == target.range,
              editor.attributedText.isEqual(to:target.draft),
              let range = editor.selectedTextRange, !output.isEmpty else { return false }
        let hasPrefix = editor.offset(from:editor.beginningOfDocument, to:range.start) > 0
        let hasSuffix = editor.offset(from:range.end, to:editor.endOfDocument) > 0
        editor.insertText(TerminalReadingSnapshot.fenced(output, prefix:hasPrefix, suffix:hasSuffix))
        return true
    }
}

extension EnvironmentValues {
    @Entry var terminalComposer: TerminalComposerTarget? = nil
}

extension EnvironmentValues {
    @Entry var insertIntoTerminal: (@MainActor (String) -> Void)? = nil
}

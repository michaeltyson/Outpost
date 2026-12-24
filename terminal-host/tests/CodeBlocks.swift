import Foundation

@main struct CodeBlockTests {
    static func main() throws {
        for separator in ["\n", "\r\n", "\r"] {
            let command = "echo hello  "
            precondition(TerminalCodeBlocks.removingFenceBreak(command) == command)
            precondition(TerminalCodeBlocks.removingFenceBreak(command + separator) == command)
            precondition(TerminalCodeBlocks.removingFenceBreak(command + separator + separator) == command + separator)
        }
        let rendered = try AttributedString(markdown:"```sh\necho a\n```\n\n```sh\necho b\n\n```")
        precondition(TerminalCodeBlocks.matching(rendered, language:"sh") == ["echo a", "echo b\n"])
        print("Code insertion preserves intentional whitespace and excludes fence breaks")
    }
}

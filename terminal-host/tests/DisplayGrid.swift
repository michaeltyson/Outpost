import Foundation

@main struct GridCheck {
    static func main() throws {
        func run(_ text: String, width: Int = 0, span: Int = 1, flags: Int = 1) -> JSONValue {
            .array([.integer(width), .string(text), .integer(flags), .integer(0), .integer(-2), .null, .null, .integer(span)])
        }
        var page: [String:JSONValue] = [
            "geometry":.array([.integer(4),.integer(2)]), "offset":.integer(0), "next":.integer(4),
            "alternate":.bool(false), "wrapped":.array([.integer(0)]),
            "foreground":.null, "background":.null, "palette":.array((0..<256).map(JSONValue.integer)),
            "cursor":.array([.integer(3), .integer(1), .bool(true), .integer(0), .null]),
            "cells":.array([run("a ", span:2), run("界", width:1), run("", width:2)])
        ]
        var legacy = page
        for value in [0, 1] {
            legacy["alternate"] = .integer(value)
            let decoded = try TerminalDisplayGrid(first:legacy)
            precondition(decoded.alternate == (value == 1))
        }
        for invalid in [JSONValue.integer(2), .integer(-1), .string("1"), .null] {
            legacy["alternate"] = invalid
            do { _ = try TerminalDisplayGrid(first:legacy); fatalError() } catch TerminalDisplayGrid.Invalid.page {}
        }
        var grid = try TerminalDisplayGrid(first:page)
        precondition(grid.next == 4 && grid.wrapped.contains(0))
        precondition(grid.cells[1].text == " " && grid.cells[2].text == "界")
        let bad: [[String:JSONValue]] = [
            ["offset":.integer(4), "cells":.array([run("", span:4)]), "next":.integer(8)],
            ["offset":.integer(4), "cells":.array([run(String(repeating:"x", count:1025)), run("", span:3)])]
        ]
        for invalid in bad {
            do { try grid.append(invalid); fatalError() } catch TerminalDisplayGrid.Invalid.page {}
            precondition(grid.next == 4 && grid.cells.count == 4)
        }
        try grid.append(["offset":.integer(4), "cells":.array([run("e\u{301}"),run("", span:3)])])
        precondition(grid.next == nil && grid.cells.count == 8 && grid.cells[7].text.isEmpty)
        precondition(grid.cells[4].text.unicodeScalars.count == 2)
        precondition(grid.readingText(continues:false) == "a 界e\u{301}")
        page["cells"] = .array([run("x",flags:32), run("界",width:1,flags:32), run("",width:2), run("a")])
        var concealed = try TerminalDisplayGrid(first:page)
        try concealed.append(["offset":.integer(4), "cells":.array([run("hide",span:4,flags:32)])])
        precondition(concealed.readingText(continues:false) == "   a")
        page["cells"] = .array([run("abc",span:3),run("x",flags:32)])
        var wrap = try TerminalDisplayGrid(first:page)
        try wrap.append(["offset":.integer(4), "cells":.array([run("word",span:4)])])
        precondition(wrap.readingText(continues:false) == "abc word")
        var patch = page
        patch["next"] = nil
        patch["offset"] = .integer(3)
        patch["end"] = .integer(4)
        patch["cells"] = .array([run("!")])
        let changed = try TerminalDisplayGrid(first:patch, base:wrap)
        precondition(changed.readingText(continues:false) == "abc!word")
        precondition(wrap.readingText(continues:false) == "abc word")
        patch["end"] = .integer(5)
        do { _ = try TerminalDisplayGrid(first:patch, base:wrap); fatalError() } catch TerminalDisplayGrid.Invalid.page {}
        for invalid in [run("界", span:3), run("x", span:4), run("", span:Int.max)] {
            page["cells"] = .array([invalid])
            do {
                _ = try TerminalDisplayGrid(first:page)
                fatalError()
            } catch TerminalDisplayGrid.Invalid.page {}
        }
        print("Grid assembly, Unicode, padding, wrap metadata and invalid run rejection passed")
    }
}

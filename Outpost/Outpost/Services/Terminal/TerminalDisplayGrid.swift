import Foundation

// Running v1 hosts can outlive an app update. Objective-C boxed some
// comparison results as integers on the screen and history paths.
extension JSONValue {
    var terminalScreenFlag: Bool? {
        switch self {
        case .bool(let value): return value
        case .integer(0): return false
        case .integer(1): return true
        default: return nil
        }
    }
}

// Each host cell owns its exact cluster. Spacer cells are columns, never
// additional copies of a wide grapheme. Padding is distinct from typed spaces.
struct TerminalDisplayGrid {
    struct Cell {
        let width: Int
        let text: String
        let flags: Int
        let underline: Int
        let foreground: Int?
        let background: Int?
        let underlineColor: Int?
    }

    enum Invalid: Error { case page }
    let columns: Int
    let rows: Int
    let mouse: Bool
    let alternate: Bool
    let cursorColumn: Int
    let cursorRow: Int
    let cursorVisible: Bool
    let cursorStyle: Int
    let cursorColor: Int?
    let foreground: Int?
    let background: Int?
    let palette: [Int]
    let wrapped: Set<Int>
    private(set) var cells: [Cell] = []
    private var scalarCount = 0
    private(set) var next: Int?

    private static func color(_ value: JSONValue?) throws -> Int? {
        if value == .null { return nil }
        guard let color = value?.intValue, (-256...0xffffff).contains(color) else { throw Invalid.page }
        return color
    }

    init(first page: [String:JSONValue], base: Self? = nil) throws {
        guard let size = page["geometry"]?.arrayValue, size.count == 2,
              let columns = size[0].intValue, (1...512).contains(columns),
              let rows = size[1].intValue, (1...512).contains(rows), columns * rows <= 65536,
              let alternate = page["alternate"]?.terminalScreenFlag,
              let cursor = page["cursor"]?.arrayValue, cursor.count == 5,
              let x = cursor[0].intValue, (0..<columns).contains(x),
              let y = cursor[1].intValue, (0..<rows).contains(y),
              let visible = cursor[2].boolValue, let style = cursor[3].intValue,
              let colors = page["palette"]?.arrayValue, colors.count == 256,
              let wraps = page["wrapped"]?.arrayValue, wraps.count <= rows else { throw Invalid.page }
        self.columns = columns
        self.rows = rows
        mouse = page["mouse"]?.boolValue ?? false
        self.alternate = alternate
        cursorColumn = x
        cursorRow = y
        cursorVisible = visible
        cursorStyle = style
        cursorColor = try Self.color(cursor[4])
        foreground = try Self.color(page["foreground"])
        background = try Self.color(page["background"])
        palette = try colors.map {
            guard let code = $0.intValue, (0...0xffffff).contains(code) else { throw Invalid.page }
            return code
        }
        wrapped = try Set(wraps.map {
            guard let index = $0.intValue, (0..<rows).contains(index) else { throw Invalid.page }
            return index
        })
        cells.reserveCapacity(columns * rows)
        if let base {
            guard base.next == nil, base.columns == columns, base.rows == rows, base.alternate == alternate,
                  let start = page["offset"]?.intValue, start >= 0,
                  let end = page["end"]?.intValue, end > start, end <= base.cells.count,
                  page["next"] == nil else { throw Invalid.page }
            cells.append(contentsOf:base.cells.prefix(start))
            scalarCount = base.scalarCount - base.cells[start..<end].reduce(0) { $0 + $1.text.unicodeScalars.count }
            var replacement = page
            if end < base.cells.count { replacement["next"] = .integer(end) }
            try append(replacement)
            guard cells.count == end else { throw Invalid.page }
            cells.append(contentsOf:base.cells.dropFirst(end))
            next = nil
        } else {
            guard page["end"] == nil else { throw Invalid.page }
            try append(page)
        }
    }

    mutating func append(_ page: [String:JSONValue]) throws {
        guard page["offset"]?.intValue == cells.count,
              let runs = page["cells"]?.arrayValue, (1...128).contains(runs.count) else { throw Invalid.page }
        let limit = min(columns * rows - cells.count, 4096)
        var staged: [Cell] = []
        var scalars = 0
        for run in runs {
            guard let fields = run.arrayValue, fields.count == 8,
                  let width = fields[0].intValue, (0...3).contains(width),
                  let text = fields[1].stringValue,
                  let flags = fields[2].intValue, (0...255).contains(flags),
                  let underline = fields[3].intValue,
                  let span = fields[7].intValue, span > 0, span <= limit - staged.count,
                  span == 1 || (width == 0 && (text.isEmpty ||
                    (text.utf8.count == span && text.utf8.allSatisfy { (32...126).contains($0) })))
            else { throw Invalid.page }
            scalars += text.unicodeScalars.count
            guard scalars <= 1024, scalarCount + scalars <= 262144 else { throw Invalid.page }
            let fg = try Self.color(fields[4])
            let bg = try Self.color(fields[5])
            let line = try Self.color(fields[6])
            var bytes = text.utf8.makeIterator()
            for _ in 0..<span {
                let cluster = span == 1 || text.isEmpty ? text : String(UnicodeScalar(bytes.next()!))
                staged.append(Cell(width:width, text:cluster, flags:flags, underline:underline,
                                  foreground:fg, background:bg, underlineColor:line))
            }
        }
        let end = cells.count + staged.count
        if end < columns * rows {
            guard page["next"]?.intValue == end else { throw Invalid.page }
        } else if page["next"] != nil { throw Invalid.page }
        cells.append(contentsOf:staged)
        scalarCount += scalars
        next = page["next"]?.intValue
    }
}

extension TerminalDisplayGrid {
    // Collapse only erased trailing columns. An explicit U+0020 is content,
    // and an unprinted column before visible text still occupies one space.
    func readingText(continues: Bool) -> String {
        var text = ""
        for row in 0..<rows {
            var gap = 0
            for cell in cells[(row * columns)..<((row + 1) * columns)] where cell.width < 2 {
                if cell.text.isEmpty || cell.flags & 32 != 0 { gap += cell.width == 1 ? 2 : 1; continue }
                if gap > 0 {
                    text += String(repeating:" ", count:gap)
                    gap = 0
                }
                text += cell.text
            }
            if continues || row + 1 < rows {
                text += wrapped.contains(row) ? String(repeating:" ", count:gap) : "\n"
            }
        }
        return text
    }
}

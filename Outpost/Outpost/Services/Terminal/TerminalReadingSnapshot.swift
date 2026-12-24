// Immutable text projection of a terminal revision. The renderer removes padding
// and continuation cells, but preserves explicit spaces and grapheme boundaries.
struct TerminalReadingSnapshot: Sendable {
    struct Row: Sendable {
        let line: UInt64
        let start: Int
        let text: String
        let wraps: Bool
    }

    struct Anchor: Comparable, Sendable {
        let revision: UInt64
        let line: UInt64
        let offset: Int

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.revision, lhs.line, lhs.offset) < (rhs.revision, rhs.line, rhs.offset)
        }
    }

    enum SelectionError: Error {
        case unavailable, tooLarge
    }

    let revision: UInt64
    let rows: [Row]

    // Endpoints are insertion points, so a selection ending at the beginning
    // of the next logical line includes the preceding hard newline.
    func copy(from anchor: Anchor, to focus: Anchor, byteLimit: Int) throws -> String {
        guard anchor.revision == revision, focus.revision == revision else { throw SelectionError.unavailable }
        let lower = min(anchor, focus)
        let upper = max(anchor, focus)
        guard byteLimit >= 0, lower.offset >= 0, upper.offset >= 0 else {
            throw SelectionError.unavailable
        }

        var result = ""
        var remaining = byteLimit
        var next = lower
        var started = false
        for row in rows {
            guard row.start >= 0, row.start <= Int.max - row.text.count else {
                throw SelectionError.unavailable
            }
            let end = row.start + row.text.count
            if !started {
                guard row.line == lower.line, (row.start...end).contains(lower.offset) else { continue }
                started = true
            } else if next.line != row.line || next.offset != row.start {
                throw SelectionError.unavailable
            }
            let stop = row.line == upper.line ? min(upper.offset, end) : end
            guard stop >= next.offset else { throw SelectionError.unavailable }
            let piece = row.text.dropFirst(next.offset - row.start).prefix(stop - next.offset)
            guard piece.utf8.count <= remaining else { throw SelectionError.tooLarge }
            remaining -= piece.utf8.count
            result.append(contentsOf: piece)
            if row.line == upper.line && stop == upper.offset { return result }
            if row.wraps {
                next = Anchor(revision: revision, line: row.line, offset: end)
            } else {
                guard row.line < UInt64.max else { throw SelectionError.unavailable }
                guard remaining > 0 else { throw SelectionError.tooLarge }
                remaining -= 1
                result.append("\n")
                next = Anchor(revision: revision, line: row.line + 1, offset: 0)
            }
        }
        throw SelectionError.unavailable
    }
}

extension TerminalReadingSnapshot {
    static func fenced(_ text: String, prefix: Bool, suffix: Bool) -> String {
        var longest = 2
        var run = 0
        for byte in text.utf8 {
            run = byte == 96 ? run + 1 : 0
            longest = max(longest, run)
        }
        let fence = String(repeating:"`", count:longest + 1)
        let closing = text.utf8.last == 10 ? fence : "\n" + fence
        return (prefix ? "\n" : "") + fence + "\n" + text + closing + (suffix ? "\n" : "")
    }
}

@main
enum ReadingSnapshotChecks {
    typealias Snapshot = TerminalReadingSnapshot

    static func main() throws {
        let ticks = String(repeating:Unicode.Scalar(96).description, count:4)
        let fence = ticks + Unicode.Scalar(96).description
        precondition(Snapshot.fenced(ticks, prefix:true, suffix:true) == "\n" + fence + "\n" + ticks + "\n" + fence + "\n")
        let lines = (0..<500).map { "  line \($0) 界👩🏽‍💻e\u{301} " }
        var rows = lines.enumerated().flatMap { index, line in
            [Snapshot.Row(line: UInt64(index), start: 0, text: String(line.prefix(5)), wraps: true),
             Snapshot.Row(line: UInt64(index), start: 5, text: String(line.dropFirst(5)), wraps: false)]
        }
        let frozen = Snapshot(revision: 1, rows: rows)
        let first = Snapshot.Anchor(revision: 1, line: 0, offset: 2)
        let last = Snapshot.Anchor(revision: 1, line: 499, offset: lines[499].count)
        let expected = String(lines.joined(separator: "\n").dropFirst(2))
        rows.remove(at: 501)
        let incomplete = Snapshot(revision: 1, rows: rows)
        let changed = Snapshot.Anchor(revision: 2, line: 0, offset: 3)
        do {
            _ = try frozen.copy(from: first, to: changed, byteLimit: 32)
            fatalError("Accepted a handle from another revision")
        } catch Snapshot.SelectionError.unavailable {}
        let text = try frozen.copy(from: last, to: first, byteLimit: expected.utf8.count)
        precondition(text.utf8.elementsEqual(expected.utf8))
        do {
            _ = try incomplete.copy(from: first, to: last, byteLimit: Int.max)
            fatalError("Missing page silently shortened the selection")
        } catch Snapshot.SelectionError.unavailable {}
        do {
            _ = try frozen.copy(from: first, to: last, byteLimit: expected.utf8.count - 1)
            fatalError("Ignored clipboard byte limit")
        } catch Snapshot.SelectionError.tooLarge {}
        print("1,000-row reverse selection, Unicode, missing page and copy limit passed")
    }
}

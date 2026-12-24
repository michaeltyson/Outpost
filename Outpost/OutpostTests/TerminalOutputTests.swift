import XCTest
@testable import Outpost

@MainActor
final class TerminalOutputTests: XCTestCase {
    func testHistoryRolloverDeliversOnlyNewBytesAndClearResetsReplay() {
        let output = OutpostTerminalOutput()
        var snapshot = OutpostTerminalSnapshot.idleSnapshot(terminalId: "term-1")
        let full = Data(repeating: 65, count: 200_000)
        snapshot.appendOutput(full)
        output.append(full, history: snapshot.bufferData)

        var received = Data()
        var clears = 0
        let subscription = output.observe { change in
            switch change {
            case .append(let bytes): received.append(bytes)
            case .clear: clears += 1
            }
        }
        defer { subscription.cancel() }

        let echo = Data("x".utf8)
        snapshot.appendOutput(echo)
        output.append(echo, history: snapshot.bufferData)
        XCTAssertEqual(received, echo)
        XCTAssertEqual(output.history.count, full.count)
        XCTAssertEqual(output.history.last, echo.last)
        XCTAssertEqual(clears, 0)

        output.clear()
        XCTAssertTrue(output.history.isEmpty)
        XCTAssertEqual(clears, 1)
    }
}

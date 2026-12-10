import XCTest
@testable import SwiftOpenWorkEngine

final class ShellOutputStateTests: XCTestCase {
    func testShortOutputIsUntouched() {
        let state = ShellOutputState(maxBytes: 100)
        state.append(Data("hello ".utf8))
        state.append(Data("world".utf8))
        XCTAssertEqual(state.finalize().output, "hello world")
    }

    func testLongOutputKeepsStartAndEnd() {
        let state = ShellOutputState(maxBytes: 1_000)
        state.append(Data("FIRST\n".utf8))
        for _ in 0..<500 { state.append(Data("padding padding\n".utf8)) }
        state.append(Data("LAST-ERROR".utf8))
        let output = state.finalize().output
        XCTAssertTrue(output.hasPrefix("FIRST\n"))
        XCTAssertTrue(output.hasSuffix("LAST-ERROR"))
        XCTAssertTrue(output.contains("output truncated"))
        XCTAssertLessThan(output.utf8.count, 1_100)
    }

    func testACutThroughAMultiByteCharacterDoesNotEmptyTheOutput() {
        let state = ShellOutputState(maxBytes: 101)
        state.append(Data(String(repeating: "é", count: 200).utf8))
        XCTAssertTrue(state.finalize().output.contains("éé"))
    }
}

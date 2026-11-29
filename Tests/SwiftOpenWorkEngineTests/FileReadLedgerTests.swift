import XCTest
@testable import SwiftOpenWorkEngine
@testable import SwiftOpenWorkCore

final class FileReadLedgerTests: XCTestCase {
    private var dir: String!

    override func setUpWithError() throws {
        dir = NSTemporaryDirectory() + "ledger-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: dir)
    }

    private func make(_ name: String, _ text: String) throws -> String {
        let path = (dir as NSString).appendingPathComponent(name)
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        return path
    }

    func testAFileNeverReadIsRefused() throws {
        let path = try make("a.txt", "one")
        XCTAssertEqual(FileReadLedger.shared.problem(sessionId: "s1", path: path), .neverRead)
    }

    func testReadingItLetsTheEditThrough() throws {
        let path = try make("a.txt", "one")
        FileReadLedger.shared.note(sessionId: "s2", path: path)
        XCTAssertNil(FileReadLedger.shared.problem(sessionId: "s2", path: path))
    }

    func testAnotherSessionStillHasToRead() throws {
        let path = try make("a.txt", "one")
        FileReadLedger.shared.note(sessionId: "s3", path: path)
        XCTAssertEqual(FileReadLedger.shared.problem(sessionId: "s4", path: path), .neverRead)
    }

    func testAChangeAfterTheReadIsCaught() throws {
        let path = try make("a.txt", "one")
        FileReadLedger.shared.note(sessionId: "s5", path: path)
        try "one and more text".write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertEqual(FileReadLedger.shared.problem(sessionId: "s5", path: path), .changedSinceRead)
        FileReadLedger.shared.note(sessionId: "s5", path: path)
        XCTAssertNil(FileReadLedger.shared.problem(sessionId: "s5", path: path))
    }

    func testAFileThatDoesNotExistIsLeftToTheMissingFileMessage() {
        XCTAssertNil(FileReadLedger.shared.problem(sessionId: "s6", path: dir + "/nope.txt"))
    }

    func testOnlyEditsAreGated() {
        let workspace = Workspace(name: "w", folderPath: dir)
        XCTAssertEqual(ToolExecutionEngine.fileReadTracking(tool: "edit_file", dict: ["path": "a.txt"], workspace: workspace)?.isEdit, true)
        XCTAssertEqual(ToolExecutionEngine.fileReadTracking(tool: "multi_edit", dict: ["path": "a.txt"], workspace: workspace)?.isEdit, true)
        XCTAssertEqual(ToolExecutionEngine.fileReadTracking(tool: "file_read", dict: ["path": "a.txt"], workspace: workspace)?.isEdit, false)
        XCTAssertEqual(ToolExecutionEngine.fileReadTracking(tool: "file_write", dict: ["path": "a.txt"], workspace: workspace)?.isEdit, false)
        XCTAssertNil(ToolExecutionEngine.fileReadTracking(tool: "grep", dict: ["path": "a.txt"], workspace: workspace))
    }

    func testTheSettingIsOnByDefaultAndOldSettingsDecode() throws {
        XCTAssertTrue(AppSettings.default.requireReadBeforeEdit)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        XCTAssertTrue(decoded.requireReadBeforeEdit)
    }
}

import XCTest
@testable import SwiftOpenWorkEngine

final class CompletionCheckTests: XCTestCase {
    private func log(_ steps: [(String, String, Bool)]) -> CompletionCheck.Log {
        var l = CompletionCheck.Log()
        for (tool, path, ok) in steps { l.record(toolName: tool, argumentsJson: #"{"path":"\#(path)"}"#, success: ok) }
        return l
    }

    func testNothingChangedNothingToCheck() {
        XCTAssertNil(CompletionCheck.problem(log: log([("file_read", "a.swift", true)]), request: "explain it", finalText: "done"))
    }

    func testEditsWithoutACheckSendTheAgentBack() {
        let p = CompletionCheck.problem(log: log([("edit_file", "a.swift", true)]), request: "fix it", finalText: "done")
        XCTAssertTrue(p?.contains("not verified") ?? false)
    }

    func testACheckAfterTheLastEditLetsItFinish() {
        XCTAssertNil(CompletionCheck.problem(log: log([("edit_file", "a.swift", true), ("build_project", "", true)]), request: "fix it", finalText: "done"))
        // An edit after the check makes the check stale.
        XCTAssertNotNil(CompletionCheck.problem(log: log([("build_project", "", true), ("edit_file", "a.swift", true)]), request: "fix it", finalText: "done"))
    }

    func testReadingTheEditedFileBackCountsButReadingAnotherDoesNot() {
        XCTAssertNil(CompletionCheck.problem(log: log([("edit_file", "a.txt", true), ("file_read", "a.txt", true)]), request: "fix it", finalText: "done"))
        XCTAssertNotNil(CompletionCheck.problem(log: log([("edit_file", "a.txt", true), ("file_read", "b.txt", true)]), request: "fix it", finalText: "done"))
    }

    func testAFailedCheckNeedsFixingOrAdmitting() {
        let l = log([("edit_file", "a.swift", true), ("build_project", "", false)])
        XCTAssertNotNil(CompletionCheck.problem(log: l, request: "fix it", finalText: "All done!"))
        XCTAssertNil(CompletionCheck.problem(log: l, request: "fix it", finalText: "The build still fails because of X."))
    }

    func testUnrequestedTestsAndDocsAreFlagged() {
        let l = log([("file_write", "Tests/FooTests.swift", true), ("build_project", "", true)])
        XCTAssertTrue(CompletionCheck.problem(log: l, request: "fix the bug", finalText: "done")?.contains("did not ask for") ?? false)
        XCTAssertNil(CompletionCheck.problem(log: l, request: "fix the bug and add a test", finalText: "done"))
        let d = log([("file_write", "NOTES.md", true), ("build_project", "", true)])
        XCTAssertNotNil(CompletionCheck.problem(log: d, request: "fix the bug", finalText: "done"))
        XCTAssertNil(CompletionCheck.problem(log: d, request: "write up notes", finalText: "done"))
    }

    func testCitedLinesThatDoNotExistAreFlagged() throws {
        let dir = NSTemporaryDirectory() + "cc-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try "a\nb\nc\n".write(toFile: dir + "/real.swift", atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let none = log([("file_read", "real.swift", true)])
        XCTAssertNil(CompletionCheck.problem(log: none, request: "explain", finalText: "See real.swift:2 and localhost:8080.", workspacePath: dir))
        let past = CompletionCheck.problem(log: none, request: "explain", finalText: "The bug is at real.swift:99.", workspacePath: dir)
        XCTAssertTrue(past?.contains("real.swift:99") ?? false)
        let missing = CompletionCheck.problem(log: none, request: "explain", finalText: "Look at Sources/Ghost.swift:3-5", workspacePath: dir)
        XCTAssertTrue(missing?.contains("no such file") ?? false)
        XCTAssertNil(CompletionCheck.problem(log: none, request: "explain", finalText: "Ghost.swift:3"), "no workspace, nothing to check against")
    }
}

final class SkillFilesTests: XCTestCase {
    func testListsAndReadsFilesButNeverLeavesTheFolder() throws {
        let root = NSTemporaryDirectory() + "sk-\(UUID().uuidString)"
        let folder = root + "/demo"
        try FileManager.default.createDirectory(atPath: folder + "/references", withIntermediateDirectories: true)
        try "SKILL".write(toFile: folder + "/SKILL.md", atomically: true, encoding: .utf8)
        try "REF".write(toFile: folder + "/references/a.md", atomically: true, encoding: .utf8)
        try "SECRET".write(toFile: root + "/secret.txt", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: folder + "/link.txt", withDestinationPath: root + "/secret.txt")
        defer { try? FileManager.default.removeItem(atPath: root) }
        XCTAssertTrue(SkillFiles.list(in: folder).contains("references/a.md"))
        XCTAssertFalse(SkillFiles.list(in: folder).contains("SKILL.md"))
        XCTAssertEqual(try SkillFiles.read("references/a.md", in: folder), "REF")
        XCTAssertThrowsError(try SkillFiles.read("../secret.txt", in: folder))
        XCTAssertThrowsError(try SkillFiles.read("link.txt", in: folder), "a symlink out of the folder is refused")
        XCTAssertEqual(SkillFiles.frontMatterValue("allowed-tools", in: "---\nname: x\nallowed-tools: Read Bash\n---\nbody"), "Read Bash")
        XCTAssertFalse(SkillFiles.warnings(name: "Bad_Name", folderName: "demo", description: "", body: "").isEmpty)
        XCTAssertTrue(SkillFiles.warnings(name: "demo", folderName: "demo", description: "d", body: "b").isEmpty)
    }
}

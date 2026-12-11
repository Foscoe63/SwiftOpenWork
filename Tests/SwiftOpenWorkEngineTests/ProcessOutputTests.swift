import XCTest
@testable import SwiftOpenWorkEngine

/// Output printed just before a program exits must not be lost. It was, now and then, on a busy
/// machine: the result was collected while the reading thread still held the last chunk.
final class ProcessOutputTests: XCTestCase {
    func testNothingIsLostWhenAProgramExitsAtOnce() async {
        // Few enough at a time to stay under the open-file limit.
        var lost = 0
        for _ in 0..<60 {
            lost += await withTaskGroup(of: Bool.self) { group in
                for _ in 0..<16 {
                    group.addTask {
                        let ran = await SubprocessRunner.run(
                            executable: "/bin/sh", arguments: ["-c", "echo out; echo err >&2"],
                            cwd: "/tmp", environment: [:], timeout: 30)
                        let mod = await ModProcess.run(argv: ["/bin/echo", "hi"], cwd: "/tmp", extraEnv: [:], stdin: "", timeout: 30)
                        return ran.stdout != "out\n" || ran.stderr != "err\n" || mod["stdout"] as? String != "hi\n"
                    }
                }
                return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
            }
        }
        XCTAssertEqual(lost, 0)
    }
}

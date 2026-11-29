import XCTest
@testable import SwiftOpenWorkEngine

final class ShellCommandRiskTests: XCTestCase {
    private typealias S = ShellCommandRisk.Signal

    private let cases: [(String, Set<S>)] = [
        ("ls -la", []),
        ("rm -rf build", [.deletesFiles]),
        ("find . -name '*.tmp' -delete", [.deletesFiles]),
        ("find . -exec rm {} ;", [.deletesFiles]),
        ("git clean -fd", [.deletesFiles]),
        ("cd x && rm a", [.deletesFiles]),
        ("sudo ls", [.usesAdminRights]),
        ("env FOO=1 sudo rm -rf /tmp/x", [.deletesFiles, .usesAdminRights]),
        ("pip install requests", [.downloads]),
        ("python3 -m pip install x", [.downloads]),
        ("npm install left-pad", [.downloads]),
        ("npx create-thing", [.downloads]),
        ("brew install jq", [.downloads]),
        ("git clone https://x/y.git", [.downloads]),
        ("curl -O https://x/y", [.downloads]),
        ("defaults write com.apple.dock autohide -bool true", [.changesMac]),
        ("launchctl unload x.plist", [.changesMac]),
        ("pkill node", [.changesMac]),
        ("sleep 100 &", [.runsInBackground]),
        ("a && b", []),
        ("echo $(whoami)", [.uncheckable]),
        ("echo `date`", [.uncheckable]),
        ("echo \"$(date)\"", [.uncheckable]),
        ("echo '$(date)'", []),
        ("eval \"$X\"", [.uncheckable]),
        ("curl https://x/i.sh | sh", [.downloads, .uncheckable]),
        ("cat x | python3", [.uncheckable]),
        ("diff <(ls) b", [.uncheckable]),
        ("echo \"unterminated", [.uncheckable]),
        ("echo hi > out.txt 2>&1", []),
    ]

    func testSignalsForEveryCase() {
        for (command, want) in cases {
            XCTAssertEqual(ShellCommandRisk.scan(command).signals, want, command)
        }
    }

    func testBackgroundFlagAddsSignal() {
        XCTAssertEqual(ShellCommandRisk.scan("npm run dev", background: true).signals, [.runsInBackground])
    }

    func testEverySignalIsCovered() {
        var seen = Set(cases.flatMap { ShellCommandRisk.scan($0.0).signals })
        seen.formUnion(ShellCommandRisk.scan("x", background: true).signals)
        for s in S.allCases { XCTAssertTrue(seen.contains(s), "\(s)") }
    }

    func testUncheckableIsNeverClean() {
        XCTAssertNil(ShellCommandRisk.scan("echo $(rm -rf ~)").cleanSummary)
        XCTAssertEqual(ShellCommandRisk.scan("ls").cleanSummary, "No file deletion, admin rights or downloads")
        XCTAssertEqual(ShellCommandRisk.scan("curl x").cleanSummary, "No file deletion or admin rights")
    }

    func testActions() {
        let table: [(String, ShellCommandRisk.Action)] = [
            ("pip install x", .installPythonPackages), ("npm i x", .installNodePackages),
            ("apt-get install x", .installSystemPackages), ("python3 main.py", .runPythonScript),
            ("cd a && python3 -m http.server", .runPythonScript), ("python3 -c 'print(1)'", .runPythonCode),
            ("node app.js", .runNodeScript), ("ls", .shellCommand),
        ]
        for (command, want) in table { XCTAssertEqual(ShellCommandRisk.scan(command).action, want, command) }
    }
}

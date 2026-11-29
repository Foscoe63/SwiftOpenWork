import XCTest
@testable import SwiftOpenWorkEngine

final class AgentSecretsTests: XCTestCase {
    func testNamesMustBeShellVariables() {
        XCTAssertTrue(AgentSecrets.isValidName("GITHUB_TOKEN"))
        XCTAssertTrue(AgentSecrets.isValidName("API_KEY_2"))
        XCTAssertFalse(AgentSecrets.isValidName("github_token"))
        XCTAssertFalse(AgentSecrets.isValidName("1TOKEN"))
        XCTAssertFalse(AgentSecrets.isValidName("A"))
        XCTAssertFalse(AgentSecrets.isValidName("TOKEN; rm -rf /"))
    }

    func testRedactionReplacesValuesLongestFirst() {
        let secrets = [(name: "SHORT", value: "abcdef"), (name: "LONG", value: "abcdef-ghijkl")]
        let out = AgentSecrets.redact("key=abcdef-ghijkl and abcdef", secrets: secrets)
        XCTAssertEqual(out, "key=[secret LONG] and [secret SHORT]")
    }

    func testShortValuesAreNotRedacted() {
        XCTAssertEqual(AgentSecrets.redact("pin 1234 ok", secrets: [(name: "PIN", value: "1234")]), "pin 1234 ok")
    }

    func testReferencesAreFoundOnceAndIgnoreOtherText() {
        XCTAssertEqual(AgentSecrets.references(in: "Bearer ${secret:GH_TOKEN} ${vault:GH_TOKEN} ${secret:other} $GH_TOKEN"), ["GH_TOKEN"])
    }

    func testAReferenceBecomesItsValueAndAnUnsavedOneIsLeftAsTyped() {
        let saved = ["GH_TOKEN": "s3cret-value"]
        XCTAssertEqual(AgentSecrets.expand("Bearer ${secret:GH_TOKEN}", lookup: { saved[$0] }), "Bearer s3cret-value")
        XCTAssertEqual(AgentSecrets.expand("x ${vault:GH_TOKEN} ${secret:NOPE_X}", lookup: { saved[$0] }), "x s3cret-value ${secret:NOPE_X}")
    }
}

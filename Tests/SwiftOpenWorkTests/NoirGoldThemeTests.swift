import XCTest
@testable import SwiftOpenWorkCore

final class NoirGoldThemeTests: XCTestCase {
    func testPickingNoirGoldBringsItsAccentAndLeavingDropsIt() {
        XCTAssertEqual(AppTheme.noirGold.pairedAccent(current: .blue), .noirGold)
        XCTAssertEqual(AppTheme.noirGoldLight.pairedAccent(current: .noirGold), .noirGoldLight)
        XCTAssertEqual(AppTheme.dark.pairedAccent(current: .noirGold), .purple)
        XCTAssertEqual(AppTheme.dark.pairedAccent(current: .blue), .blue)
    }

    func testAccentColors() {
        XCTAssertEqual(AccentColorChoice.noirGold.hex, "#D9B45B")
        XCTAssertEqual(AccentColorChoice.noirGoldLight.hex, "#7A5A16")
    }
}

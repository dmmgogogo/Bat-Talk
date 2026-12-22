import Cocoa
import FlutterMacOS
import Security
import XCTest

@testable import Bat_Talk

class RunnerTests: XCTestCase {
  private func interactionAllowed() -> Bool {
    var allowed = DarwinBoolean(false)
    XCTAssertEqual(SecKeychainGetUserInteractionAllowed(&allowed), errSecSuccess)
    return allowed.boolValue
  }

  func testDeniedStatusesAreLatchedAndInteractionIsRestored() {
    let initial = interactionAllowed()
    for denied in [
      errSecInteractionNotAllowed, errSecInteractionRequired, errSecAuthFailed, errSecUserCanceled,
    ] {
      let guarder = KeychainPromptGuard()
      var calls = 0
      XCTAssertEqual(
        guarder.run {
          calls += 1
          XCTAssertFalse(interactionAllowed())
          return denied
        }, denied)
      XCTAssertEqual(interactionAllowed(), initial)
      XCTAssertEqual(
        guarder.run {
          calls += 1
          return errSecSuccess
        }, denied)
      XCTAssertEqual(calls, 1, "denied requests must not touch the keychain again")
    }
  }

  func testMissingItemIsNotLatched() {
    let guarder = KeychainPromptGuard()
    XCTAssertEqual(guarder.run { errSecItemNotFound }, errSecItemNotFound)
    XCTAssertEqual(guarder.run { errSecSuccess }, errSecSuccess)
  }

  func testInteractionStaysOffWhenItWasOff() {
    let initial = interactionAllowed()
    XCTAssertEqual(SecKeychainSetUserInteractionAllowed(false), errSecSuccess)
    defer { SecKeychainSetUserInteractionAllowed(initial) }
    XCTAssertEqual(KeychainPromptGuard().run { errSecSuccess }, errSecSuccess)
    XCTAssertFalse(interactionAllowed())
  }
}

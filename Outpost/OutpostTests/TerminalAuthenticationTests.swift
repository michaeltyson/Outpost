import XCTest
@testable import Outpost

@MainActor
final class TerminalAuthenticationTests: XCTestCase {
    func testExistingProfileDefaultsToKeyAndPreservesPasswordSelection() throws {
        let legacy = Data(#"{"host":"mac.local","username":"me","port":22}"#.utf8)
        var profile = try JSONDecoder().decode(OutpostTerminalProfile.self, from: legacy)
        XCTAssertEqual(profile.authentication, .key)
        profile.authentication = .password
        let saved = try JSONEncoder().encode(profile.normalizedForSave)
        let restored = try JSONDecoder().decode(OutpostTerminalProfile.self, from: saved)
        XCTAssertEqual(restored.authentication, .password)
    }

    func testPasswordAccountIsScopedToLoginAndDestination() {
        let profile = OutpostTerminalProfile(host: "Mac.local", username: "me", port: 22, cwd: "")
        let original = OutpostTerminalProfileStore.passwordAccount(for: profile)
        for target in ["other@mac.local", "me@other.local", "me@mac.local:2222"] {
            var changed = profile
            changed.applyConnectionString(target)
            XCTAssertNotEqual(original, OutpostTerminalProfileStore.passwordAccount(for: changed))
        }
        var equivalent = profile
        equivalent.host = " mac.local "
        XCTAssertEqual(original, OutpostTerminalProfileStore.passwordAccount(for: equivalent))
    }
}

import Foundation
import XCTest
@testable import BookLoom

final class MemberOnboardingNotificationSetupTests: XCTestCase {
    private let keys = [
        BookLoomNotificationPreferences.proposalKey,
        BookLoomNotificationPreferences.selectionKey,
        BookLoomNotificationPreferences.discussionKey,
        BookLoomNotificationPreferences.wrapKey
    ]
    private var savedValues: [String: Any] = [:]

    override func setUp() {
        super.setUp()
        let defaults = UserDefaults.standard
        savedValues = [:]
        for key in keys {
            if let value = defaults.object(forKey: key) { savedValues[key] = value }
            defaults.removeObject(forKey: key)
        }
    }

    override func tearDown() {
        let defaults = UserDefaults.standard
        for key in keys {
            if let value = savedValues[key] {
                defaults.set(value, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        super.tearDown()
    }

    func test_replayWithMixedPreferencesLeavesEveryKeyUnchangedAndSkipsAuthorization() async {
        let defaults = UserDefaults.standard
        defaults.set(false, forKey: BookLoomNotificationPreferences.proposalKey)
        defaults.set(true, forKey: BookLoomNotificationPreferences.selectionKey)
        defaults.set(false, forKey: BookLoomNotificationPreferences.discussionKey)
        defaults.set(true, forKey: BookLoomNotificationPreferences.wrapKey)

        var authorizationRequests = 0
        await MemberOnboardingNotificationSetup.apply(
            isReplay: true,
            enableNotifications: true,
            requestAuthorization: {
                authorizationRequests += 1
                return true
            }
        )

        XCTAssertEqual(authorizationRequests, 0)
        // Compare raw stored values: bool(forKey:) reads a deleted key the same as a saved false.
        XCTAssertEqual(defaults.object(forKey: BookLoomNotificationPreferences.proposalKey) as? Bool, false)
        XCTAssertEqual(defaults.object(forKey: BookLoomNotificationPreferences.selectionKey) as? Bool, true)
        XCTAssertEqual(defaults.object(forKey: BookLoomNotificationPreferences.discussionKey) as? Bool, false)
        XCTAssertEqual(defaults.object(forKey: BookLoomNotificationPreferences.wrapKey) as? Bool, true)
    }

    func test_freshOnboardingEnabledAndGrantedWritesAllKeysOn() async {
        var authorizationRequests = 0
        await MemberOnboardingNotificationSetup.apply(
            isReplay: false,
            enableNotifications: true,
            requestAuthorization: {
                authorizationRequests += 1
                return true
            }
        )

        XCTAssertEqual(authorizationRequests, 1)
        assertAllKeys(equal: true)
    }

    func test_freshOnboardingEnabledButDeniedWritesAllKeysOff() async {
        seedAllKeys(true)
        var authorizationRequests = 0
        await MemberOnboardingNotificationSetup.apply(
            isReplay: false,
            enableNotifications: true,
            requestAuthorization: {
                authorizationRequests += 1
                return false
            }
        )

        XCTAssertEqual(authorizationRequests, 1)
        assertAllKeys(equal: false)
    }

    func test_freshOnboardingDisabledWritesAllKeysOffWithoutAuthorization() async {
        seedAllKeys(true)
        var authorizationRequests = 0
        await MemberOnboardingNotificationSetup.apply(
            isReplay: false,
            enableNotifications: false,
            requestAuthorization: {
                authorizationRequests += 1
                return true
            }
        )

        XCTAssertEqual(authorizationRequests, 0)
        assertAllKeys(equal: false)
    }

    /// Absent keys read as false, so the "off" assertions need opt-ins that onboarding must clear.
    private func seedAllKeys(_ value: Bool) {
        for key in keys {
            UserDefaults.standard.set(value, forKey: key)
        }
    }

    private func assertAllKeys(equal expected: Bool, file: StaticString = #filePath, line: UInt = #line) {
        let defaults = UserDefaults.standard
        for key in keys {
            XCTAssertEqual(defaults.object(forKey: key) as? Bool, expected, key, file: file, line: line)
        }
    }
}

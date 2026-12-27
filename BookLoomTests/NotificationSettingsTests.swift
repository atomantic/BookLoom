import UserNotifications
import XCTest
#if os(iOS)
import UIKit
#endif
@testable import BookLoom

final class NotificationSettingsTests: XCTestCase {
    func testOnlyDeniedStatusShowsSystemSettingsNotice() {
        XCTAssertTrue(BookLoomUserNotifications.showsSystemSettingsNotice(for: .denied))

        let otherStatuses: [UNAuthorizationStatus] = [.notDetermined, .authorized, .provisional, .ephemeral]
        for status in otherStatuses {
            XCTAssertFalse(BookLoomUserNotifications.showsSystemSettingsNotice(for: status))
        }
    }

    @MainActor
    func testSystemNotificationSettingsURLUsesPlatformDestination() {
        #if os(iOS)
        let expected = UIApplication.openNotificationSettingsURLString
        #elseif os(macOS)
        let expected = "x-apple.systempreferences:com.apple.Notifications-Settings.extension"
        #endif
        XCTAssertEqual(BookLoomUserNotifications.systemNotificationSettingsURL?.absoluteString, expected)
    }

    func testAuthorizationStatusSkipsSystemQueryInTests() async {
        let status = await BookLoomUserNotifications.authorizationStatus()
        XCTAssertEqual(status, .notDetermined)
    }
}

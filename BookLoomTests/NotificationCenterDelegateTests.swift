import UserNotifications
import XCTest
@testable import BookLoom

final class NotificationCenterDelegateTests: XCTestCase {
    func testForegroundNotificationsShowBannerAndListEntryWithSound() {
        XCTAssertEqual(BookLoomNotificationCenterDelegate.foregroundPresentationOptions, [.banner, .list, .sound])
    }
}

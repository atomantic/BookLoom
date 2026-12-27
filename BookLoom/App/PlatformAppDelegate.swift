import Foundation
import Observation
import SwiftUI
import CloudKit
import SwiftData
import UserNotifications

#if os(iOS)
import UIKit

/// The iOS app delegate installs the notification and scene delegates. The scene delegate
/// catches CKShare invites accepted on cold launch — SwiftUI's
/// `onContinueUserActivity` is not 100% reliable for cold launches, so we
/// implement both paths per the sharing skill's recommendation.
final class BookLoomAppDelegate: NSObject, UIApplicationDelegate {
    private let notificationCenterDelegate = BookLoomNotificationCenterDelegate()

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        notificationCenterDelegate.install()
        return true
    }

    func application(_ application: UIApplication,
                     configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        config.delegateClass = BookLoomSceneDelegate.self
        return config
    }

    func application(_ application: UIApplication,
                     didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        guard CKNotification(fromRemoteNotificationDictionary: userInfo) != nil else {
            completionHandler(.noData)
            return
        }
        Task { @MainActor in
            switch await CloudKitChangeInbox.shared.handleRemoteNotification(timeout: .seconds(25)) {
            case .newData: completionHandler(.newData)
            case .noData: completionHandler(.noData)
            case .failed: completionHandler(.failed)
            }
        }
    }
}

final class BookLoomSceneDelegate: NSObject, UIWindowSceneDelegate {
    var window: UIWindow?

    /// CloudKit delivers an invite accepted while the app is not running in
    /// the scene connection options, before SwiftUI has mounted the root view.
    /// Keep the metadata in the same inbox used by the running/suspended
    /// callback so the acceptance queue can process it once the model context
    /// exists.
    func scene(_ scene: UIScene,
               willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        if let metadata = connectionOptions.cloudKitShareMetadata {
            AcceptedShareInbox.shared.enqueue(metadata)
        }
    }

    func windowScene(_ windowScene: UIWindowScene,
                     userDidAcceptCloudKitShareWith metadata: CKShare.Metadata) {
        AcceptedShareInbox.shared.enqueue(metadata)
    }
}
#endif

#if os(macOS)
import AppKit

/// macOS app delegate equivalent. Catches CKShare invites accepted on cold
/// launch via the `application(_:userDidAcceptCloudKitShareWith:)` callback.
final class BookLoomAppDelegate: NSObject, NSApplicationDelegate {
    private let notificationCenterDelegate = BookLoomNotificationCenterDelegate()

    func applicationWillFinishLaunching(_ notification: Notification) {
        notificationCenterDelegate.install()
    }

    func application(_ application: NSApplication,
                     userDidAcceptCloudKitShareWith metadata: CKShare.Metadata) {
        AcceptedShareInbox.shared.enqueue(metadata)
        ReopenMainWindowInbox.shared.requestReopenIfNoMainWindow()
        application.activate()
    }

    /// Keep the app alive in the Dock when the last window is closed, matching
    /// standard macOS document/utility behavior (App Store Guideline 4).
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Re-open the main window when the user clicks the Dock icon after closing
    /// every window. AppKit only restores a visible window when one exists, so
    /// we surface the request and let SwiftUI reopen the scene.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            ReopenMainWindowInbox.shared.requestReopen()
        }
        return true
    }

    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        if CKNotification(fromRemoteNotificationDictionary: userInfo) != nil {
            Task { @MainActor in
                _ = await CloudKitChangeInbox.shared.handleRemoteNotification()
            }
        }
    }
}

/// Bridges AppKit Dock-reopen and "Show Main Window" menu requests to SwiftUI,
/// which owns the scene and can reopen it via `openWindow(id:)`.
@MainActor
@Observable
final class ReopenMainWindowInbox {
    static let shared = ReopenMainWindowInbox()

    /// Incremented on each reopen request so SwiftUI's `onChange` fires even for
    /// back-to-back requests.
    private(set) var reopenRequestCount = 0
    private(set) var activeMainWindowCount = 0

    init() {}

    func requestReopen() {
        reopenRequestCount += 1
    }

    func mainWindowDidAppear() {
        activeMainWindowCount += 1
    }

    func mainWindowDidDisappear() {
        activeMainWindowCount = max(0, activeMainWindowCount - 1)
    }

    func requestReopenIfNoMainWindow() {
        guard activeMainWindowCount == 0 else { return }
        requestReopen()
    }
}
#endif

final class BookLoomNotificationCenterDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let foregroundPresentationOptions: UNNotificationPresentationOptions = [.banner, .list, .sound]

    @MainActor
    func install() {
        guard !Features.isRunningTests else { return }
        UNUserNotificationCenter.current().delegate = self
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        Self.foregroundPresentationOptions
    }
}

/// Buffers CKShare metadata that arrived before the SwiftUI scene was ready
/// to accept it. The root view drains the inbox once per appearance.
@MainActor
@Observable
final class AcceptedShareInbox {
    static let shared = AcceptedShareInbox()

    private(set) var pending: [CKShare.Metadata] = []

    private init() {}

    func enqueue(_ metadata: CKShare.Metadata) {
        pending.append(metadata)
    }

    func drain() -> [CKShare.Metadata] {
        let snapshot = pending
        pending.removeAll()
        return snapshot
    }
}

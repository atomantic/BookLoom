import CloudKit
import Foundation
import os
import SwiftData

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

enum CloudRefreshResult: Equatable {
    case noData
    case newData
    case failed

    func combined(with other: Self) -> Self {
        if self == .failed || other == .failed { return .failed }
        if self == .newData || other == .newData { return .newData }
        return .noData
    }
}

@MainActor
final class CloudKitChangeInbox {
    static let shared = CloudKitChangeInbox()

    typealias Handler = @MainActor () async -> CloudRefreshResult

    private var handler: Handler?
    private var pending: [CheckedContinuation<CloudRefreshResult, Never>] = []

    func configure(handler: @escaping Handler) {
        self.handler = handler
        guard !pending.isEmpty else { return }

        let buffered = pending
        pending.removeAll()
        Task { @MainActor in
            let result = await handler()
            for notification in buffered {
                notification.resume(returning: result)
            }
        }
    }

    func handleRemoteNotification() async -> CloudRefreshResult {
        if let handler {
            return await handler()
        }
        return await withCheckedContinuation { pending.append($0) }
    }

    /// Bound how long iOS waits for its result. The refresh can still finish
    /// for other pushes or foreground callers sharing the same work.
    func handleRemoteNotification(timeout: Duration) async -> CloudRefreshResult {
        await withCheckedContinuation { reply in
            var timedOut = false
            let deadline = Task { @MainActor in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                timedOut = true
                reply.resume(returning: .failed)
            }
            Task { @MainActor in
                let result = await handleRemoteNotification()
                deadline.cancel()
                if !timedOut {
                    reply.resume(returning: result)
                }
            }
        }
    }
}

@MainActor
enum CloudKitChangeNotifications {
    private static let logger = Logger(subsystem: "net.shadowpuppet.BookLoom", category: "CloudKitChangeNotifications")
    private static let privateSubscriptionID = "bookloom-private-member-snapshot-changes"
    private static let sharedSubscriptionID = "bookloom-member-snapshot-changes"
    private static let didSavePrivateSubscriptionKey = "net.shadowpuppet.BookLoom.didSavePrivateMemberSubscription.v3"
    private static let didSaveSharedSubscriptionKey = "net.shadowpuppet.BookLoom.didSaveSharedMemberSubscription.v3"

    static func configureIfNeeded() async {
        guard Features.cloudKitSharing else { return }
        registerForRemoteNotifications()

        let container = CKContainer(identifier: BookLoomCloudKit.containerIdentifier)
        async let privateSave: Void = saveSubscriptionIfNeeded(
            subscriptionID: privateSubscriptionID,
            defaultsKey: didSavePrivateSubscriptionKey,
            databaseName: "private",
            database: container.privateCloudDatabase
        )
        async let sharedSave: Void = saveSubscriptionIfNeeded(
            subscriptionID: sharedSubscriptionID,
            defaultsKey: didSaveSharedSubscriptionKey,
            databaseName: "shared",
            database: container.sharedCloudDatabase
        )
        _ = await (privateSave, sharedSave)
    }

    private static func saveSubscriptionIfNeeded(
        subscriptionID: String,
        defaultsKey: String,
        databaseName: String,
        database: CKDatabase
    ) async {
        guard !UserDefaults.standard.bool(forKey: defaultsKey) else { return }

        let subscription = CKDatabaseSubscription(subscriptionID: subscriptionID)
        subscription.recordType = CloudKitSharingService.memberSnapshotRecordType

        let notificationInfo = CKSubscription.NotificationInfo()
        notificationInfo.shouldSendContentAvailable = true
        subscription.notificationInfo = notificationInfo

        do {
            let result = try await database.modifySubscriptions(saving: [subscription], deleting: [])
            try validateSubscriptionSaveResults(result.saveResults, for: subscriptionID)
            UserDefaults.standard.set(true, forKey: defaultsKey)
            logger.info("Saved \(databaseName, privacy: .public) CloudKit member snapshot subscription")
        } catch {
            logger.error("Failed to save \(databaseName, privacy: .public) CloudKit member snapshot subscription: \(CloudKitErrorDescriber.describe(error), privacy: .public)")
        }
    }

    static func validateSubscriptionSaveResults(
        _ saveResults: [CKSubscription.ID: Result<CKSubscription, Error>],
        for subscriptionID: CKSubscription.ID
    ) throws {
        try saveResults[subscriptionID]?.get()
        for result in saveResults.values {
            if case .failure(let error) = result {
                throw error
            }
        }
    }

    static func refreshSharedClubs(
        in context: ModelContext,
        localMemberID: String,
        localMemberName: String
    ) async -> CloudRefreshResult {
        guard Features.cloudKitSharing, localMemberName.trimmedOrNil != nil else { return .noData }
        SharedClubSync.combineDuplicatesIfPossible(in: context)
        do {
            let clubs = try context.fetch(FetchDescriptor<BookClub>())
            var result: CloudRefreshResult = .noData
            for club in clubs where club.isAttachedToContext && club.shareIsActive {
                let refresh = await SharedClubSync.refreshResult(
                    club,
                    context: context,
                    localMemberID: localMemberID,
                    localMemberName: localMemberName,
                    refreshAfterActive: true
                )
                result = result.combined(with: refresh.outcome)
            }
            return result
        } catch {
            logger.error("Failed to fetch clubs for CloudKit change refresh: \(error.localizedDescription, privacy: .public)")
            return .failed
        }
    }

    private static func registerForRemoteNotifications() {
        #if os(iOS)
        UIApplication.shared.registerForRemoteNotifications()
        #elseif os(macOS)
        NSApplication.shared.registerForRemoteNotifications(matching: [])
        #endif
    }
}

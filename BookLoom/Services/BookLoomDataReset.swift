import Foundation
import SwiftData
import UserNotifications
import os

enum DataResetError: LocalizedError {
    case cloudKitDeferred(underlying: Error)

    var errorDescription: String? {
        switch self {
        case .cloudKitDeferred(let underlying):
            return underlying.localizedDescription
        }
    }
}

@MainActor
protocol DataResetStore {
    func fetchClubs() throws -> [BookClub]
    func fetchLibraryBooks() throws -> [LibraryBook]
    func delete(_ club: BookClub)
    func delete(_ book: LibraryBook)
    func save() throws
}

@MainActor
struct ModelContextDataResetStore: DataResetStore {
    let context: ModelContext

    func fetchClubs() throws -> [BookClub] {
        try context.fetch(FetchDescriptor<BookClub>())
    }

    func fetchLibraryBooks() throws -> [LibraryBook] {
        try context.fetch(FetchDescriptor<LibraryBook>())
    }

    func delete(_ club: BookClub) { context.delete(club) }
    func delete(_ book: LibraryBook) { context.delete(book) }
    func save() throws { try context.save() }
}

@MainActor
protocol ResetMemberIdentity: AnyObject {
    var name: String { get set }
    var memberID: String { get set }
}

extension MemberIdentity: ResetMemberIdentity {}

@MainActor
struct DataResetSideEffects {
    var cleanupCloudKit: @MainActor ([ClubCleanupTarget], String) async throws -> Void
    var purgeCaches: @MainActor () async -> Void
    var clearImportInbox: @MainActor () -> Void
    var clearNotifications: @MainActor () -> Void
    var clearDefaults: @MainActor () -> Void

    static var production: DataResetSideEffects {
        DataResetSideEffects(
            cleanupCloudKit: { targets, memberID in
                for target in targets {
                    try await SharedClubSync.cleanupBeforeDeleteThrowing(target, localMemberID: memberID)
                }
            },
            purgeCaches: {
                await BookCoverCache.shared.purgeAll()
                await BookMetadataCache.shared.purgeAll()
                AccelerandoBookService.purgeCache()
                URLCache.shared.removeAllCachedResponses()
                if let cookies = HTTPCookieStorage.shared.cookies {
                    for cookie in cookies {
                        HTTPCookieStorage.shared.deleteCookie(cookie)
                    }
                }
            },
            clearImportInbox: {
                SharedImportInbox.clear(defaults: SharedImportInbox.defaults)
                if SharedImportInbox.defaults !== UserDefaults.standard {
                    SharedImportInbox.clear(defaults: .standard)
                }
            },
            clearNotifications: {
                let center = UNUserNotificationCenter.current()
                center.removeAllPendingNotificationRequests()
                center.removeAllDeliveredNotifications()
            },
            clearDefaults: { BookLoomDataReset.clearOwnedDefaults() }
        )
    }
}

/// Wipe every trace of BookLoom from this device and from the user's iCloud.
/// Called from the Settings "Delete All My Data" flow. After this completes
/// the app is back to first-launch state — the welcome flow will reappear.
@MainActor
enum BookLoomDataReset {
    private static let logger = Logger(subsystem: "net.shadowpuppet.BookLoom", category: "DataReset")
    static let pendingCleanupKey = "net.shadowpuppet.BookLoom.pendingResetCloudKitCleanup"

    struct PendingCleanup: Codable {
        let targets: [ClubCleanupTarget]
        let memberID: String
        var isCommitted: Bool

        /// A failed read leaves the marker unconfirmed for the next launch.
        @MainActor
        mutating func confirmLocalDeletion(in store: any DataResetStore) throws {
            guard !isCommitted else { return }
            let existingZones = Set(try store.fetchClubs().map(\.cloudZoneName))
            isCommitted = targets.allSatisfy { !existingZones.contains($0.zoneName) }
        }
    }

    /// UserDefaults keys this app owns. Listed explicitly rather than
    /// prefix-matched so we never accidentally clear unrelated apps' values
    /// (UserDefaults.standard is a shared suite on macOS).
    /// Deliberately excludes `pendingCleanupKey` so deferred CloudKit retry
    /// state survives local cleanup.
    private static let ownedDefaultsKeys: [String] = [
        "net.shadowpuppet.BookLoom.appearance",
        "net.shadowpuppet.BookLoom.replayWelcome",
        "net.shadowpuppet.BookLoom.memberName",
        "net.shadowpuppet.BookLoom.memberID",
        "net.shadowpuppet.PlotLoom.appearance",
        "net.shadowpuppet.PlotLoom.replayWelcome",
        "net.shadowpuppet.PlotLoom.memberName",
        "net.shadowpuppet.PlotLoom.memberID",
        "net.shadowpuppet.BookLoom.activeClubZoneName",
        RapidReaderProgressStore.storageKey,
        "net.shadowpuppet.BookLoom.notifications.proposals",
        "net.shadowpuppet.BookLoom.notifications.selection",
        "net.shadowpuppet.BookLoom.notifications.discussion",
        BookLoomNotificationPreferences.wrapKey,
        "net.shadowpuppet.BookLoom.didSaveSharedRootSubscription",
        "net.shadowpuppet.BookLoom.didSaveSharedRootSubscription.v2",
        "net.shadowpuppet.BookLoom.didSavePrivateMemberSubscription.v3",
        "net.shadowpuppet.BookLoom.didSaveSharedMemberSubscription.v3"
    ]

    /// Run the full reset. The durable model deletion is the commit point:
    /// identity is not replaced until SwiftData confirms the deletion saved.
    static func resetAllData(
        context: ModelContext,
        memberIdentity: MemberIdentity,
        onLocalErasureComplete: (@MainActor () -> Void)? = nil
    ) async throws {
        try await resetAllData(
            store: ModelContextDataResetStore(context: context),
            memberIdentity: memberIdentity,
            sideEffects: .production,
            persistCleanupRecovery: true,
            onLocalErasureComplete: onLocalErasureComplete
        )
    }

    static func resetAllData(
        store: any DataResetStore,
        memberIdentity: any ResetMemberIdentity,
        sideEffects: DataResetSideEffects,
        persistCleanupRecovery: Bool = false,
        onLocalErasureComplete: (@MainActor () -> Void)? = nil
    ) async throws {
        logger.info("Beginning full data reset")
        let memberID = memberIdentity.memberID

        // Fetch everything before mutating. A failed fetch leaves both the
        // durable store and every external side effect untouched.
        let clubs = try store.fetchClubs()
        let libraryBooks = try store.fetchLibraryBooks()
        // SwiftData models become invalid once their deletion is committed.
        // Capture the value-only CloudKit cleanup inputs while they are live,
        // but defer the actual side effect until after the save succeeds.
        let cleanupTargets = clubs.map(ClubCleanupTarget.init)
        let managesPendingCleanup = persistCleanupRecovery && !cleanupTargets.isEmpty
        if managesPendingCleanup {
            savePendingCleanup(PendingCleanup(targets: cleanupTargets, memberID: memberID, isCommitted: false))
        }

        // Delete every SwiftData row. Cascade rules drop submissions,
        //    ratings, notes, prompts, polls, votes, meetings, and RSVPs.
        for club in clubs {
            store.delete(club)
        }
        // LibraryBook is an independent root, not a child of BookClub, so it
        // is not covered by the club cascade.
        for book in libraryBooks {
            store.delete(book)
        }
        do {
            try store.save()
        } catch {
            if managesPendingCleanup { clearPendingCleanup() }
            throw error
        }

        // The save above is the commit point. Mark the CloudKit cleanup as
        // committed, then complete all local erasure before CloudKit can fail
        // (e.g. offline). `pendingCleanupKey` is excluded from `clearOwnedDefaults`
        // so next-launch retry still finishes remote cleanup if CloudKit throws.
        if managesPendingCleanup {
            savePendingCleanup(PendingCleanup(targets: cleanupTargets, memberID: memberID, isCommitted: true))
        }

        await sideEffects.purgeCaches()
        sideEffects.clearImportInbox()
        sideEffects.clearNotifications()
        sideEffects.clearDefaults()

        memberIdentity.name = ""
        memberIdentity.memberID = UUID().uuidString
        onLocalErasureComplete?()

        do {
            try await sideEffects.cleanupCloudKit(cleanupTargets, memberID)
            if managesPendingCleanup { clearPendingCleanup() }
        } catch {
            logger.error("Local data deleted; iCloud cleanup deferred: \(error.localizedDescription, privacy: .public)")
            throw DataResetError.cloudKitDeferred(underlying: error)
        }

        logger.info("Reset complete — \(clubs.count) club(s) and \(libraryBooks.count) library book(s) removed")
    }

    /// Completes CloudKit cleanup left by a crash or outage after the local
    /// deletion commit. A pre-commit marker is discarded when its clubs still
    /// exist, so a failed local save can never delete live remote data later.
    static func retryPendingCloudKitCleanup(context: ModelContext) async {
        // Sample data and test stores cannot establish durable deletion.
        guard Features.cloudKitSharing, var pending = loadPendingCleanup() else { return }
        do {
            if !pending.isCommitted {
                try pending.confirmLocalDeletion(in: ModelContextDataResetStore(context: context))
                guard pending.isCommitted else {
                    clearPendingCleanup()
                    return
                }
                savePendingCleanup(pending)
            }
            try await DataResetSideEffects.production.cleanupCloudKit(pending.targets, pending.memberID)
            clearPendingCleanup()
        } catch {
            logger.error("Pending reset CloudKit cleanup will retry next launch: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func savePendingCleanup(_ pending: PendingCleanup) {
        guard let data = try? JSONEncoder().encode(pending) else { return }
        UserDefaults.standard.set(data, forKey: pendingCleanupKey)
    }

    private static func loadPendingCleanup() -> PendingCleanup? {
        guard let data = UserDefaults.standard.data(forKey: pendingCleanupKey) else { return nil }
        return try? JSONDecoder().decode(PendingCleanup.self, from: data)
    }

    private static func clearPendingCleanup() {
        UserDefaults.standard.removeObject(forKey: pendingCleanupKey)
    }

    static func clearOwnedDefaults(defaults: UserDefaults = .standard) {
        // Drop every UserDefaults key we own (including the per-zone club
        // mutation logs, which use known prefixes).
        for key in ownedDefaultsKeys {
            defaults.removeObject(forKey: key)
        }
        for key in defaults.dictionaryRepresentation().keys
            where key.hasPrefix(StatusOverrideStore.prefix)
                || key.hasPrefix(SubmissionDetailsOverrideStore.prefix)
                || key.hasPrefix(SubmissionDeletionStore.prefix) {
            defaults.removeObject(forKey: key)
        }
    }
}

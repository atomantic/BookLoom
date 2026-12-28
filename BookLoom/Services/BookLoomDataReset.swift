import Foundation
import SwiftData
import UserNotifications
import os

enum DataResetError: LocalizedError {
    case cloudKitDeferred(underlying: Error, localCleanupError: Error? = nil)
    case localCleanupIncomplete(underlying: Error)

    var errorDescription: String? {
        switch self {
        case .cloudKitDeferred(let underlying, let localCleanupError):
            if let localCleanupError {
                return "\(localCleanupError.localizedDescription)\n\(underlying.localizedDescription)"
            }
            return underlying.localizedDescription
        case .localCleanupIncomplete(let underlying):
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
    /// Replaces the context's own save, so tests can fail it.
    var commit: (() throws -> Void)? = nil

    func fetchClubs() throws -> [BookClub] {
        try context.fetch(FetchDescriptor<BookClub>())
    }

    func fetchLibraryBooks() throws -> [LibraryBook] {
        try context.fetch(FetchDescriptor<LibraryBook>())
    }

    func delete(_ club: BookClub) { context.delete(club) }
    func delete(_ book: LibraryBook) { context.delete(book) }
    func save() throws { try context.saveOrRollback(commit) }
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
    var purgeCaches: @MainActor () async throws -> Void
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
                var firstError: Error?
                do { try await BookCoverCache.shared.purgeAll() } catch { firstError = error }
                do { try await BookMetadataCache.shared.purgeAll() } catch { if firstError == nil { firstError = error } }
                URLCache.shared.removeAllCachedResponses()
                if let cookies = HTTPCookieStorage.shared.cookies {
                    for cookie in cookies {
                        HTTPCookieStorage.shared.deleteCookie(cookie)
                    }
                }
                do { try AccelerandoBookService.purgeCache() } catch { if firstError == nil { firstError = error } }
                if let firstError { throw firstError }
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
                // Also queued behind any reminder operation still in flight, which
                // could otherwise add a deleted meeting's reminders afterwards.
                MeetingReminderScheduler.resetReminders()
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
    static let pendingLocalCleanupKey = "net.shadowpuppet.BookLoom.pendingResetLocalCleanup"
    static let pendingCachePurgeKey = "net.shadowpuppet.BookLoom.pendingResetCachePurge"

    struct PendingCleanup: Codable {
        let id: UUID
        let targets: [ClubCleanupTarget]
        let memberID: String
        var isCommitted: Bool

        init(id: UUID = UUID(), targets: [ClubCleanupTarget], memberID: String, isCommitted: Bool) {
            self.id = id
            self.targets = targets
            self.memberID = memberID
            self.isCommitted = isCommitted
        }

        private enum CodingKeys: String, CodingKey {
            case id, targets, memberID, isCommitted
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
            self.targets = try container.decode([ClubCleanupTarget].self, forKey: .targets)
            self.memberID = try container.decode(String.self, forKey: .memberID)
            self.isCommitted = try container.decode(Bool.self, forKey: .isCommitted)
        }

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
    /// Keep deferred CloudKit recovery (including stopped sharing zones) and
    /// local cleanup checkpoints until their work has completed.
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
        PendingPublishStore.key,
        MeetingReminderScheduler.remotelyCompletedKey,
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
            sideEffects: resetSideEffects(cleanUpStoppedZones: {
                if Features.cloudKitSharing {
                    try await cleanUpStoppedZones(context: context)
                }
            }),
            persistCleanupRecovery: true,
            onLocalErasureComplete: onLocalErasureComplete
        )
    }

    /// A full reset also removes zones left by stopped shares, which no local
    /// club's cleanup target reaches.
    static func resetSideEffects(
        base: DataResetSideEffects = .production,
        cleanUpStoppedZones: @escaping @MainActor () async throws -> Void
    ) -> DataResetSideEffects {
        var sideEffects = base
        let cleanupCloudKit = base.cleanupCloudKit
        sideEffects.cleanupCloudKit = { targets, memberID in
            try await cleanupCloudKit(targets, memberID)
            try await cleanUpStoppedZones()
        }
        return sideEffects
    }

    static func resetAllData(
        store: any DataResetStore,
        memberIdentity: any ResetMemberIdentity,
        sideEffects: DataResetSideEffects,
        persistCleanupRecovery: Bool = false,
        defaults: UserDefaults = .standard,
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
        let cleanupTargets = clubs.map { ClubCleanupTarget($0, localMemberID: memberID) }
        let pendingBatchID = UUID()
        let managesPendingCleanup = persistCleanupRecovery && !cleanupTargets.isEmpty
        if managesPendingCleanup {
            upsertPendingCleanup(
                PendingCleanup(id: pendingBatchID, targets: cleanupTargets, memberID: memberID, isCommitted: false),
                defaults: defaults
            )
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
            if managesPendingCleanup { removePendingCleanup(id: pendingBatchID, defaults: defaults) }
            throw error
        }

        // Drop requests for every deleted club before any async cleanup can
        // suspend or defer because CloudKit is offline.
        SharedClubSync.cancelQueuedPublishes(for: cleanupTargets)

        // The save above is the commit point. Persist separate checkpoints for
        // cache purge and identity/settings erasure so a cache-only retry on
        // next launch never wipes newly created settings, inbox items, or
        // identity.
        if persistCleanupRecovery {
            defaults.set(true, forKey: pendingLocalCleanupKey)
            defaults.set(true, forKey: pendingCachePurgeKey)
        }
        if managesPendingCleanup {
            upsertPendingCleanup(
                PendingCleanup(id: pendingBatchID, targets: cleanupTargets, memberID: memberID, isCommitted: true),
                defaults: defaults
            )
        }

        let localCleanupError = await performLocalCleanup(
            memberIdentity: memberIdentity,
            sideEffects: sideEffects,
            includeIdentityAndSettings: true,
            onLocalErasureComplete: onLocalErasureComplete
        )
        if persistCleanupRecovery {
            // Inbox, notifications, defaults, and identity erasure are
            // synchronous and have now completed; clear that checkpoint so
            // a cache-only retry cannot erase post-reset user data.
            defaults.removeObject(forKey: pendingLocalCleanupKey)
            if localCleanupError == nil {
                defaults.removeObject(forKey: pendingCachePurgeKey)
            }
        }

        do {
            try await sideEffects.cleanupCloudKit(cleanupTargets, memberID)
            if managesPendingCleanup { removePendingCleanup(id: pendingBatchID, defaults: defaults) }
        } catch {
            let nsError = error as NSError
            logger.error("Local data deleted; iCloud cleanup deferred (\(nsError.domain, privacy: .public):\(nsError.code, privacy: .public)): \(error.localizedDescription, privacy: .private)")
            throw DataResetError.cloudKitDeferred(underlying: error, localCleanupError: localCleanupError)
        }

        if let localCleanupError {
            throw DataResetError.localCleanupIncomplete(underlying: localCleanupError)
        }

        logger.info("Reset complete — \(clubs.count) club(s) and \(libraryBooks.count) library book(s) removed")
    }

    private static func performLocalCleanup(
        memberIdentity: any ResetMemberIdentity,
        sideEffects: DataResetSideEffects,
        includeIdentityAndSettings: Bool,
        onLocalErasureComplete: (@MainActor () -> Void)? = nil
    ) async -> Error? {
        var localCleanupError: Error?
        do {
            try await sideEffects.purgeCaches()
        } catch {
            localCleanupError = error
            let nsError = error as NSError
            logger.error("Local cache purge incomplete (\(nsError.domain, privacy: .public):\(nsError.code, privacy: .public)): \(error.localizedDescription, privacy: .private)")
        }
        if includeIdentityAndSettings {
            sideEffects.clearImportInbox()
            sideEffects.clearNotifications()
            sideEffects.clearDefaults()

            memberIdentity.name = ""
            memberIdentity.memberID = UUID().uuidString
            onLocalErasureComplete?()
        }
        return localCleanupError
    }

    /// Resumes unfinished local erasure left by a crash or cache purge failure
    /// after a committed data reset. Tracks cache purge separately from
    /// identity/settings erasure so a cache-only retry preserves data created
    /// after the reset.
    static func retryPendingLocalCleanup(
        memberIdentity: any ResetMemberIdentity,
        sideEffects: DataResetSideEffects = .production,
        defaults: UserDefaults = .standard,
        onLocalErasureComplete: (@MainActor () -> Void)? = nil
    ) async {
        let needsIdentityAndSettings = defaults.bool(forKey: pendingLocalCleanupKey)
        let needsCachePurge = defaults.bool(forKey: pendingCachePurgeKey) || needsIdentityAndSettings
        guard needsCachePurge else { return }
        let localCleanupError = await performLocalCleanup(
            memberIdentity: memberIdentity,
            sideEffects: sideEffects,
            includeIdentityAndSettings: needsIdentityAndSettings,
            onLocalErasureComplete: onLocalErasureComplete
        )
        if needsIdentityAndSettings {
            defaults.removeObject(forKey: pendingLocalCleanupKey)
        }
        if localCleanupError == nil {
            defaults.removeObject(forKey: pendingCachePurgeKey)
        }
    }

    /// Completes CloudKit cleanup left by a crash or outage after the local
    /// deletion commit. A pre-commit marker is discarded when its clubs still
    /// exist, so a failed local save can never delete live remote data later.
    static func retryPendingCloudKitCleanup(context: ModelContext) async {
        // Sample data and test stores cannot establish durable deletion.
        guard Features.cloudKitSharing else { return }
        await retryPendingCloudKitCleanup(
            store: ModelContextDataResetStore(context: context),
            cleanupCloudKit: DataResetSideEffects.production.cleanupCloudKit
        )
        do {
            try await cleanUpStoppedZones(context: context)
        } catch {
            logger.error("Stopped-sharing CloudKit cleanup will retry next launch: \(error.localizedDescription, privacy: .private)")
        }
    }

    /// Marks every zone whose sharing is confirmed stopped, then deletes the
    /// marked zones. Looking at iCloud on every launch covers shares stopped by
    /// builds that wrote no marker, possibly on another of the owner's devices.
    static func cleanUpStoppedZones(
        context: ModelContext,
        defaults: UserDefaults = .standard,
        findStoppedZones: @MainActor () async throws -> [String] = { try await CloudKitSharingService.shared.stoppedShareZoneNames() },
        hasRemoteShare: @escaping @MainActor (String) async throws -> Bool = { try await CloudKitSharingService.shared.stoppedZoneHasRemoteShare(zoneName: $0) },
        deleteZone: @escaping @MainActor (String) async throws -> Void = { try await CloudKitSharingService.shared.deleteStoppedSharedZone(zoneName: $0) }
    ) async throws {
        // A failed check must not hold back zones that are already marked.
        var checkFailure: Error?
        do {
            let zoneNames = try await findStoppedZones()
            let activeZones = Set(
                try context.fetch(FetchDescriptor<BookClub>()).filter(\.shareIsActive).map(\.cloudZoneName)
            )
            for zoneName in zoneNames where !activeZones.contains(zoneName) {
                SharedClubSync.recordStoppedZone(zoneName, defaults: defaults)
            }
        } catch {
            checkFailure = error
        }
        try await SharedClubSync.retryPendingStoppedZones(
            context: context, defaults: defaults,
            hasRemoteShare: hasRemoteShare, deleteZone: deleteZone
        )
        if let checkFailure { throw checkFailure }
    }

    static func retryPendingCloudKitCleanup(
        store: any DataResetStore,
        cleanupCloudKit: @MainActor ([ClubCleanupTarget], String) async throws -> Void,
        defaults: UserDefaults = .standard
    ) async {
        let batches = loadPendingCleanups(defaults: defaults)
        guard !batches.isEmpty else { return }
        for var pending in batches {
            do {
                if !pending.isCommitted {
                    try pending.confirmLocalDeletion(in: store)
                    guard pending.isCommitted else {
                        removePendingCleanup(id: pending.id, defaults: defaults)
                        continue
                    }
                    upsertPendingCleanup(pending, defaults: defaults)
                }
                try await cleanupCloudKit(pending.targets, pending.memberID)
                removePendingCleanup(id: pending.id, defaults: defaults)
            } catch {
                let nsError = error as NSError
                logger.error("Pending reset CloudKit cleanup will retry next launch (\(nsError.domain, privacy: .public):\(nsError.code, privacy: .public)): \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    static func hasPendingCloudKitCleanup(for zoneName: String) -> Bool {
        loadPendingCleanups().contains { batch in
            batch.isCommitted && batch.targets.contains { $0.zoneName == zoneName }
        }
    }

    static func loadPendingCleanups(defaults: UserDefaults = .standard) -> [PendingCleanup] {
        guard let data = defaults.data(forKey: pendingCleanupKey) else { return [] }
        if let batches = try? JSONDecoder().decode([PendingCleanup].self, from: data) {
            return batches
        }
        if let single = try? JSONDecoder().decode(PendingCleanup.self, from: data) {
            // Persist the migrated array immediately so the synthesized UUID is
            // stable across subsequent updates and removals.
            savePendingCleanups([single], defaults: defaults)
            return [single]
        }
        return []
    }

    private static func savePendingCleanups(_ cleanups: [PendingCleanup], defaults: UserDefaults = .standard) {
        if cleanups.isEmpty {
            defaults.removeObject(forKey: pendingCleanupKey)
            return
        }
        guard let data = try? JSONEncoder().encode(cleanups) else { return }
        defaults.set(data, forKey: pendingCleanupKey)
    }

    private static func upsertPendingCleanup(_ pending: PendingCleanup, defaults: UserDefaults = .standard) {
        var batches = loadPendingCleanups(defaults: defaults)
        if let index = batches.firstIndex(where: { $0.id == pending.id }) {
            batches[index] = pending
        } else {
            batches.append(pending)
        }
        savePendingCleanups(batches, defaults: defaults)
    }

    private static func removePendingCleanup(id: UUID, defaults: UserDefaults = .standard) {
        var batches = loadPendingCleanups(defaults: defaults)
        batches.removeAll { $0.id == id }
        savePendingCleanups(batches, defaults: defaults)
    }

    static func clearOwnedDefaults(defaults: UserDefaults = .standard) {
        // Drop every UserDefaults key we own (including the per-zone club
        // mutation logs, which use known prefixes).
        for key in ownedDefaultsKeys {
            defaults.removeObject(forKey: key)
        }
        let prefixes = ZoneOverrideStores.allPrefixes
        for key in defaults.dictionaryRepresentation().keys
            where prefixes.contains(where: key.hasPrefix) {
            defaults.removeObject(forKey: key)
        }
    }
}

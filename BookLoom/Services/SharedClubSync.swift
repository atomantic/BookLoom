import CloudKit
import Foundation
import Observation
import os
import SwiftData

/// Tracks the most recent CloudKit sync failure per club zone so the UI can
/// surface it to the user. CloudKit publish/fetch failures used to vanish into
/// `os_log` only.
@MainActor
@Observable
final class SharedClubSyncStatus {
    static let shared = SharedClubSyncStatus()

    // Private storage so callers go through `issue(for:)`. The `@Observable`
    // macro still tracks reads of this property made inside a view's `body`
    // (via `issue(for:)`), so updates drive view refreshes.
    private var issuesByZone: [String: SyncIssue] = [:]

    private init() {}

    // Guarded so a flapping network (which produces the same SyncIssue every
    // retry) doesn't republish and rerender observers on every cycle.
    func recordFailure(
        zoneName: String,
        operation: SyncOperation,
        error: Error,
        isShareOwner: Bool = false
    ) {
        let next = SyncIssue.classify(
            error,
            operation: operation,
            isShareOwner: isShareOwner
        )
        guard issuesByZone[zoneName] != next else { return }
        issuesByZone[zoneName] = next
    }

    // Guarded so a steady "no errors" state doesn't mutate observed storage on
    // every successful sync tick — clearFailure is called from each
    // publish/refresh success path.
    func clearFailure(zoneName: String) {
        guard issuesByZone[zoneName] != nil else { return }
        issuesByZone.removeValue(forKey: zoneName)
    }

    func issue(for club: BookClub) -> SyncIssue? {
        issue(forZone: club.cloudZoneName)
    }

    func issue(forZone zoneName: String) -> SyncIssue? {
        issuesByZone[zoneName]
    }
}

enum SyncOperation {
    case publish
    case refresh
}

/// A trigger received during a refresh joins the next pass. Each caller
/// receives the result of the pass that covered its trigger.
@MainActor
final class CloudRefreshCoordinator {
    private struct Request {
        var operation: CloudKitChangeInbox.Handler
        var waiters: [CheckedContinuation<CloudRefreshResult, Never>]
    }

    private var pending: Request?
    private var isRunning = false

    func request(_ operation: @escaping CloudKitChangeInbox.Handler) async -> CloudRefreshResult {
        await withCheckedContinuation { waiter in
            if pending == nil {
                pending = Request(operation: operation, waiters: [waiter])
            } else {
                pending?.operation = operation
                pending?.waiters.append(waiter)
            }
            guard !isRunning else { return }

            isRunning = true
            Task { @MainActor in
                while let request = pending {
                    pending = nil
                    let result = await request.operation()
                    for waiter in request.waiters {
                        waiter.resume(returning: result)
                    }
                }
                isRunning = false
            }
        }
    }
}

/// Snapshot consumers can distinguish a failed refresh from a successful
/// removal without changing the availability signal used by club screens.
enum SharedClubRefreshResult {
    case skipped
    case overtakenByPublish
    /// `ownRemoteSnapshot` is the authenticated copy of this member's record
    /// that the refresh downloaded, or nil when there is none.
    case refreshed(ownRemoteSnapshot: MemberShareSnapshot?)
    case removed
    case failed(isAvailable: Bool)

    var outcome: CloudRefreshResult {
        switch self {
        case .skipped, .overtakenByPublish: .noData
        case .refreshed, .removed: .newData
        case .failed: .failed
        }
    }

    var isAvailable: Bool {
        switch self {
        case .skipped, .refreshed, .overtakenByPublish: true
        case .removed: false
        case let .failed(isAvailable): isAvailable
        }
    }
}

/// User-facing classification of a CloudKit sync failure. Hides raw CKError
/// codes and produces copy a non-developer can act on. Transient/network
/// failures render as a soft "offline" indicator rather than an alarming
/// error, since they self-resolve when connectivity returns.
struct SyncIssue: Equatable {
    enum Severity: Equatable {
        /// Transient, self-resolving (network, rate-limit, busy zone). Render
        /// as an unobtrusive offline banner.
        case offline
        /// Needs the user to do something (sign in, free up space, etc.).
        case warning
    }

    let severity: Severity
    let title: String
    let message: String
    let systemImage: String

    static func classify(
        _ error: Error,
        operation: SyncOperation,
        isShareOwner: Bool = false
    ) -> SyncIssue {
        if let direct = directIssue(from: error, isShareOwner: isShareOwner) {
            return direct
        }
        // CloudKit batch operations report the real cause inside partial
        // errors — a single network blip arrives wrapped in `partialFailure`,
        // and falling through would surface a generic warning instead of the
        // friendly offline banner.
        let ns = error as NSError
        if let partials = ns.userInfo[CKPartialErrorsByItemIDKey] as? [AnyHashable: Error] {
            for inner in partials.values {
                if let issue = directIssue(from: inner, isShareOwner: isShareOwner) {
                    return issue
                }
            }
        }
        return SyncIssue(
            severity: .warning,
            title: operation == .publish ? "Couldn't share latest changes" : "Couldn't fetch latest changes",
            message: "Sync will retry automatically. If this keeps happening, restart the app or check your iCloud connection.",
            systemImage: "exclamationmark.triangle.fill"
        )
    }

    private static func directIssue(from error: Error, isShareOwner: Bool) -> SyncIssue? {
        if let authorizationError = error as? MemberSnapshotAuthorizationError {
            if authorizationError.rejectedRecordNames.isEmpty {
                return SyncIssue(
                    severity: .offline,
                    title: "Waiting for Club data",
                    message: isShareOwner
                        ? "Your verified owner snapshot is still uploading. Keep BookLoom open and it will try again without changing your local data."
                        : "The Club owner's verified snapshot is not available yet. BookLoom will keep trying without changing your local data.",
                    systemImage: "icloud.and.arrow.down"
                )
            }
            return SyncIssue(
                severity: .warning,
                title: "Club data needs attention",
                message: isShareOwner
                    ? "BookLoom received shared changes it couldn't verify, so your local data was left untouched. Ask each current member to open the latest BookLoom, then try again."
                    : "BookLoom received shared changes it couldn't verify, so your local data was left untouched. Ask the Club owner to open the latest version of BookLoom.",
                systemImage: "checkmark.shield.fill"
            )
        }

        let ns = error as NSError

        if ns.domain == NSURLErrorDomain {
            return offline()
        }

        guard ns.domain == CKErrorDomain else { return nil }
        switch ns.code {
        case CKError.networkUnavailable.rawValue,
             CKError.networkFailure.rawValue:
            return offline()
        case CKError.serviceUnavailable.rawValue,
             CKError.requestRateLimited.rawValue,
             CKError.zoneBusy.rawValue:
            return SyncIssue(
                severity: .offline,
                title: "Sync paused",
                message: "iCloud is busy. Changes will sync automatically in a moment.",
                systemImage: "icloud"
            )
        case CKError.notAuthenticated.rawValue:
            #if os(macOS)
            let message = "BookLoom needs an iCloud account to keep this club in sync. Open System Settings → Apple Account → iCloud to sign in."
            #else
            let message = "BookLoom needs an iCloud account to keep this club in sync. Open Settings → Apple Account → iCloud to sign in."
            #endif
            return SyncIssue(
                severity: .warning,
                title: "Sign in to iCloud",
                message: message,
                systemImage: "person.crop.circle.badge.exclamationmark"
            )
        case CKError.accountTemporarilyUnavailable.rawValue:
            return SyncIssue(
                severity: .warning,
                title: "iCloud is unavailable",
                message: "Your iCloud account is temporarily unavailable. Try again after iCloud finishes signing in.",
                systemImage: "icloud.and.arrow.down"
            )
        case CKError.quotaExceeded.rawValue:
            return SyncIssue(
                severity: .warning,
                title: "iCloud storage is full",
                message: "Free up iCloud space to keep syncing this club.",
                systemImage: "externaldrive.fill.badge.exclamationmark"
            )
        default:
            return nil
        }
    }

    private static func offline() -> SyncIssue {
        SyncIssue(
            severity: .offline,
            title: "Working offline",
            message: "Your changes will sync when you reconnect.",
            systemImage: "icloud.slash"
        )
    }
}

@MainActor
extension ModelContext {
    /// Persist pending changes and, if the mutation belongs to an active shared
    /// club, publish the updated member snapshot to CloudKit. Collapses the
    /// `try save(); if let club { SharedClubSync.publishIfNeeded(...) }` pattern
    /// that recurred across the submission/poll/discussion editors.
    ///
    /// Throws if `save()` fails so the caller can surface the error rather than
    /// silently diverging from disk; the publish step is fire-and-forget and
    /// reports its own failures through `SharedClubSyncStatus`.
    func saveAndPublishIfNeeded(club: BookClub?, memberIdentity: MemberIdentity) throws {
        if let club {
            try SharedClubSync.saveAndPublish(
                context: self,
                club: club,
                localMemberID: memberIdentity.memberID,
                localMemberName: memberIdentity.name
            )
        } else {
            try saveOrRollback()
        }
    }
}

@MainActor
enum SharedClubSync {
    private static let logger = Logger(subsystem: "net.shadowpuppet.BookLoom", category: "SharedClubSync")
    private struct PublishRequest {
        let club: BookClub
        let context: ModelContext
        let zoneName: String
        let clubName: String
        let target: MemberSnapshotSyncTarget
        let localMemberID: String
        let localMemberName: String
        let service: any MemberSnapshotSyncing
    }

    private static var queuedPublishes: [String: PublishRequest] = [:]
    private static var activePublishes: [String: Task<Bool, Never>] = [:]
    private static var activeCleanups: [String: Int] = [:]
    private static let pendingStoppedZonesKey = "net.shadowpuppet.BookLoom.pendingStoppedSharingZones"
    private static var stoppedZoneDeletions: [String: Task<Void, Error>] = [:]
    private static var shareCreations: [String: Int] = [:]
    private static var activeRefreshes: [String: Task<SharedClubRefreshResult, Never>] = [:]
    /// Successful publishes per zone, so a refresh can tell that its batch was
    /// overtaken by one.
    private static var completedPublishes: [String: Int] = [:]

    /// Persist a context mutation made on the publish/refresh path, logging and
    /// recording a sync failure on error instead of swallowing it. These saves
    /// only carry bookkeeping (snapshot timestamps, participant counts, orphan
    /// deletes); a failure means in-memory state has diverged from disk, so we
    /// surface it via `SharedClubSyncStatus` rather than letting it vanish.
    @discardableResult
    private static func saveOrLog(
        _ context: ModelContext,
        club: BookClub,
        what: String,
        save: @MainActor (ModelContext) throws -> Void = { try $0.save() }
    ) -> Bool {
        let zoneName = club.cloudZoneName
        let isShareOwner = club.isShareOwner
        do {
            try save(context)
            return true
        } catch {
            context.rollbackFailedSave()
            SharedClubSyncStatus.shared.recordFailure(
                zoneName: zoneName,
                operation: .publish,
                error: error,
                isShareOwner: isShareOwner
            )
            logger.error("Failed to save \(what, privacy: .public) for shared club: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    static func saveAndPublish(
        context: ModelContext,
        club: BookClub,
        localMemberID: String,
        localMemberName: String,
        save: (() throws -> Void)? = nil
    ) throws {
        CoverDataCleanup.clearPersistedCoverData(in: club)
        try context.saveOrRollback(save)
        publishIfNeeded(club, context: context, localMemberID: localMemberID, localMemberName: localMemberName)
    }

    static func publishIfNeeded(
        _ club: BookClub,
        context: ModelContext,
        localMemberID: String,
        localMemberName: String,
        service: any MemberSnapshotSyncing = CloudKitSharingService.shared,
        isEnabled: Bool = Features.cloudKitSharing
    ) {
        guard isEnabled, club.modelContext != nil, club.shareIsActive else { return }
        guard !localMemberID.isEmpty else {
            logger.error("Cannot publish snapshot for \(club.name, privacy: .private): localMemberID is empty")
            return
        }
        let zoneName = club.cloudZoneName
        // Suppress writes from stale club instances while a reset or Stop
        // Sharing still has CloudKit cleanup pending.
        guard !BookLoomDataReset.hasPendingCloudKitCleanup(for: zoneName),
              !pendingStoppedZones().contains(zoneName) else { return }
        // Keep edits retryable if a publish fails or if cleanup suppresses the
        // write and then fails, leaving the club on this device.
        PendingPublishStore.insert(zoneName)
        guard activeCleanups[zoneName] == nil else { return }
        if CoverDataCleanup.clearPersistedCoverData(in: club) {
            saveOrLog(context, club: club, what: "cover-data cleanup")
        }
        queuedPublishes[zoneName] = PublishRequest(
            club: club,
            context: context,
            zoneName: zoneName,
            clubName: club.name,
            target: MemberSnapshotSyncTarget(club),
            localMemberID: localMemberID,
            localMemberName: localMemberName,
            service: service
        )
        guard activePublishes[zoneName] == nil else { return }
        activePublishes[zoneName] = Task { @MainActor in
            await drainPublishes(for: zoneName)
        }
    }

    private static func drainPublishes(for zoneName: String) async -> Bool {
        var latestPublishSucceeded = true
        while let request = queuedPublishes.removeValue(forKey: zoneName) {
            latestPublishSucceeded = await publish(request)
            if latestPublishSucceeded { completedPublishes[zoneName, default: 0] += 1 }
            // Cleanup may have discarded a follow-up write. Keep its retry
            // marker until remote deletion succeeds.
            if latestPublishSucceeded, queuedPublishes[zoneName] == nil, activeCleanups[zoneName] == nil {
                PendingPublishStore.remove(zoneName)
            }
        }
        activePublishes.removeValue(forKey: zoneName)
        return latestPublishSucceeded
    }

    private static func publish(_ request: PublishRequest) async -> Bool {
        let club = request.club
        guard club.modelContext != nil, club.shareIsActive else {
            return false
        }
        do {
            if club.isShareOwner,
               let acceptedCount = try? await request.service.fetchAcceptedParticipantCount(target: request.target),
               club.modelContext != nil, club.shareIsActive,
               acceptedCount != club.shareParticipantCount {
                club.shareParticipantCount = acceptedCount
                guard saveOrLog(request.context, club: club, what: "participant-count update") else {
                    return false
                }
            }
            guard club.modelContext != nil, club.shareIsActive else {
                return false
            }
            let snapshot = MemberShareSnapshotStore.snapshot(
                from: club,
                context: request.context,
                authorMemberID: request.localMemberID,
                authorName: request.localMemberName,
                includeClubMeta: club.isShareOwner
            )
            try await request.service.publishMemberSnapshot(
                snapshot,
                target: request.target,
                localMemberID: request.localMemberID
            )
            guard club.modelContext != nil, club.shareIsActive else {
                return false
            }
            // Record completion only after CloudKit accepted this serialized
            // publish; a stale/failed operation must not advance sync state.
            // Only the first publish sets it. Later ones must not move the
            // notification cutoff past uploads this device has not fetched.
            if club.lastSharedSnapshotAt == nil { club.lastSharedSnapshotAt = snapshot.capturedAt }
            guard saveOrLog(request.context, club: club, what: "snapshot timestamp") else { return false }
            SharedClubSyncStatus.shared.clearFailure(zoneName: request.zoneName)
            logger.info("Published member snapshot for \(request.clubName, privacy: .private) by \(request.localMemberName, privacy: .private)")
            return true
        } catch {
            guard club.modelContext != nil, club.shareIsActive else { return false }
            let description = CloudKitErrorDescriber.describe(error)
            SharedClubSyncStatus.shared.recordFailure(
                zoneName: request.zoneName,
                operation: .publish,
                error: error,
                isShareOwner: request.target.isShareOwner
            )
            logger.error("Member snapshot publish failed: \(description, privacy: .public)")
            return false
        }
    }

    @discardableResult
    static func refreshIfNeeded(
        _ club: BookClub,
        context: ModelContext,
        localMemberID: String,
        localMemberName: String,
        service: any MemberSnapshotSyncing = CloudKitSharingService.shared,
        isEnabled: Bool = Features.cloudKitSharing,
        removeUnavailableClub: Bool = true
    ) async -> Bool {
        let result = await refreshResult(
            club,
            context: context,
            localMemberID: localMemberID,
            localMemberName: localMemberName,
            service: service,
            isEnabled: isEnabled,
            removeUnavailableClub: removeUnavailableClub
        )
        return result.isAvailable
    }

    static func refreshResult(
        _ club: BookClub,
        context: ModelContext,
        localMemberID: String,
        localMemberName: String,
        service: any MemberSnapshotSyncing = CloudKitSharingService.shared,
        isEnabled: Bool = Features.cloudKitSharing,
        removeUnavailableClub: Bool = true,
        refreshAfterActive: Bool = false,
        publishInitialOwnerSnapshot: Bool = false,
        saveMergedSnapshot: (@MainActor () throws -> Void)? = nil,
        saveOrphanDeletion: @escaping @MainActor (ModelContext) throws -> Void = { try $0.save() }
    ) async -> SharedClubRefreshResult {
        guard isEnabled, club.isAttachedToContext, club.shareIsActive else { return .skipped }
        let zoneName = club.cloudZoneName
        if refreshAfterActive {
            // A pre-push refresh may have already captured its reply. The
            // push needs a newer read and a bounded retry if a publish wins.
            if let activeRefresh = activeRefreshes[zoneName] {
                _ = await activeRefresh.value
            }
            func read() async -> SharedClubRefreshResult {
                guard club.modelContext != nil, club.shareIsActive else { return .skipped }
                return await refreshResult(
                    club, context: context, localMemberID: localMemberID, localMemberName: localMemberName,
                    service: service, isEnabled: isEnabled, removeUnavailableClub: removeUnavailableClub,
                    publishInitialOwnerSnapshot: publishInitialOwnerSnapshot,
                    saveMergedSnapshot: saveMergedSnapshot,
                    saveOrphanDeletion: saveOrphanDeletion
                )
            }
            let first = await read()
            guard case .overtakenByPublish = first else { return first }
            let retry = await read()
            if case .overtakenByPublish = retry { return .failed(isAvailable: true) }
            return retry
        }
        if let activeRefresh = activeRefreshes[zoneName] {
            return await activeRefresh.value
        }
        let refresh = Task { @MainActor in
            defer { activeRefreshes.removeValue(forKey: zoneName) }
            return await refreshBody(
                club,
                context: context,
                localMemberID: localMemberID,
                localMemberName: localMemberName,
                service: service,
                isEnabled: isEnabled,
                removeUnavailableClub: removeUnavailableClub,
                publishInitialOwnerSnapshot: publishInitialOwnerSnapshot,
                saveOrphanDeletion: saveOrphanDeletion,
                saveMergedSnapshot: saveMergedSnapshot
            )
        }
        activeRefreshes[zoneName] = refresh
        return await refresh.value
    }

    private static func refreshBody(
        _ club: BookClub,
        context: ModelContext,
        localMemberID: String,
        localMemberName: String,
        service: any MemberSnapshotSyncing,
        isEnabled: Bool,
        removeUnavailableClub: Bool,
        publishInitialOwnerSnapshot: Bool,
        saveOrphanDeletion: @MainActor (ModelContext) throws -> Void,
        saveMergedSnapshot: (@MainActor () throws -> Void)?
    ) async -> SharedClubRefreshResult {
        guard isEnabled, club.isAttachedToContext, club.shareIsActive else { return .skipped }
        let target = MemberSnapshotSyncTarget(club)

        // Refreshes can arrive from the scene timer, a CloudKit push, or the
        // page task independently of `synchronizeIfNeeded`. Never let one of
        // those readers query while this zone's queued local snapshot is still
        // being written. Retry pending edits before fetching, and let the
        // first owner synchronization seed the zone's baseline snapshot.
        let needsOwnerBaseline = publishInitialOwnerSnapshot && club.isShareOwner && club.lastSharedSnapshotAt == nil
        if activePublishes[target.zoneName] == nil,
           PendingPublishStore.contains(target.zoneName) || needsOwnerBaseline {
            publishIfNeeded(
                club,
                context: context,
                localMemberID: localMemberID,
                localMemberName: localMemberName,
                service: service,
                isEnabled: isEnabled
            )
        }
        await waitForPendingPublishes(zoneName: target.zoneName)
        guard club.modelContext != nil, club.shareIsActive else { return .skipped }
        // A response that overlapped a publish may predate that write, so it is
        // neither merged nor trusted to say the zone is gone. The next refresh
        // decides.
        let publishesBeforeFetch = completedPublishes[target.zoneName]
        func overlappedPublish() -> Bool {
            activePublishes[target.zoneName] != nil || completedPublishes[target.zoneName] != publishesBeforeFetch
        }

        let remoteBatch: MemberSnapshotBatch
        do {
            remoteBatch = try await service.fetchMemberSnapshotBatch(target: target)
        } catch {
            guard club.modelContext != nil, club.shareIsActive else { return .skipped }
            if CKZoneAvailability.classify(error) == .zoneRemoved {
                guard !overlappedPublish() else { return .overtakenByPublish }
                // The owner's row holds the complete club. A stop or delete
                // made on another device arrives through SwiftData instead.
                guard !club.isOwner else { return .skipped }
                guard removeUnavailableClub, !club.shareAwaitingInitialSync else {
                    logger.info("Newly accepted shared zone for \(club.name, privacy: .private) is still materializing")
                    return .skipped
                }
                // Participants only: the owner has deleted the club, or we've
                // been removed from the share. Drop the orphan local row so the UI clears.
                let zoneName = club.cloudZoneName
                let clubName = club.name
                logger.info("Shared zone for \(clubName, privacy: .private) is gone — removing local club")
                SharedClubSyncStatus.shared.clearFailure(zoneName: zoneName)
                queuedPublishes.removeValue(forKey: zoneName)
                let coverURLs = club.submissions?.map(\.coverURL) ?? []
                let reminderMarkers = MeetingReminderScheduler.cancellationMarkers(
                    for: club.meetings ?? [], discardingAmbiguousLegacy: true
                )
                if deleteOrphanedClub(club, in: context, save: saveOrphanDeletion) {
                    ZoneOverrideStores.clearAll(forZone: zoneName)
                    PendingPublishStore.remove(zoneName)
                    MeetingReminderScheduler.removeClubReminders(zoneName: zoneName, matching: reminderMarkers)
                    BookCoverCache.pruneUnreferencedManualCovers(previously: coverURLs, in: context)
                    return .removed
                }
                return .failed(isAvailable: false)
            }
            recordRefreshFailure(error, for: target)
            logger.error("Member snapshot refresh failed: \(CloudKitErrorDescriber.describe(error), privacy: .public)")
            return .failed(isAvailable: true)
        }
        guard club.modelContext != nil, club.shareIsActive else { return .skipped }
        guard !overlappedPublish() else { return .overtakenByPublish }
        // Other members' changes still merge while a write is unpublished (the
        // merge keeps this device's logs), but its failure must stay visible.
        if !PendingPublishStore.contains(target.zoneName) {
            SharedClubSyncStatus.shared.clearFailure(zoneName: target.zoneName)
        }
        if club.shareAwaitingInitialSync {
            club.shareAwaitingInitialSync = false
            guard saveOrLog(context, club: club, what: "share materialization") else { return .failed(isAvailable: false) }
        }

        do {
            let authorization = MemberSnapshotAuthorization.authorize(
                remoteBatch,
                existingBindings: club.memberIdentityBindings,
                isShareOwner: club.isShareOwner
            )
            guard authorization.isTrustEstablished,
                  authorization.rejectedRecordNames.isEmpty else {
                let error = MemberSnapshotAuthorizationError(
                    rejectedRecordNames: authorization.rejectedRecordNames
                )
                recordRefreshFailure(error, for: target)
                logger.error("Snapshot authorization failed for \(club.name, privacy: .private): \(error.localizedDescription, privacy: .public)")
                return .failed(isAvailable: false)
            }
            // Before the snapshot below, which would otherwise carry every copy.
            try DuplicateRowCombiner.combineItems(in: club, context: context)
            // Always include the local member's freshly-built snapshot in the
            // merge so locally-authored items survive the additive reconcile
            // even if they haven't reached CloudKit yet. Capture it before
            // advancing the binding clock: the merge must first reconcile any
            // newer owner metadata instead of publishing stale local metadata
            // with an artificially newer version.
            let localSnapshot = MemberShareSnapshotStore.snapshot(
                from: club,
                context: context,
                authorMemberID: localMemberID,
                authorName: localMemberName,
                includeClubMeta: club.isShareOwner
            )
            let unlinkedMemberIDs = MemberShareSnapshotStore.unlinkedAuthorIDs(
                in: club, context: context,
                authorizedBindings: authorization.bindings, localMemberID: localMemberID
            )
            let bindingsChanged = authorization.bindingsChanged
            if bindingsChanged {
                // The merger uses this authenticated map to collapse multiple
                // per-device IDs belonging to one CloudKit participant.
                club.memberIdentityBindings = authorization.bindings
            }
            // Keep the authenticated remote snapshot for the local author in
            // `remoteSnapshots`, and pass `localSnapshot` separately as the
            // unpublished local overlay. `merge` applies `localSnapshot` last
            // so local content wins upserts while a newer remote owner metadata
            // clock still reconciles canonical admin/removal/name state first,
            // and evaluates override convergence strictly against remote state.
            var events: [BookLoomNotificationEvent] = []
            var reminderUpdate: Task<Void, Never>?
            try MemberShareSnapshotStore.merge(
                snapshots: authorization.snapshots,
                localSnapshot: localSnapshot,
                into: club,
                context: context,
                localMemberID: localMemberID,
                reactivatedMemberIDs: authorization.reactivatedMemberIDs,
                retiredAdminMemberIDs: authorization.retiredAdminMemberIDs,
                preservingMemberIDs: authorization.missingMemberIDs.union(unlinkedMemberIDs),
                save: saveMergedSnapshot,
                notify: { events = $0 },
                updateMeetingReminders: { changes, zoneName in
                    reminderUpdate = MeetingReminderScheduler.enqueueMergeUpdate(changes, zoneName: zoneName)
                }
            )
            let activityNotifications = Task { @MainActor [events] in
                await BookLoomUserNotifications.schedule(events)
            }
            let membershipMetadataChanged = bindingsChanged
                || !authorization.reactivatedMemberIDs.isEmpty
                || !authorization.retiredAdminMemberIDs.isEmpty
            let acceptedCount = try? await service.fetchAcceptedParticipantCount(target: target)
            var saved = true
            if club.isAttachedToContext, club.shareIsActive {
                let participantCountChanged = acceptedCount.map { $0 != club.shareParticipantCount } ?? false
                if let acceptedCount, participantCountChanged {
                    club.shareParticipantCount = acceptedCount
                }
                if membershipMetadataChanged, club.isShareOwner {
                    club.advanceClubMetaUpdatedAt()
                }
                if membershipMetadataChanged || participantCountChanged {
                    let change = membershipMetadataChanged ? "member identity membership" : "participant-count update"
                    saved = saveOrLog(context, club: club, what: change)
                }
                if saved, membershipMetadataChanged, club.isShareOwner {
                    publishIfNeeded(
                        club,
                        context: context,
                        localMemberID: localMemberID,
                        localMemberName: localMemberName,
                        service: service,
                        isEnabled: isEnabled
                    )
                }
            }
            logger.info("Merged \(authorization.snapshots.count) authenticated member snapshot(s) for \(target.zoneName, privacy: .private)")
            // Finish scheduling before a completed background fetch permits suspension.
            await activityNotifications.value
            await reminderUpdate?.value
            guard saved else { return .failed(isAvailable: true) }
            return .refreshed(ownRemoteSnapshot: authorization.snapshots.first { $0.authorMemberID == localMemberID })
        } catch {
            context.rollbackFailedSave()
            recordRefreshFailure(error, for: target)
            logger.error("Member snapshot merge failed: \(CloudKitErrorDescriber.describe(error), privacy: .public)")
            return .failed(isAvailable: true)
        }
    }

    private static func deleteOrphanedClub(
        _ club: BookClub,
        in context: ModelContext,
        save: @MainActor (ModelContext) throws -> Void
    ) -> Bool {
        if context.insertedModelsArray.contains(where: { $0 === club }) {
            context.delete(club)
            return true
        }
        if context.hasChanges {
            // Keep unrelated edits out of this transaction. In particular, a
            // failed delete must not be left for the caller's autosave.
            let isolated = ModelContext(context.container)
            isolated.autosaveEnabled = false
            let clubID = club.persistentModelID
            let descriptor = FetchDescriptor<BookClub>(predicate: #Predicate { $0.persistentModelID == clubID })
            do {
                if let orphan = try isolated.fetch(descriptor).first {
                    isolated.delete(orphan)
                    guard saveOrLog(isolated, club: club, what: "orphan-club delete", save: save) else {
                        return false
                    }
                }
                // Retire the already-removed row in the caller's live graph.
                context.delete(club)
                return true
            } catch {
                recordRefreshFailure(error, for: MemberSnapshotSyncTarget(club))
                logger.error("Failed to fetch shared club for orphan deletion: \(error.localizedDescription, privacy: .public)")
                return false
            }
        }

        context.delete(club)
        return saveOrLog(context, club: club, what: "orphan-club delete", save: save)
    }

    /// While a write is still unpublished, its publish failure stays visible.
    private static func recordRefreshFailure(_ error: Error, for target: MemberSnapshotSyncTarget) {
        guard !PendingPublishStore.contains(target.zoneName) else { return }
        SharedClubSyncStatus.shared.recordFailure(
            zoneName: target.zoneName,
            operation: .refresh,
            error: error,
            isShareOwner: target.isShareOwner
        )
    }

    @discardableResult
    static func waitForPendingPublishes(zoneName: String) async -> Bool {
        // Another publish can start before this caller resumes, so look again.
        var succeeded = true
        while let publish = activePublishes[zoneName] {
            succeeded = await publish.value
        }
        return succeeded
    }

    static func refreshIfNeeded(
        _ clubs: [BookClub],
        context: ModelContext,
        localMemberID: String,
        localMemberName: String
    ) async {
        combineDuplicatesIfPossible(in: context)
        for club in clubs where club.isAttachedToContext && club.shareIsActive {
            await refreshIfNeeded(club, context: context, localMemberID: localMemberID, localMemberName: localMemberName)
        }
    }

    static func synchronizeIfNeeded(
        _ club: BookClub,
        context: ModelContext,
        localMemberID: String,
        localMemberName: String,
        service: any MemberSnapshotSyncing = CloudKitSharingService.shared,
        isEnabled: Bool = Features.cloudKitSharing
    ) async {
        guard isEnabled, club.isAttachedToContext, club.shareIsActive else { return }
        let zoneName = club.cloudZoneName
        if let activeRefresh = activeRefreshes[zoneName] {
            _ = await activeRefresh.value
        }
        let result = await refreshResult(
            club,
            context: context,
            localMemberID: localMemberID,
            localMemberName: localMemberName,
            service: service,
            isEnabled: isEnabled,
            publishInitialOwnerSnapshot: true
        )
        // A club can remain available after an unsuccessful read. Require a
        // completed merge before publishing metadata and adopted overrides.
        guard case let .refreshed(ownRemoteSnapshot) = result,
              club.isAttachedToContext, club.shareIsActive else { return }
        // An upload that changes nothing still pushes every member's devices
        // into a full refresh.
        func remoteIsCurrent() -> Bool {
            guard let ownRemoteSnapshot else { return false }
            // Publishing also does this cleanup, so a skipped one still must.
            if CoverDataCleanup.clearPersistedCoverData(in: club) {
                saveOrLog(context, club: club, what: "cover-data cleanup")
            }
            return MemberShareSnapshotStore.snapshot(
                from: club,
                context: context,
                authorMemberID: localMemberID,
                authorName: localMemberName,
                includeClubMeta: club.isShareOwner
            ).hasSameContent(as: ownRemoteSnapshot)
        }
        if !PendingPublishStore.contains(zoneName), !remoteIsCurrent() {
            publishIfNeeded(
                club,
                context: context,
                localMemberID: localMemberID,
                localMemberName: localMemberName,
                service: service,
                isEnabled: isEnabled
            )
        }
        await waitForPendingPublishes(zoneName: zoneName)
    }

    static func synchronizeIfNeeded(
        _ clubs: [BookClub],
        context: ModelContext,
        localMemberID: String,
        localMemberName: String
    ) async {
        for club in clubs where club.shareIsActive {
            await synchronizeIfNeeded(club, context: context, localMemberID: localMemberID, localMemberName: localMemberName)
        }
    }

    static func synchronizeSharedClubs(
        in context: ModelContext,
        localMemberID: String,
        localMemberName: String
    ) async {
        combineDuplicatesIfPossible(in: context, includingItems: true)
        do {
            let clubs = try context.fetch(FetchDescriptor<BookClub>())
            await synchronizeIfNeeded(clubs, context: context, localMemberID: localMemberID, localMemberName: localMemberName)
        } catch {
            logger.error("Failed to fetch shared clubs for synchronization: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Combines repeated rows for the same club. A club that is being left or
    /// deleted is skipped, because that flow still holds its row.
    static func combineDuplicateClubs(in context: ModelContext) throws {
        try DuplicateRowCombiner.combineClubs(in: context, excludingZones: Set(activeCleanups.keys))
    }

    /// A failure leaves the copies for the next attempt, so syncing can go on.
    /// `includingItems` also covers clubs that no refresh will reach, such as
    /// when offline or after sharing stopped.
    static func combineDuplicatesIfPossible(in context: ModelContext, includingItems: Bool = false) {
        do {
            try combineDuplicateClubs(in: context)
            guard includingItems else { return }
            for club in try context.fetch(FetchDescriptor<BookClub>()) {
                try DuplicateRowCombiner.combineItems(in: club, context: context)
            }
        } catch {
            logger.error("Failed to combine duplicate rows: \(error.localizedDescription, privacy: .public)")
        }
    }

    static func cancelQueuedPublishes(for targets: [ClubCleanupTarget]) {
        for target in targets {
            queuedPublishes.removeValue(forKey: target.zoneName)
        }
    }

    static func cleanupBeforeDeleteThrowing(
        _ target: ClubCleanupTarget,
        localMemberID: String,
        isEnabled: Bool = Features.cloudKitSharing,
        deleteSharedZone: @MainActor (String) async throws -> Void = {
            try await CloudKitSharingService.shared.deleteSharedZone(zoneName: $0)
        },
        leaveShare: @MainActor (String, String?, Set<String>) async throws -> Void = {
            try await CloudKitSharingService.shared.leaveShare(zoneName: $0, ownerUserRecordName: $1, memberIDs: $2)
        }
    ) async throws {
        let zoneName = target.zoneName
        // Block new publishes across both awaits, including retries from a
        // concurrent refresh. The zone stays blocked if another cleanup is running.
        activeCleanups[zoneName, default: 0] += 1
        defer {
            activeCleanups[zoneName, default: 0] -= 1
            if activeCleanups[zoneName] == 0 {
                activeCleanups.removeValue(forKey: zoneName)
            }
        }
        queuedPublishes.removeValue(forKey: zoneName)
        await waitForPendingPublishes(zoneName: zoneName)

        if isEnabled, target.shareIsActive {
            do {
                if target.isOwner {
                    try await deleteSharedZone(zoneName)
                } else {
                    try await leaveShare(zoneName, target.ownerUserRecordName, target.memberIDs.union([localMemberID]))
                }
            } catch {
                guard CKZoneAvailability.confirmsRemoval(error) else { throw error }
                logger.info("CloudKit already confirms \(target.clubName, privacy: .private) is unavailable")
            }
        }

        // Clear local retry state only after CloudKit cleanup succeeded (or
        // confirmed the zone was already gone). A failed leave/delete keeps
        // the complete local club available for the user to retry.
        clearLocalZoneSyncState(zoneName: zoneName)
    }

    static func clearLocalZoneSyncState(zoneName: String, defaults: UserDefaults = .standard) {
        queuedPublishes.removeValue(forKey: zoneName)
        SharedClubSyncStatus.shared.clearFailure(zoneName: zoneName)
        ZoneOverrideStores.clearAll(forZone: zoneName, defaults: defaults)
        PendingPublishStore.remove(zoneName, defaults: defaults)
    }

    /// A club deleted or left on another device only loses its mirrored
    /// SwiftData rows here. Drop what this device keeps for it outside the store.
    /// Returns the queued reminder removal, or nil when nothing may be removed.
    @discardableResult
    static func sweepDeletedClubState(
        presentation: ModelBootstrap.Presentation,
        sampleDataEnabled: Bool,
        fetchClubZones: () throws -> Set<String>,
        defaults: UserDefaults = .standard,
        notifications: MeetingReminderNotifications = .system
    ) -> Task<Void, Never>? {
        // Neither store holds the person's clubs, so everything would look deleted.
        guard presentation != .recovery, !sampleDataEnabled else { return nil }
        let localZones: Set<String>
        do {
            localZones = try fetchClubZones()
        } catch {
            logger.error("Skipped deleted-club cleanup: \(error.localizedDescription, privacy: .private)")
            return nil
        }
        // Signing out of iCloud also empties the rows; keep edits not yet sent.
        for zoneName in ZoneOverrideStores.storedZones(defaults: defaults).subtracting(localZones)
        where !PendingPublishStore.contains(zoneName, defaults: defaults) {
            clearLocalZoneSyncState(zoneName: zoneName, defaults: defaults)
        }
        return MeetingReminderScheduler.removeOrphanedReminders(
            keepingZones: localZones, using: notifications, defaults: defaults
        )
    }

    static func pendingStoppedZones(defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.stringArray(forKey: pendingStoppedZonesKey) ?? [])
    }

    static func recordStoppedZone(_ zoneName: String, defaults: UserDefaults = .standard) {
        guard !zoneName.isEmpty else { return }
        var zones = pendingStoppedZones(defaults: defaults)
        zones.insert(zoneName)
        defaults.set(zones.sorted(), forKey: pendingStoppedZonesKey)
    }

    static func cancelStoppedZoneCleanup(_ zoneName: String, defaults: UserDefaults = .standard) {
        var zones = pendingStoppedZones(defaults: defaults)
        guard zones.remove(zoneName) != nil else { return }
        if zones.isEmpty {
            defaults.removeObject(forKey: pendingStoppedZonesKey)
        } else {
            defaults.set(zones.sorted(), forKey: pendingStoppedZonesKey)
        }
    }

    /// Complete pending cleanup before reusing the stable zone. A transient
    /// deletion failure must not expose the stopped share's records again.
    static func withShareCreation<T>(
        zoneName: String,
        context: ModelContext,
        defaults: UserDefaults = .standard,
        deleteZone: @escaping @MainActor (String) async throws -> Void = { try await CloudKitSharingService.shared.deleteStoppedSharedZone(zoneName: $0) },
        create: @MainActor () async throws -> T
    ) async throws -> T {
        try await deleteStoppedZoneIfNeeded(
            zoneName: zoneName,
            context: context,
            defaults: defaults,
            deleteZone: deleteZone
        )
        guard !pendingStoppedZones(defaults: defaults).contains(zoneName) else {
            throw SharingError.stoppedZoneCleanupPending
        }

        shareCreations[zoneName, default: 0] += 1
        defer {
            shareCreations[zoneName, default: 0] -= 1
            if shareCreations[zoneName] == 0 { shareCreations.removeValue(forKey: zoneName) }
        }
        return try await create()
    }

    static func deleteStoppedZoneIfNeeded(
        zoneName: String,
        context: ModelContext,
        defaults: UserDefaults = .standard,
        hasRemoteShare: @escaping @MainActor (String) async throws -> Bool = { try await CloudKitSharingService.shared.stoppedZoneHasRemoteShare(zoneName: $0) },
        deleteZone: @escaping @MainActor (String) async throws -> Void = { try await CloudKitSharingService.shared.deleteStoppedSharedZone(zoneName: $0) }
    ) async throws {
        if let deletion = stoppedZoneDeletions[zoneName] {
            return try await deletion.value
        }
        guard pendingStoppedZones(defaults: defaults).contains(zoneName),
              shareCreations[zoneName] == nil else { return }

        let deletion = Task { @MainActor in
            defer { stoppedZoneDeletions.removeValue(forKey: zoneName) }
            await waitForPendingPublishes(zoneName: zoneName)
            _ = await activeRefreshes[zoneName]?.value
            guard pendingStoppedZones(defaults: defaults).contains(zoneName) else { return }
            let activeClub = FetchDescriptor<BookClub>(predicate: #Predicate {
                $0.cloudZoneName == zoneName && $0.shareIsActive
            })
            if try context.fetchCount(activeClub) != 0 {
                // Stop Sharing can reach iCloud before the local save. A live
                // share cancels cleanup. Only confirmed absence repairs that
                // interrupted local stop, and only for owner rows.
                if try await hasRemoteShare(zoneName) {
                    cancelStoppedZoneCleanup(zoneName, defaults: defaults)
                    return
                }
                guard pendingStoppedZones(defaults: defaults).contains(zoneName) else { return }
                let clubs = try context.fetch(activeClub)
                guard clubs.allSatisfy(\.isOwner) else { return }
                for club in clubs {
                    try ClubSharingState.recordStoppedSharing(for: club, context: context, defaults: defaults)
                }
            }
            clearLocalZoneSyncState(zoneName: zoneName)
            do {
                try await deleteZone(zoneName)
            } catch {
                guard CKZoneAvailability.confirmsRemoval(error) else { throw error }
            }
            cancelStoppedZoneCleanup(zoneName, defaults: defaults)
        }
        stoppedZoneDeletions[zoneName] = deletion
        try await deletion.value
    }

    static func retryPendingStoppedZones(
        context: ModelContext,
        defaults: UserDefaults = .standard,
        hasRemoteShare: @escaping @MainActor (String) async throws -> Bool = { try await CloudKitSharingService.shared.stoppedZoneHasRemoteShare(zoneName: $0) },
        deleteZone: @escaping @MainActor (String) async throws -> Void = { try await CloudKitSharingService.shared.deleteStoppedSharedZone(zoneName: $0) }
    ) async throws {
        var firstFailure: Error?
        for zoneName in pendingStoppedZones(defaults: defaults).sorted() {
            do {
                try await deleteStoppedZoneIfNeeded(
                    zoneName: zoneName, context: context, defaults: defaults,
                    hasRemoteShare: hasRemoteShare, deleteZone: deleteZone
                )
            } catch {
                if firstFailure == nil { firstFailure = error }
            }
        }
        if let firstFailure { throw firstFailure }
    }
}

struct ClubCleanupTarget: Codable, Equatable, Sendable {
    let zoneName: String
    let clubName: String
    let ownerUserRecordName: String?
    let shareIsActive: Bool
    /// Every device identity of the local person, captured while the club is
    /// still live so a leave (or a later retry) can delete all their snapshots.
    let memberIDs: Set<String>

    var isOwner: Bool { ownerUserRecordName == nil }

    @MainActor
    init(_ club: BookClub, localMemberID: String) {
        zoneName = club.cloudZoneName
        clubName = club.name
        ownerUserRecordName = club.ownerUserRecordName
        shareIsActive = club.shareIsActive
        memberIDs = club.relatedMemberIDs(to: localMemberID)
            .union(localMemberID.isEmpty ? [] : [localMemberID])
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        zoneName = try container.decode(String.self, forKey: .zoneName)
        clubName = try container.decode(String.self, forKey: .clubName)
        ownerUserRecordName = try container.decodeIfPresent(String.self, forKey: .ownerUserRecordName)
        shareIsActive = try container.decode(Bool.self, forKey: .shareIsActive)
        // Pending cleanups persisted by earlier builds have no member IDs.
        memberIDs = try container.decodeIfPresent(Set<String>.self, forKey: .memberIDs) ?? []
    }
}

@MainActor
struct ClubAdminSideEffects {
    let cleanupClub: @MainActor (ClubCleanupTarget, String) async throws -> Void
    let revokeMember: @MainActor (BookClub, Set<String>) async throws -> Void
    var removeClubReminders: @MainActor (String, [String]) -> Void = MeetingReminderScheduler.removeClubReminders

    static let production = ClubAdminSideEffects(
        cleanupClub: { target, memberID in
            try await SharedClubSync.cleanupBeforeDeleteThrowing(target, localMemberID: memberID)
        },
        revokeMember: { club, memberIDs in
            try await CloudKitSharingService.shared.removeMemberSnapshots(for: club, memberIDs: memberIDs)
        }
    )
}

/// Orchestrates the multi-step club-administration workflows that previously
/// lived inline in `ClubManagementView` (delete/leave, remove member, toggle
/// admin, creator backfill). Each method chains a local SwiftData mutation with
/// the matching CloudKit + sync calls and surfaces failures to the caller
/// instead of swallowing them, so the view can alert on a failed save rather
/// than dismissing over a club that's still in the store.
@MainActor
enum ClubAdminService {
    private static let logger = Logger(subsystem: "net.shadowpuppet.BookLoom", category: "ClubAdminService")

    /// Delete (owner) or leave (participant) a club only after CloudKit has
    /// confirmed the destructive operation. A remote failure preserves the
    /// complete local row and throws so the UI can offer a safe retry.
    /// While another row holds the same club, only this row is removed: leaving
    /// or deleting the share would take the other one's club with it.
    static func deleteClub(
        _ club: BookClub,
        context: ModelContext,
        localMemberID: String,
        activeClubStore: ActiveClubStore,
        sideEffects: ClubAdminSideEffects = .production,
        save: (() throws -> Void)? = nil
    ) async throws {
        guard club.isAttachedToContext else { return }
        if let kept = try DuplicateRowCombiner.removeCopy(club, context: context, save: save) {
            // Both rows may have held a copy of the same book or meeting.
            do {
                try DuplicateRowCombiner.combineItems(in: kept, context: context)
            } catch {
                logger.error("Failed to combine duplicate rows: \(error.localizedDescription, privacy: .public)")
            }
            return
        }
        let zoneName = club.cloudZoneName
        func clearActiveClubIfSelected() {
            if activeClubStore.activeClubZoneName == zoneName {
                activeClubStore.clearActiveClub()
            }
        }
        try await sideEffects.cleanupClub(ClubCleanupTarget(club, localMemberID: localMemberID), localMemberID)
        guard club.isAttachedToContext else {
            clearActiveClubIfSelected()
            return
        }
        let coverURLs = club.submissions?.map(\.coverURL) ?? []
        let reminderMarkers = MeetingReminderScheduler.cancellationMarkers(
            for: club.meetings ?? [], discardingAmbiguousLegacy: true
        )
        context.delete(club)
        try context.saveOrRollback(save)
        sideEffects.removeClubReminders(zoneName, reminderMarkers)
        BookCoverCache.pruneUnreferencedManualCovers(previously: coverURLs, in: context)
        clearActiveClubIfSelected()
    }

    /// Owner-only: revoke the participant's CloudKit access first, then commit
    /// the local removal tombstones for every device ID bound to that person.
    static func removeMember(
        _ memberID: String,
        from club: BookClub,
        context: ModelContext,
        localMemberID: String,
        localMemberName: String,
        sideEffects: ClubAdminSideEffects = .production,
        save: (() throws -> Void)? = nil
    ) async throws {
        guard club.isAttachedToContext else { return }
        let relatedMemberIDs = club.relatedMemberIDs(to: memberID)
        guard club.isOwner,
              !memberID.isEmpty,
              !relatedMemberIDs.contains(club.creatorMemberID) else { return }
        if club.shareIsActive {
            try await sideEffects.revokeMember(club, relatedMemberIDs)
        }
        guard club.isAttachedToContext else { return }
        club.removeMembers(memberIDs: relatedMemberIDs)
        club.advanceClubMetaUpdatedAt()
        try SharedClubSync.saveAndPublish(
            context: context,
            club: club,
            localMemberID: localMemberID,
            localMemberName: localMemberName,
            save: save
        )
        // With the revoked snapshots gone, reconcile immediately so the
        // removed person's activity rows clear from the owner's current UI.
        // Transient refresh failures remain visible through sync status and
        // retry automatically; membership itself is already safely revoked.
        _ = await SharedClubSync.refreshIfNeeded(
            club,
            context: context,
            localMemberID: localMemberID,
            localMemberName: localMemberName
        )
    }

    /// Owner-only: grant/revoke admin status for a member and publish the
    /// updated `ClubMeta`.
    static func setAdmin(
        _ isAdmin: Bool,
        memberID: String,
        in club: BookClub,
        context: ModelContext,
        localMemberID: String,
        localMemberName: String,
        save: (() throws -> Void)? = nil
    ) throws {
        guard club.isAttachedToContext, club.isOwner else { return }
        club.setAdmin(isAdmin, memberID: memberID)
        club.advanceClubMetaUpdatedAt()
        try SharedClubSync.saveAndPublish(
            context: context,
            club: club,
            localMemberID: localMemberID,
            localMemberName: localMemberName,
            save: save
        )
    }

    /// Rename the club (admin-only) and publish. Returns `true` if a rename was
    /// applied, `false` if the inputs were a no-op or the caller lacks rights.
    static func rename(
        _ club: BookClub,
        to proposedName: String,
        context: ModelContext,
        localMemberID: String,
        localMemberName: String,
        save: (() throws -> Void)? = nil
    ) throws -> Bool {
        guard club.isAttachedToContext,
              club.isOwner || club.isAdmin(memberID: localMemberID),
              let trimmed = proposedName.trimmedOrNil,
              trimmed != club.name else { return false }
        club.name = trimmed
        if club.isOwner {
            club.clearPendingNameProposal()
            club.clearLastAdoptedNameProposal()
            club.advanceNameUpdatedAt()
            club.advanceClubMetaUpdatedAt()
        } else {
            if club.pendingNameProposalBaseUpdatedAt == nil,
               let knownOwnerVersion = club.ownerPublishedNameUpdatedAt {
                club.pendingNameProposalBaseUpdatedAt = knownOwnerVersion
            }
            club.pendingNameProposalName = trimmed
            let previousDraftAt = club.pendingNameProposalUpdatedAt ?? .distantPast
            club.pendingNameProposalUpdatedAt = max(Date.now, previousDraftAt.addingTimeInterval(0.001))
        }
        try SharedClubSync.saveAndPublish(
            context: context,
            club: club,
            localMemberID: localMemberID,
            localMemberName: localMemberName,
            save: save
        )
        return true
    }

    /// Backfill the creator on legacy clubs where the field was never set. Safe
    /// because only the local CKShare owner can have created the club. Logs on
    /// save failure rather than throwing — it runs from `.task` and a miss just
    /// retries on next open.
    static func backfillCreatorIfNeeded(
        _ club: BookClub,
        context: ModelContext,
        localMemberID: String,
        save: (() throws -> Void)? = nil
    ) {
        guard club.isAttachedToContext,
              club.creatorMemberID.isEmpty,
              club.isOwner,
              !localMemberID.isEmpty
        else { return }
        club.creatorMemberID = localMemberID
        club.advanceClubMetaUpdatedAt()
        do {
            try context.saveOrRollback(save)
        } catch {
            logger.error("Failed to backfill creator: \(error.localizedDescription, privacy: .public)")
        }
    }
}

extension SharedClubSync {
    enum WrapDelivery {
        case published, queued, unavailable
    }

    /// Save the exact preview before publishing. Retries reuse the edition so
    /// ordinary sync and a manual retry cannot generate duplicate alerts.
    static func sendWrap(
        _ wrap: BookLoomWrap,
        to club: BookClub,
        context: ModelContext,
        localMemberID: String,
        localMemberName: String,
        service: any MemberSnapshotSyncing = CloudKitSharingService.shared,
        isEnabled: Bool = Features.cloudKitSharing
    ) async throws -> WrapDelivery {
        guard isEnabled, club.isShareOwner, club.modelContext === context,
              !localMemberID.isEmpty, wrap.hasActivity else { return .unavailable }
        let zone = club.cloudZoneName
        let original = club.publishedWrapData
        if club.publishedWrap?.wrap != wrap {
            let edition = PublishedWrap(wrap: wrap, publishedAt: .now)
            club.publishedWrapData = try JSONEncoder().encode(edition)
        }
        do {
            try context.save()
        } catch {
            club.publishedWrapData = original
            throw error
        }
        publishIfNeeded(
            club, context: context, localMemberID: localMemberID, localMemberName: localMemberName,
            service: service, isEnabled: isEnabled
        )
        let success = await waitForPendingPublishes(zoneName: zone)
        guard club.modelContext != nil, club.isShareOwner, club.publishedWrap?.wrap == wrap else { return .unavailable }
        return success ? .published : .queued
    }
}

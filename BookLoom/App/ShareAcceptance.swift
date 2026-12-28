import Foundation
import CloudKit
import Observation
import SwiftData
import SwiftUI
import os

struct ShareAcceptanceOutcome: Equatable, Sendable {
    let clubName: String
    /// True when CloudKit accepted the invitation and the local club row was
    /// created, while the shared zone or owner snapshot is still syncing.
    let awaitingInitialSync: Bool

    init(clubName: String, awaitingInitialSync: Bool = false) {
        self.clubName = clubName
        self.awaitingInitialSync = awaitingInitialSync
    }
}

enum ShareAcceptanceState: Equatable {
    case idle
    case accepting
    case succeeded(clubName: String, awaitingInitialSync: Bool)
    case failed(message: String, retryable: Bool)

    var alertTitle: String {
        switch self {
        case .succeeded:
            "Book Club Joined"
        case .failed:
            "Couldn’t Join Book Club"
        case .idle, .accepting:
            ""
        }
    }

    var alertMessage: String {
        switch self {
        case .succeeded(let clubName, let awaitingInitialSync):
            if awaitingInitialSync {
                "You’ve joined \(clubName). Its books and club activity are still syncing from iCloud and will appear automatically."
            } else {
                "You’re now a member of \(clubName)."
            }
        case .failed(let message, _):
            message
        case .idle, .accepting:
            ""
        }
    }
}

/// Serializes incoming share imports and keeps the active payload available
/// until it succeeds or the user explicitly dismisses it.
@MainActor
@Observable
final class ShareAcceptanceQueue<Payload> {
    typealias Operation = @MainActor (Payload) async throws -> ShareAcceptanceOutcome

    private struct PendingShare {
        let id: String
        let payload: Payload
    }

    private(set) var state: ShareAcceptanceState = .idle
    private(set) var pendingCount = 0

    private let identifier: (Payload) -> String
    private var operation: Operation?
    private var pending: [PendingShare] = []
    private var activeOperation: Task<Void, Never>?
    /// Retains the just-completed ID until its success alert is acknowledged,
    /// closing the callback race without blocking a later, legitimate rejoin.
    private var succeededID: String?

    init(identifier: @escaping (Payload) -> String) {
        self.identifier = identifier
    }

    func configure(operation: @escaping Operation) {
        self.operation = operation
        startIfPossible()
    }

    /// Pause new imports while keeping the pending callbacks for onboarding.
    func suspend() {
        operation = nil
    }

    @discardableResult
    func enqueue(_ payload: Payload) -> Bool {
        let id = identifier(payload)
        guard succeededID != id, !pending.contains(where: { $0.id == id }) else {
            return false
        }

        pending.append(PendingShare(id: id, payload: payload))
        pendingCount = pending.count
        startIfPossible()
        return true
    }

    func retry() {
        guard case .failed(_, true) = state else { return }
        state = .idle
        startIfPossible()
    }

    func dismiss() {
        switch state {
        case .failed:
            settleCurrent()
            state = .idle
            startIfPossible()
        case .succeeded:
            succeededID = nil
            state = .idle
            startIfPossible()
        case .idle, .accepting:
            break
        }
    }

    /// SwiftUI may update an alert binding before or after invoking its button
    /// action. Defer dismissal and only apply it if the action did not already
    /// move the queue to a new state.
    func dismissAlert(ifUnchangedFrom presentedState: ShareAcceptanceState) {
        guard state == presentedState else { return }
        dismiss()
    }

    /// Wait for the share currently being imported. App startup uses this
    /// before restoring already-accepted shared zones so both paths never
    /// mutate the same SwiftData context concurrently.
    func waitForActiveOperation() async {
        while let activeOperation {
            await activeOperation.value
        }
    }

    private func startIfPossible() {
        guard state == .idle,
              let operation,
              let current = pending.first else {
            return
        }

        state = .accepting
        activeOperation = Task { @MainActor [weak self] in
            defer { self?.activeOperation = nil }
            do {
                let outcome = try await operation(current.payload)
                guard let self, self.pending.first?.id == current.id else { return }
                self.succeededID = current.id
                self.removeCurrent()
                self.state = .succeeded(
                    clubName: outcome.clubName,
                    awaitingInitialSync: outcome.awaitingInitialSync
                )
            } catch {
                guard let self, self.pending.first?.id == current.id else { return }
                self.state = .failed(
                    message: ShareAcceptance.failureMessage(for: error),
                    retryable: ShareAcceptance.isRetryable(error)
                )
            }
        }
    }

    private func settleCurrent() {
        removeCurrent()
    }

    private func removeCurrent() {
        guard !pending.isEmpty else { return }
        pending.removeFirst()
        pendingCount = pending.count
    }
}

/// Magic strings used when iOS/macOS deliver a CKShare invite via NSUserActivity.
/// These constants are NOT exposed by Apple's SDK — older sample code references
/// `CKShare.Metadata.activityType` which doesn't exist. Hardcode them.
enum ShareAcceptance {
    static let activityType = "com.apple.CloudKit.ShareMetadata"
    static let metadataKey = "CKShareMetadata"

    private static let logger = Logger(subsystem: "net.shadowpuppet.BookLoom", category: "ShareAccept")

    /// Extract metadata from a `NSUserActivity` payload (used by SwiftUI's
    /// `onContinueUserActivity` modifier).
    static func metadata(from activity: NSUserActivity) -> CKShare.Metadata? {
        activity.userInfo?[metadataKey] as? CKShare.Metadata
    }

    static func identifier(for metadata: CKShare.Metadata) -> String {
        let id = metadata.share.recordID
        return "\(id.zoneID.ownerName)|\(id.zoneID.zoneName)|\(id.recordName)"
    }

    static func failureMessage(for error: Error) -> String {
        if let sharingError = error as? SharingError {
            return sharingError.errorDescription ?? genericFailureMessage
        }

        switch classify(error) {
        case .notAuthenticated:
            #if os(macOS)
            return "Sign in to iCloud in System Settings, then try joining the book club again."
            #else
            return "Sign in to iCloud in Settings, then try joining the book club again."
            #endif
        case .accountTemporarilyUnavailable:
            return "iCloud is temporarily unavailable. Check that iCloud Drive is enabled, then try again."
        case .networkUnavailable:
            return networkFailureMessage
        case .serviceBusy:
            return "iCloud is busy right now. Wait a moment, then try joining the book club again."
        case .invitationExpired:
            return expiredInvitationMessage
        case .unknown:
            return genericFailureMessage
        }
    }

    static func isRetryable(_ error: Error) -> Bool {
        if let sharingError = error as? SharingError {
            switch sharingError {
            case .featureDisabled, .shareAccessRemoved, .conflictingLocalClub:
                return false
            default:
                break
            }
        }
        return classify(error) != .invitationExpired
    }

    private enum FailureKind: Equatable {
        case notAuthenticated
        case accountTemporarilyUnavailable
        case networkUnavailable
        case serviceBusy
        case invitationExpired
        case unknown
    }

    /// Explicit precedence keeps a mixed batch failure's message consistent
    /// with its retryability, regardless of dictionary iteration order. A
    /// transient item error takes priority over a terminal error from another
    /// item, so retrying the invitation is not blocked by an unrelated record.
    private static func classify(_ error: Error) -> FailureKind {
        let candidates = expandedErrors(error)
        if candidates.contains(where: isNotAuthenticatedError) { return .notAuthenticated }
        if candidates.contains(where: isAccountTemporarilyUnavailableError) { return .accountTemporarilyUnavailable }
        if candidates.contains(where: isNetworkFailure) { return .networkUnavailable }
        if candidates.contains(where: isServiceBusyError) { return .serviceBusy }
        if confirmsExpiredInvitation(error) { return .invitationExpired }
        return .unknown
    }

    private static func confirmsExpiredInvitation(_ error: Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == CKErrorDomain else { return false }
        switch nsError.code {
        case CKError.permissionFailure.rawValue, CKError.unknownItem.rawValue,
             CKError.zoneNotFound.rawValue, CKError.userDeletedZone.rawValue:
            return true
        default:
            // A terminal error on one record does not establish that another
            // record's unexplained failure also expired the invitation.
            guard let partials = nsError.userInfo[CKPartialErrorsByItemIDKey] as? [AnyHashable: Error],
                  !partials.isEmpty else { return false }
            return partials.values.allSatisfy(confirmsExpiredInvitation)
        }
    }

    private static func isServiceBusyError(_ error: Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == CKErrorDomain else { return false }
        return [
            CKError.requestRateLimited.rawValue,
            CKError.serviceUnavailable.rawValue,
            CKError.zoneBusy.rawValue
        ].contains(nsError.code)
    }

    private static func isNotAuthenticatedError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == CKErrorDomain && nsError.code == CKError.notAuthenticated.rawValue
    }

    private static func isAccountTemporarilyUnavailableError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == CKErrorDomain && nsError.code == CKError.accountTemporarilyUnavailable.rawValue
    }

    private static func isNetworkFailure(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == CKErrorDomain {
            return nsError.code == CKError.networkUnavailable.rawValue || nsError.code == CKError.networkFailure.rawValue
        }
        guard nsError.domain == NSURLErrorDomain else { return false }
        return [
            NSURLErrorNotConnectedToInternet,
            NSURLErrorNetworkConnectionLost,
            NSURLErrorCannotFindHost,
            NSURLErrorCannotConnectToHost,
            NSURLErrorDNSLookupFailed,
            NSURLErrorTimedOut
        ].contains(nsError.code)
    }

    private static let networkFailureMessage =
        "BookLoom couldn’t reach iCloud. Check your internet connection, then try again."
    private static let expiredInvitationMessage =
        "This invitation no longer grants access to the book club. Ask its owner for a new invitation."

    /// CloudKit batch failures wrap item errors in `CKPartialErrorsByItemIDKey`.
    /// Keep the outer error first, then inspect nested item errors in turn.
    private static func expandedErrors(_ error: Error) -> [Error] {
        let nsError = error as NSError
        let nested = (nsError.userInfo[CKPartialErrorsByItemIDKey] as? [AnyHashable: Error])?
            .values.flatMap { expandedErrors($0) } ?? []
        return [error] + nested
    }

    private static let genericFailureMessage =
        "BookLoom couldn’t join this book club. Try again, or ask the club owner for a new invitation if the problem continues."

    /// Accept an incoming CKShare and insert a local `BookClub` row that
    /// represents the joined club. Idempotent — re-accepting the same share
    /// for an already-joined club won't duplicate the row.
    @MainActor
    static func handleAccept(
        metadata: CKShare.Metadata,
        context: ModelContext,
        localMemberID: String,
        localMemberName: String
    ) async throws -> ShareAcceptanceOutcome {
        guard Features.cloudKitSharing else {
            throw SharingError.featureDisabled
        }
        let info = try await CloudKitSharingService.shared.acceptShare(metadata: metadata)

        return try await importAcceptedShare(
            info,
            context: context,
            localMemberID: localMemberID,
            localMemberName: localMemberName
        )
    }

    /// Rehydrates a share that CloudKit already accepted before the app was
    /// deleted or its local SwiftData store was rebuilt. This deliberately
    /// shares the import path with a new invitation so restoration remains
    /// idempotent and still passes every snapshot through authorization.
    @MainActor
    static func restoreAcceptedShare(
        _ info: AcceptedShareInfo,
        context: ModelContext,
        localMemberID: String,
        localMemberName: String,
        mayImport: () -> Bool
    ) async throws -> ShareAcceptanceOutcome {
        guard Features.cloudKitSharing else {
            throw SharingError.featureDisabled
        }
        return try await importAcceptedShare(
            info,
            context: context,
            localMemberID: localMemberID,
            localMemberName: localMemberName,
            mayImport: mayImport
        )
    }

    @MainActor
    static func importAcceptedShare(
        _ info: AcceptedShareInfo,
        context: ModelContext,
        localMemberID: String,
        localMemberName: String,
        save: (() throws -> Void)? = nil,
        mayImport: () -> Bool = { true }
    ) async throws -> ShareAcceptanceOutcome {

        let zoneName = info.zoneName
        // A re-accept must not merge under an in-flight publish. Wait before
        // the lookup so a club deleted meanwhile is never held across it.
        await SharedClubSync.waitForPendingPublishes(zoneName: zoneName)
        guard mayImport() else { throw CancellationError() }
        try SharedClubSync.combineDuplicateClubs(in: context)
        let descriptor = FetchDescriptor<BookClub>(
            predicate: #Predicate { $0.cloudZoneName == zoneName }
        )
        let zoneMatches = try context.fetch(descriptor)
        guard zoneMatches.allSatisfy({ $0.ownerUserRecordName == info.ownerUserRecordName }) else {
            logger.error("Refusing share accept for owner-scoped zone collision \(info.zoneName, privacy: .public)")
            throw SharingError.conflictingLocalClub
        }
        let joined: BookClub
        let importedInitialSync: Bool
        do {
            // Only an existing club can hold unpublished changes. Capture them
            // before the bindings below change, as a refresh does.
            var localSnapshot: MemberShareSnapshot?
            if let existingClub = zoneMatches.first {
                joined = existingClub
                try DuplicateRowCombiner.combineItems(in: existingClub, context: context)
                localSnapshot = MemberShareSnapshotStore.snapshot(
                    from: existingClub,
                    context: context,
                    authorMemberID: localMemberID,
                    authorName: localMemberName,
                    includeClubMeta: existingClub.isShareOwner
                )
                logger.info("↺ Share accept matched existing owner-scoped zone \(info.zoneName, privacy: .public)")
            } else {
                joined = BookClub(name: info.title)
                joined.cloudZoneName = info.zoneName
                joined.mirrorKey = MirrorKey.make()
                context.insert(joined)
            }

            joined.ownerUserRecordName = info.ownerUserRecordName
            joined.shareIsActive = true
            joined.shareAwaitingInitialSync = info.isMaterializing
            joined.shareParticipantCount = max(1, info.participantCount)
            let authorization = MemberSnapshotAuthorization.authorize(
                info.memberSnapshotBatch,
                existingBindings: joined.memberIdentityBindings,
                isShareOwner: false
            )
            let unlinkedMemberIDs = MemberShareSnapshotStore.unlinkedAuthorIDs(
                in: joined, context: context,
                authorizedBindings: authorization.bindings, localMemberID: localMemberID
            )
            joined.memberIdentityBindings = bindingsAfterAuthorization(
                existing: joined.memberIdentityBindings,
                authorization: authorization
            )

            if authorization.isTrustEstablished,
               authorization.rejectedRecordNames.isEmpty,
               !authorization.snapshots.isEmpty {
                joined.shareAwaitingInitialSync = false
                try MemberShareSnapshotStore.merge(
                    snapshots: authorization.snapshots,
                    localSnapshot: localSnapshot,
                    into: joined,
                    context: context,
                    localMemberID: localMemberID,
                    preservingMemberIDs: authorization.missingMemberIDs.union(unlinkedMemberIDs),
                    save: save
                )
                importedInitialSync = true
                logger.info("✅ Accepted share — imported '\(joined.name, privacy: .private)' from \(authorization.snapshots.count) authenticated member snapshot(s)")
            } else {
                try (save ?? { try context.save() })()
                importedInitialSync = false
                logger.info("✅ Accepted share — joined '\(info.title, privacy: .private)' (zone \(info.zoneName, privacy: .public)); waiting for the first authenticated sync")
            }
        } catch {
            context.rollbackFailedSave()
            throw error
        }

        // Publish the joining member's empty snapshot so the owner gets
        // a push notification announcing the new participant and a
        // record they can fetch.
        SharedClubSync.publishIfNeeded(
            joined,
            context: context,
            localMemberID: localMemberID,
            localMemberName: localMemberName
        )
        return ShareAcceptanceOutcome(
            clubName: joined.name,
            awaitingInitialSync: !importedInitialSync
        )
    }

    /// A just-accepted share may not have materialized its owner record yet.
    /// Preserve a previously authenticated map on re-accept instead of replacing
    /// it with the fail-closed empty result from an inconclusive fetch.
    static func bindingsAfterAuthorization(
        existing: [String: String],
        authorization: MemberSnapshotAuthorizationResult
    ) -> [String: String] {
        authorization.isTrustEstablished ? authorization.bindings : existing
    }
}

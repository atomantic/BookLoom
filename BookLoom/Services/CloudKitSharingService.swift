import Foundation
import CloudKit
import os
import SwiftData

struct MemberSnapshotQueryPage {
    let records: [Result<CKRecord, Error>]
    let hasMore: Bool
}

/// Narrow CloudKit query seam. Keeping pagination and per-record failures in
/// the result lets tests prove that an incomplete snapshot set is discarded.
@MainActor
protocol MemberSnapshotQuerying {
    func firstPage(recordType: String, zoneID: CKRecordZone.ID) async throws -> MemberSnapshotQueryPage
    func nextPage() async throws -> MemberSnapshotQueryPage
}

@MainActor
private final class CloudKitMemberSnapshotQuery: MemberSnapshotQuerying {
    let database: CKDatabase
    private var cursor: CKQueryOperation.Cursor?

    init(database: CKDatabase) {
        self.database = database
    }

    func firstPage(recordType: String, zoneID: CKRecordZone.ID) async throws -> MemberSnapshotQueryPage {
        let query = CKQuery(recordType: recordType, predicate: NSPredicate(value: true))
        let result = try await database.records(matching: query, inZoneWith: zoneID)
        cursor = result.queryCursor
        return MemberSnapshotQueryPage(
            records: result.matchResults.map(\.1),
            hasMore: cursor != nil
        )
    }

    func nextPage() async throws -> MemberSnapshotQueryPage {
        guard let cursor else {
            return MemberSnapshotQueryPage(records: [], hasMore: false)
        }
        let result = try await database.records(continuingMatchFrom: cursor)
        self.cursor = result.queryCursor
        return MemberSnapshotQueryPage(
            records: result.matchResults.map(\.1),
            hasMore: self.cursor != nil
        )
    }
}

/// What a club zone's share root says about sharing. A lookup that fails for any
/// reason other than confirmed absence has no state; it throws.
enum ShareRootState {
    case missingRoot
    /// The root exists, but CloudKit confirms no share covers it.
    case unshared
    case shared(root: CKRecord, share: CKRecord)
}

@MainActor
protocol MemberSnapshotSyncing: AnyObject {
    func publishMemberSnapshot(_ snapshot: MemberShareSnapshot, target: MemberSnapshotSyncTarget, localMemberID: String) async throws
    func fetchMemberSnapshotBatch(target: MemberSnapshotSyncTarget) async throws -> MemberSnapshotBatch
    func fetchAcceptedParticipantCount(target: MemberSnapshotSyncTarget) async throws -> Int
}

struct MemberSnapshotSyncTarget: Equatable {
    let zoneName: String
    let ownerUserRecordName: String?
    let isShareOwner: Bool
    let participantCount: Int

    var isOwner: Bool { ownerUserRecordName == nil }

    @MainActor
    init(_ club: BookClub) {
        zoneName = club.cloudZoneName
        ownerUserRecordName = club.ownerUserRecordName
        isShareOwner = club.isShareOwner
        participantCount = club.shareParticipantCount
    }
}

/// Owns the CKShare invite handshake AND the per-author snapshot read/write
/// loop. The collaboration model:
///
/// - The shared zone holds one `BookClubShareRoot` record per club, which is
///   the share anchor and carries the owner's club metadata (name, createdAt).
/// - Each participant (including the owner) writes one `MemberShareSnapshot`
///   record into the shared zone, named `MemberSnapshot-<memberID>`. That
///   record contains a JSON `MemberShareSnapshot` of *only* that member's
///   contributions (their own submissions, ratings, notes, votes, RSVPs, plus
///   any status overrides they performed).
/// - All clients fetch every `MemberShareSnapshot` record in the zone and
///   merge them locally — no participant ever writes another participant's
///   record, so there are no merge conflicts.
///
/// SwiftData (`cloudKitDatabase: .automatic`) still replicates the local
/// store across the user's own devices via their private CloudKit DB. The
/// CKShare layer is purely for cross-Apple-ID collaboration and now flows
/// bidirectionally.
///
/// ⚠️ This file references `CKContainer(identifier:)`, which traps at runtime
/// in signed builds if the container isn't registered on the developer portal
/// AND deployed to Production in CloudKit Console. All callers must check
/// `Features.cloudKitSharing` first. The singleton is fine to import — it only
/// touches the container lazily.
@MainActor
final class CloudKitSharingService: MemberSnapshotSyncing {
    static let shared = CloudKitSharingService()

    private static let logger = Logger(subsystem: "net.shadowpuppet.BookLoom", category: "CloudKitSharing")
    /// Custom record type for the share root. NEVER prefix with `_` — that's
    /// a CloudKit-reserved namespace and `modifyRecords` will reject it.
    static let rootRecordType = "BookClubShareRoot"
    static let memberSnapshotRecordType = "MemberShareSnapshot"
    private static let rootRecordName = "ShareRoot"
    private static let zoneNamePrefix = "BookClub-"
    private static let memberRecordPrefix = "MemberSnapshot-"
    private static let clubNameKey = "clubName"
    private static let clubCreatedAtKey = "clubCreatedAt"
    private static let snapshotDataKey = "snapshotData"
    private static let snapshotUpdatedAtKey = "snapshotUpdatedAt"
    private static let memberIDKey = "memberID"
    private static let memberNameKey = "memberName"
    /// Snapshot payload cap, held a comfortable margin below CloudKit's hard
    /// 1 MB (1024 * 1024) per-record limit so the encoded record — which also
    /// carries metadata fields and CloudKit's own overhead — stays under it.
    private static let maxSnapshotBytes = 900 * 1024
    /// CloudKit rejects a single modify request with more records than this.
    private static let maxRecordsPerModify = 400

    /// Lazy so we never construct a CKContainer until a code path that has
    /// already passed the `Features.cloudKitSharing` gate calls a method.
    private lazy var container = CKContainer(identifier: BookLoomCloudKit.containerIdentifier)
    private var privateDB: CKDatabase { container.privateCloudDatabase }
    private var sharedDB: CKDatabase { container.sharedCloudDatabase }

    private let queryFactory: @MainActor (CKDatabase) -> any MemberSnapshotQuerying

    private init(
        queryFactory: @escaping @MainActor (CKDatabase) -> any MemberSnapshotQuerying = { CloudKitMemberSnapshotQuery(database: $0) }
    ) {
        self.queryFactory = queryFactory
    }

    // MARK: - Owner-side: create or fetch share

    /// Creates (or returns the existing) CKShare for `club`. The share URL
    /// can then be surfaced through the platform's private-recipient sharing
    /// UI. Re-runs are idempotent — calling twice returns the same share.
    func createOrFetchShare(for club: BookClub, context: ModelContext, ownerMemberID: String, ownerName: String) async throws -> CKShare {
        guard Features.cloudKitSharing else {
            throw SharingError.featureDisabled
        }

        guard club.isAttachedToContext else { throw CancellationError() }

        // Persist a legacy club's zone before creating the remote share so
        // a retry after a failed sharing-state save reuses the same zone.
        if club.cloudZoneName.isEmpty {
            club.cloudZoneName = "BookClub-\(UUID().uuidString)"
            try context.saveOrRollback()
        }

        return try await SharedClubSync.withShareCreation(zoneName: club.cloudZoneName, context: context) {
            try await createOrFetchShareInZone(for: club, context: context, ownerMemberID: ownerMemberID, ownerName: ownerName)
        }
    }

    private func createOrFetchShareInZone(
        for club: BookClub,
        context: ModelContext,
        ownerMemberID: String,
        ownerName: String
    ) async throws -> CKShare {
        guard club.isAttachedToContext else { throw CancellationError() }
        let zone = CKRecordZone(zoneName: club.cloudZoneName)
        try await ensureZoneExists(zone)

        let rootID = CKRecord.ID(recordName: Self.rootRecordName, zoneID: zone.zoneID)
        // Reuse the root and share while sharing is live. A stopped share's
        // zone is emptied first, so a new share cannot cover old records.
        let existing = try await Self.reusableShare(
            zoneID: zone.zoneID,
            fetchRecord: { try await self.privateDB.record(for: $0) },
            recreateZone: {
                try await self.deleteStoppedSharedZone(zoneName: zone.zoneID.zoneName)
                try await self.createZone(zone)
            }
        )
        guard club.isAttachedToContext else { throw CancellationError() }
        if let existing {
            applyClubMeta(to: existing.root, club: club)
            try await saveRootRecord(existing.root, in: privateDB)
            guard club.isAttachedToContext else { throw CancellationError() }
            try await publishOwnerMemberSnapshot(
                for: club, context: context, ownerMemberID: ownerMemberID, ownerName: ownerName,
                parentRootID: rootID, participantCount: Self.acceptedParticipantCount(in: existing.share)
            )
            guard club.isAttachedToContext else { throw CancellationError() }
            markShareActive(existing.share, for: club)
            return existing.share
        }

        let rootRecord = CKRecord(recordType: Self.rootRecordType, recordID: rootID)
        applyClubMeta(to: rootRecord, club: club)
        guard club.isAttachedToContext else { throw CancellationError() }
        let share = CKShare(rootRecord: rootRecord)
        share[CKShare.SystemFieldKey.title] = "Book Club: \(club.name)" as CKRecordValue
        // Private participants retain bidirectional write access, but knowing
        // the share URL alone no longer grants access. The system sharing UI
        // adds specified recipients to the share.
        share.publicPermission = .none

        let saveResults = try await saveRootAndShare(rootRecord: rootRecord, share: share)
        // Some OS releases return only the root record in saveResults even
        // though the CKShare save succeeded. When the resolver falls back to
        // our locally-built share, hydrate it from the database; when CloudKit
        // gave us the saved share directly, skip the extra round-trip.
        let resolution = try ShareSaveResultResolver.resolve(
            saveResults: saveResults,
            fallback: share
        )
        let finalShare: CKShare
        if resolution.needsHydration {
            finalShare = (try? await privateDB.record(for: resolution.share.recordID) as? CKShare) ?? resolution.share
        } else {
            finalShare = resolution.share
        }

        guard club.isAttachedToContext else { throw CancellationError() }
        try await publishOwnerMemberSnapshot(
            for: club, context: context, ownerMemberID: ownerMemberID, ownerName: ownerName,
            parentRootID: rootID, participantCount: Self.acceptedParticipantCount(in: finalShare)
        )
        guard club.isAttachedToContext else { throw CancellationError() }
        markShareActive(finalShare, for: club)
        Self.logger.info("✅ Created share for club '\(club.name, privacy: .private)' (zone \(club.cloudZoneName, privacy: .public))")
        return finalShare
    }

    // MARK: - Member-side: accept share

    /// Accepts an incoming CKShare and returns the share root payload when the
    /// owner has published one. The async batch API reports a per-share
    /// `Result`, so both the operation and that individual result must succeed
    /// before local membership is created.
    func acceptShare(metadata: CKShare.Metadata) async throws -> AcceptedShareInfo {
        guard Features.cloudKitSharing else {
            throw SharingError.featureDisabled
        }
        return try await Self.acceptShare(
            participantStatus: metadata.participantStatus,
            metadataShare: metadata.share,
            accept: {
                let results = try await self.container.accept([metadata])
                return results[metadata]
            },
            fetchRoot: { try await self.acceptedRootRecord(zoneID: $0) },
            fetchShare: { try await self.sharedDB.record(for: $0) as? CKShare },
            fetchSnapshots: { zoneID, share in
                try await self.fetchMemberSnapshotBatch(zoneID: zoneID, in: self.sharedDB, share: share)
            }
        )
    }

    static func acceptShare(
        participantStatus: CKShare.ParticipantAcceptanceStatus,
        metadataShare: CKShare,
        accept: () async throws -> Result<CKShare, Error>?,
        fetchRoot: (CKRecordZone.ID) async throws -> CKRecord,
        fetchShare: (CKRecord.ID) async throws -> CKShare?,
        fetchSnapshots: (CKRecordZone.ID, CKShare) async throws -> MemberSnapshotBatch
    ) async throws -> AcceptedShareInfo {
        let acceptedShare: CKShare
        if participantStatus == .accepted {
            acceptedShare = metadataShare
        } else if participantStatus == .removed {
            throw SharingError.shareAccessRemoved
        } else {
            guard let result = try await accept() else {
                throw SharingError.acceptanceResultMissing
            }
            acceptedShare = try result.get()
        }
        let zoneID = acceptedShare.recordID.zoneID
        let rootRecord: CKRecord?
        do {
            rootRecord = try await fetchRoot(zoneID)
        } catch {
            // A pending invitation can be accepted before CloudKit has made
            // the shared zone visible locally. Preserve the accepted
            // membership and let the normal sync retry once the zone appears;
            // an already-accepted share must instead surface a real failure so
            // restoration never creates an orphan local club.
            guard participantStatus != .accepted,
                  CKZoneAvailability.classify(error) == .zoneRemoved else {
                throw error
            }
            rootRecord = nil
        }

        let shareForData: CKShare
        if let rootRecord,
           let shareReference = rootRecord.share,
           let hydratedShare = try? await fetchShare(shareReference.recordID) {
            shareForData = hydratedShare
        } else {
            shareForData = acceptedShare
        }

        let memberSnapshots: MemberSnapshotBatch
        if rootRecord != nil {
            memberSnapshots = try await fetchSnapshots(zoneID, shareForData)
        } else {
            memberSnapshots = MemberSnapshotBatch(
                ownerUserRecordName: shareForData.owner.userIdentity.userRecordID?.recordName
                    ?? zoneID.ownerName,
                approvedParticipantUserRecordNames: Self.approvedParticipantUserRecordNames(in: shareForData),
                snapshots: []
            )
        }
        let clubName = Self.clubName(from: rootRecord)
            ?? memberSnapshots.snapshots.compactMap { $0.snapshot.clubMeta?.name }.first
            ?? Self.cleanShareTitle(shareForData[CKShare.SystemFieldKey.title] as? String)
            ?? "Shared Book Club"
        return AcceptedShareInfo(
            zoneName: zoneID.zoneName,
            ownerUserRecordName: zoneID.ownerName,
            title: clubName,
            participantCount: Self.acceptedParticipantCount(in: shareForData),
            memberSnapshotBatch: memberSnapshots,
            isMaterializing: rootRecord == nil
        )
    }

    /// Rebuild local membership from shared zones that CloudKit already
    /// accepted. SwiftData's automatic mirroring only covers the user's own
    /// private database; a cross-Apple-ID CKShare must be re-associated with a
    /// local `BookClub` after an app reinstall or store rebuild.
    /// Skips zones with active local clubs and zones awaiting reset cleanup.
    func restoreAcceptedShares(skippingZoneKeys: Set<String> = []) async throws -> [AcceptedShareInfo] {
        guard Features.cloudKitSharing else {
            throw SharingError.featureDisabled
        }

        let zones = try await sharedDB.allRecordZones()
        var restored: [AcceptedShareInfo] = []
        for zone in zones where Self.shouldRestore(zone.zoneID, skippingZoneKeys: skippingZoneKeys) {
            do {
                let root = try await rootRecord(zoneID: zone.zoneID, in: sharedDB)
                guard root.recordType == Self.rootRecordType,
                      let shareReference = root.share,
                      let share = try? await sharedDB.record(for: shareReference.recordID) as? CKShare else {
                    continue
                }

                let batch = try await fetchMemberSnapshotBatch(
                    zoneID: zone.zoneID,
                    in: sharedDB,
                    share: share
                )
                let title = Self.clubName(from: root)
                    ?? batch.snapshots.compactMap { $0.snapshot.clubMeta?.name }.first
                    ?? Self.cleanShareTitle(share[CKShare.SystemFieldKey.title] as? String)
                    ?? "Shared Book Club"
                restored.append(
                    AcceptedShareInfo(
                        zoneName: zone.zoneID.zoneName,
                        ownerUserRecordName: zone.zoneID.ownerName,
                        title: title,
                        participantCount: Self.acceptedParticipantCount(in: share),
                        memberSnapshotBatch: batch
                    )
                )
            } catch {
                // One stale or temporarily unavailable zone must not prevent
                // other accepted clubs from being restored. A later launch or
                // the normal sync path can retry this zone.
                if CKZoneAvailability.classify(error) == .zoneRemoved {
                    continue
                }
                Self.logger.warning("Could not restore accepted shared zone \(zone.zoneID.zoneName, privacy: .public): \(CloudKitErrorDescriber.describe(error), privacy: .public)")
            }
        }
        return restored
    }

    static func shouldRestore(_ zoneID: CKRecordZone.ID, skippingZoneKeys: Set<String>) -> Bool {
        zoneID.zoneName.hasPrefix(zoneNamePrefix)
            && !skippingZoneKeys.contains(zoneKey(ownerName: zoneID.ownerName, zoneName: zoneID.zoneName))
            && !skippingZoneKeys.contains(zoneKey(ownerName: "", zoneName: zoneID.zoneName))
    }

    /// Inactive local clubs can be restored unless their zones are awaiting
    /// cleanup after a committed reset.
    static func restorationSkipKeys(
        for clubs: [BookClub],
        pendingCleanups: [BookLoomDataReset.PendingCleanup] = []
    ) -> Set<String> {
        var keys = Set(clubs.compactMap { club -> String? in
            guard club.shareIsActive, let ownerName = club.ownerUserRecordName?.trimmedOrNil else { return nil }
            return zoneKey(ownerName: ownerName, zoneName: club.cloudZoneName)
        })
        for cleanup in pendingCleanups where cleanup.isCommitted {
            for target in cleanup.targets {
                if let ownerName = target.ownerUserRecordName?.trimmedOrNil {
                    keys.insert(zoneKey(ownerName: ownerName, zoneName: target.zoneName))
                } else if target.shareIsActive || target.ownerUserRecordName != nil {
                    // A legacy shared target can lack an owner. Defer that zone
                    // name across owners until its committed cleanup is removed.
                    keys.insert(zoneKey(ownerName: "", zoneName: target.zoneName))
                }
            }
        }
        return keys
    }

    private static func zoneKey(ownerName: String, zoneName: String) -> String {
        "\(ownerName)|\(zoneName)"
    }

    /// Publish (or update) the local member's snapshot record for `club`.
    /// `localMemberID` is the unique-per-device identity captured at app
    /// launch (`MemberIdentity.memberID`) — each participant writes a single
    /// record named after this ID.
    func publishMemberSnapshot(
        _ snapshot: MemberShareSnapshot,
        for club: BookClub,
        localMemberID: String
    ) async throws {
        try await publishMemberSnapshot(
            snapshot,
            target: MemberSnapshotSyncTarget(club),
            localMemberID: localMemberID
        )
    }

    func publishMemberSnapshot(
        _ snapshot: MemberShareSnapshot,
        target: MemberSnapshotSyncTarget,
        localMemberID: String
    ) async throws {
        guard Features.cloudKitSharing else {
            throw SharingError.featureDisabled
        }
        guard !localMemberID.isEmpty else {
            throw SharingError.missingLocalMemberID
        }
        let database = try database(for: target)
        let zoneID = try zoneID(for: target)
        let rootRecord = try await rootRecord(zoneID: zoneID, in: database)
        // Owner-side branch that writes canonical ClubMeta into the shared
        // zone's root record — gate on isShareOwner so it only runs once a
        // CKShare actually exists, not for a never-shared local club.
        if target.isShareOwner, let clubMeta = snapshot.clubMeta {
            applyClubMeta(to: rootRecord, clubMeta: clubMeta)
            try await saveRootRecord(rootRecord, in: database)
        }
        let recordID = CKRecord.ID(recordName: Self.memberRecordPrefix + localMemberID, zoneID: zoneID)
        let record: CKRecord
        if let existing = try? await database.record(for: recordID) {
            record = existing
        } else {
            record = CKRecord(recordType: Self.memberSnapshotRecordType, recordID: recordID)
        }
        record.parent = CKRecord.Reference(record: rootRecord, action: .none)
        try await Self.saveMemberSnapshot(snapshot, record: record) {
            try await self.saveRootRecord($0, in: database)
        }
    }

    func fetchMemberSnapshotBatch(target: MemberSnapshotSyncTarget) async throws -> MemberSnapshotBatch {
        guard Features.cloudKitSharing else {
            throw SharingError.featureDisabled
        }
        let database = try database(for: target)
        let zoneID = try zoneID(for: target)
        let root = try await rootRecord(zoneID: zoneID, in: database)
        guard let shareReference = root.share,
              let share = try await database.record(for: shareReference.recordID) as? CKShare else {
            throw SharingError.missingShare
        }
        return try await fetchMemberSnapshotBatch(zoneID: zoneID, in: database, share: share)
    }

    /// Convert a legacy public share to a specified-recipient share. CloudKit
    /// removes public participants when this is saved; their contribution
    /// records remain in the owner's shared hierarchy for re-import after the
    /// owner invites them privately.
    func migrateShareToPrivate(_ share: CKShare, for club: BookClub) async throws -> CKShare {
        try await Self.migrateShareToPrivate(
            share,
            for: club,
            saveShare: { try await self.privateDB.modifyRecords(saving: [$0], deleting: []).saveResults },
            fetchShare: { try await self.privateDB.record(for: $0) as? CKShare }
        )
    }

    static func migrateShareToPrivate(
        _ share: CKShare,
        for club: BookClub,
        saveShare: (CKShare) async throws -> [CKRecord.ID: Result<CKRecord, Error>],
        fetchShare: (CKRecord.ID) async throws -> CKShare?
    ) async throws -> CKShare {
        guard club.isOwner else { throw SharingError.notOwner }
        guard share.publicPermission != .none else { return share }
        let originalContext = club.modelContext
        share.publicPermission = .none
        let saveResults = try await saveShare(share)
        let resolution = try ShareSaveResultResolver.resolve(
            saveResults: saveResults,
            fallback: share
        )
        let saved = if resolution.needsHydration {
            (try? await fetchShare(resolution.share.recordID)) ?? resolution.share
        } else {
            resolution.share
        }
        guard club.modelContext === originalContext, !club.isDeleted else { return saved }
        club.inviteURLString = ""
        club.shareParticipantCount = Self.acceptedParticipantCount(in: saved)
        return saved
    }

    func fetchAcceptedParticipantCount(for club: BookClub) async throws -> Int {
        try await fetchAcceptedParticipantCount(target: MemberSnapshotSyncTarget(club))
    }

    func fetchAcceptedParticipantCount(target: MemberSnapshotSyncTarget) async throws -> Int {
        guard Features.cloudKitSharing else {
            throw SharingError.featureDisabled
        }
        let database = try database(for: target)
        let zoneID = try zoneID(for: target)
        let root = try await rootRecord(zoneID: zoneID, in: database)
        guard let shareReference = root.share,
              let share = try await database.record(for: shareReference.recordID) as? CKShare else {
            return max(1, target.participantCount)
        }
        return Self.acceptedParticipantCount(in: share)
    }

    func cloudKitContainer() -> CKContainer {
        container
    }

    // MARK: - Deletion

    /// Owner-side cleanup: delete the entire shared zone from `privateDB`.
    /// CloudKit cascades the delete to the share, the root record, and every
    /// `MemberShareSnapshot` record participants wrote into the zone, so all
    /// other devices see a `zoneNotFound` on their next refresh.
    func deleteSharedZone(for club: BookClub) async throws {
        guard Features.cloudKitSharing else { return }
        guard club.isOwner else {
            throw SharingError.notOwner
        }
        try await deleteSharedZone(zoneName: club.cloudZoneName)
    }

    func stoppedZoneHasRemoteShare(zoneName: String) async throws -> Bool {
        guard Features.cloudKitSharing else { throw SharingError.featureDisabled }
        let state = try await Self.shareRootState(
            zoneID: CKRecordZone.ID(zoneName: zoneName),
            fetchRecord: { try await self.privateDB.record(for: $0) }
        )
        if case .shared = state { return true }
        return false
    }

    static func shareRootState(
        zoneID: CKRecordZone.ID,
        fetchRecord: (CKRecord.ID) async throws -> CKRecord
    ) async throws -> ShareRootState {
        let root: CKRecord
        do {
            root = try await fetchRecord(CKRecord.ID(recordName: rootRecordName, zoneID: zoneID))
        } catch {
            guard CKZoneAvailability.confirmsRemoval(error) else { throw error }
            return .missingRoot
        }
        guard let reference = root.share else { return .unshared }
        do {
            return .shared(root: root, share: try await fetchRecord(reference.recordID))
        } catch {
            guard CKZoneAvailability.confirmsRemoval(error) else { throw error }
            return .unshared
        }
    }

    /// The live root and share to reuse, or nil when a new pair must be saved.
    /// A root without a share means sharing was stopped: `recreateZone` must
    /// discard everything under it before a new share is built.
    static func reusableShare(
        zoneID: CKRecordZone.ID,
        fetchRecord: (CKRecord.ID) async throws -> CKRecord,
        recreateZone: () async throws -> Void
    ) async throws -> (root: CKRecord, share: CKShare)? {
        switch try await shareRootState(zoneID: zoneID, fetchRecord: fetchRecord) {
        case .missingRoot:
            return nil
        case .unshared:
            try await recreateZone()
            return nil
        case .shared(let root, let record):
            guard let share = record as? CKShare else { throw SharingError.missingShare }
            return (root, share)
        }
    }

    /// The owner's club zones whose sharing is confirmed stopped, including
    /// those left by builds that recorded no cleanup marker.
    func stoppedShareZoneNames() async throws -> [String] {
        guard Features.cloudKitSharing else { throw SharingError.featureDisabled }
        return try await Self.stoppedShareZoneNames(
            zoneIDs: { try await self.privateDB.allRecordZones().map(\.zoneID) },
            fetchRecord: { try await self.privateDB.record(for: $0) }
        )
    }

    /// All or nothing: a lookup that fails for any zone discards the whole
    /// result, so an incomplete check never leads to a deletion.
    static func stoppedShareZoneNames(
        zoneIDs: () async throws -> [CKRecordZone.ID],
        fetchRecord: (CKRecord.ID) async throws -> CKRecord
    ) async throws -> [String] {
        var zoneNames: [String] = []
        for zoneID in try await zoneIDs() where zoneID.zoneName.hasPrefix(zoneNamePrefix) {
            if case .unshared = try await shareRootState(zoneID: zoneID, fetchRecord: fetchRecord) {
                zoneNames.append(zoneID.zoneName)
            }
        }
        return zoneNames
    }

    func deleteStoppedSharedZone(zoneName: String) async throws {
        // Check immediately before deleting in case another device already
        // created a share. CloudKit cannot condition a zone delete on this read.
        if try await stoppedZoneHasRemoteShare(zoneName: zoneName) { return }
        try await deleteSharedZone(zoneName: zoneName)
    }

    func deleteSharedZone(zoneName: String) async throws {
        guard Features.cloudKitSharing else { return }
        let zoneID = CKRecordZone.ID(zoneName: zoneName)
        let result = try await privateDB.modifyRecordZones(saving: [], deleting: [zoneID])
        try CloudKitModifyResultValidator.validate(
            result.deleteResults,
            for: zoneID,
            acceptingFailure: CKZoneAvailability.confirmsRemoval
        )
        Self.logger.info("🗑 Deleted shared zone \(zoneName, privacy: .public)")
    }

    /// Owner-side: revoke one CloudKit participant and delete every per-device
    /// snapshot authenticated to that person. The trusted binding map is the
    /// primary identity source, so a missing snapshot cannot silently skip
    /// CKShare revocation. Records the person created under other names are
    /// swept up too. All non-idempotent failures propagate to the UI, and a
    /// retry after a partial failure repeats the remaining cleanup.
    func removeMemberSnapshots(for club: BookClub, memberIDs: Set<String>) async throws {
        guard Features.cloudKitSharing else { return }
        try await Self.removeMemberSnapshots(
            for: club,
            memberIDs: memberIDs,
            fetchCreator: { try await self.privateDB.record(for: $0).creatorUserRecordID?.recordName },
            fetchShare: { try await self.fetchRevocableShare(zoneID: $0) },
            saveShare: { try await self.privateDB.modifyRecords(saving: [$0], deleting: []).saveResults },
            findCreatedSnapshots: { userRecordName, zoneID, share in
                try await Self.memberSnapshotRecordIDs(
                    createdBy: userRecordName,
                    currentUserRecordName: try await self.currentUserRecordName(in: share, databaseScope: .private),
                    zoneID: zoneID,
                    query: self.queryFactory(self.privateDB)
                )
            },
            deleteRecords: { try await self.privateDB.modifyRecords(saving: [], deleting: $0, atomically: false).deleteResults }
        )
    }

    static func removeMemberSnapshots(
        for club: BookClub,
        memberIDs: Set<String>,
        fetchCreator: (CKRecord.ID) async throws -> String?,
        fetchShare: (CKRecordZone.ID) async throws -> CKShare,
        findParticipant: @MainActor (CKShare, String) -> (role: CKShare.ParticipantRole, remove: () -> Void)? = revocableParticipant,
        saveShare: (CKShare) async throws -> [CKRecord.ID: Result<CKRecord, Error>],
        findCreatedSnapshots: (String, CKRecordZone.ID, CKShare) async throws -> [CKRecord.ID],
        deleteRecords: ([CKRecord.ID]) async throws -> [CKRecord.ID: Result<Void, Error>]
    ) async throws {
        guard club.isOwner else {
            throw SharingError.notOwner
        }
        let originalContext = club.modelContext
        let sanitizedMemberIDs = Set(memberIDs.filter { !$0.isEmpty })
        guard !sanitizedMemberIDs.isEmpty else {
            throw SharingError.missingLocalMemberID
        }
        let zoneID = CKRecordZone.ID(zoneName: club.cloudZoneName)
        let recordIDs = sanitizedMemberIDs.map {
            CKRecord.ID(recordName: Self.memberRecordPrefix + $0, zoneID: zoneID)
        }

        let bindings = club.memberIdentityBindings
        var participantUserRecordNames = Set(
            sanitizedMemberIDs.compactMap { bindings[$0]?.trimmedOrNil }
        )
        if participantUserRecordNames.isEmpty {
            // Legacy fallback for shares that have not published schema-v5
            // bindings yet. A missing record is acceptable only if another
            // related record still supplies the immutable creator identity.
            for recordID in recordIDs {
                do {
                    if let recordName = try await fetchCreator(recordID)?.trimmedOrNil {
                        participantUserRecordNames.insert(recordName)
                    }
                } catch {
                    guard CKZoneAvailability.confirmsRemoval(error) else { throw error }
                }
            }
        }
        guard participantUserRecordNames.count == 1,
              let participantUserRecordName = participantUserRecordNames.first else {
            throw SharingError.missingShareParticipantIdentity
        }

        let share = try await fetchShare(zoneID)
        try await revokeShareParticipant(
            findParticipant(share, participantUserRecordName),
            in: share,
            zoneName: zoneID.zoneName,
            memberCount: sanitizedMemberIDs.count,
            saveShare: saveShare
        )
        let remainingParticipantCount = Self.acceptedParticipantCount(in: share)

        // Query only after revocation, so no further records can be written.
        let createdRecordIDs = try await findCreatedSnapshots(participantUserRecordName, zoneID, share)
        try await deleteSnapshotRecords(Array(Set(recordIDs).union(createdRecordIDs)), deleteRecords: deleteRecords)
        Self.logger.info("✂️ Removed member snapshot(s) from \(zoneID.zoneName, privacy: .public)")
        guard club.modelContext === originalContext, !club.isDeleted else { return }
        if club.shareParticipantCount != remainingParticipantCount {
            club.shareParticipantCount = remainingParticipantCount
        }
    }

    /// Every snapshot record in the zone created by `userRecordName`, whatever
    /// its record name or payload. Never matches the current (owner) account.
    /// Only a confirmed absence means "nothing to delete"; any other query or
    /// per-record failure throws so the removal can be retried.
    static func memberSnapshotRecordIDs(
        createdBy userRecordName: String,
        currentUserRecordName: String?,
        zoneID: CKRecordZone.ID,
        query: any MemberSnapshotQuerying,
        creatorUserRecordName: (CKRecord) -> String? = { $0.creatorUserRecordID?.recordName }
    ) async throws -> [CKRecord.ID] {
        func normalize(_ recordName: String) -> String {
            MemberSnapshotAuthorization.normalizeCurrentUserAlias(
                recordName,
                currentUserRecordName: currentUserRecordName
            )
        }
        let target = normalize(userRecordName)
        guard target != CKCurrentUserDefaultName,
              target != currentUserRecordName else { return [] }

        var recordIDs: [CKRecord.ID] = []
        do {
            var page = try await query.firstPage(recordType: memberSnapshotRecordType, zoneID: zoneID)
            while true {
                for recordResult in page.records {
                    do {
                        let record = try recordResult.get()
                        if creatorUserRecordName(record).map(normalize) == target {
                            recordIDs.append(record.recordID)
                        }
                    } catch {
                        guard CKZoneAvailability.confirmsRemoval(error) else { throw error }
                    }
                }
                guard page.hasMore else { break }
                page = try await query.nextPage()
            }
        } catch {
            guard CKZoneAvailability.confirmsRemoval(error) else { throw error }
        }
        return recordIDs
    }

    /// Delete in request-sized batches. Non-atomic so one already-absent record
    /// cannot block the rest; per-record results do not throw on their own.
    private static func deleteSnapshotRecords(
        _ recordIDs: [CKRecord.ID],
        deleteRecords: ([CKRecord.ID]) async throws -> [CKRecord.ID: Result<Void, Error>]
    ) async throws {
        for start in stride(from: 0, to: recordIDs.count, by: maxRecordsPerModify) {
            let batch = Array(recordIDs[start...].prefix(maxRecordsPerModify))
            do {
                for case .failure(let error) in try await deleteRecords(batch).values
                where !CKZoneAvailability.confirmsRemoval(error) {
                    throw error
                }
            } catch {
                guard CKZoneAvailability.confirmsRemoval(error) else { throw error }
            }
        }
    }

    private func fetchRevocableShare(zoneID: CKRecordZone.ID) async throws -> CKShare {
        let rootRecord = try await self.rootRecord(zoneID: zoneID, in: privateDB)
        guard let shareReference = rootRecord.share,
              let share = try await privateDB.record(for: shareReference.recordID) as? CKShare else {
            throw SharingError.missingShare
        }
        return share
    }

    private static func revocableParticipant(
        in share: CKShare,
        userRecordName: String
    ) -> (role: CKShare.ParticipantRole, remove: () -> Void)? {
        guard let target = share.participants.first(where: {
            $0.userIdentity.userRecordID?.recordName == userRecordName
        }) else { return nil }
        return (target.role, { share.removeParticipant(target) })
    }

    /// Revoke the participant before local membership is changed. Missing
    /// participant is idempotent success; every load/save failure throws.
    private static func revokeShareParticipant(
        _ target: (role: CKShare.ParticipantRole, remove: () -> Void)?,
        in share: CKShare,
        zoneName: String,
        memberCount: Int,
        saveShare: (CKShare) async throws -> [CKRecord.ID: Result<CKRecord, Error>]
    ) async throws {
        guard let target else {
            logger.info("Participant was already absent while removing \(memberCount) member ID(s)")
            return
        }
        guard target.role != .owner else {
            logger.warning("⚠️ Refusing to revoke owner participant for club \(zoneName, privacy: .public)")
            throw SharingError.notOwner
        }
        target.remove()
        let saveResults = try await saveShare(share)
        // A per-record failure does not throw on its own, and access must be
        // revoked before any snapshot is deleted. An omitted result is not a
        // failure (see `ShareSaveResultResolver`).
        _ = try saveResults[share.recordID]?.get()
        logger.info("🚫 Revoked share access for \(memberCount) member ID(s) in \(zoneName, privacy: .public)")
    }

    /// Member-side cleanup: remove every `MemberShareSnapshot` this person
    /// wrote (one per device or install) so other participants stop seeing
    /// their contributions, then drop the shared zone from
    /// `sharedCloudDatabase`. The latter is how CloudKit models a participant
    /// leaving a share — it removes them from the share's participant list
    /// without affecting the owner's data.
    func leaveShare(for club: BookClub, localMemberID: String) async throws {
        guard Features.cloudKitSharing else { return }
        guard !club.isOwner else {
            throw SharingError.cannotLeaveOwnShare
        }
        try await leaveShare(
            zoneName: club.cloudZoneName,
            ownerUserRecordName: club.ownerUserRecordName,
            memberIDs: club.relatedMemberIDs(to: localMemberID)
        )
    }

    func leaveShare(zoneName: String, ownerUserRecordName: String?, memberIDs: Set<String>) async throws {
        guard Features.cloudKitSharing else { return }
        guard let ownerName = ownerUserRecordName?.trimmedOrNil else {
            throw SharingError.missingOwnerUserRecordName
        }
        let database = sharedDB
        try await Self.deleteOwnSnapshotsAndLeave(
            zoneID: CKRecordZone.ID(zoneName: zoneName, ownerName: ownerName),
            memberIDs: memberIDs,
            query: queryFactory(database),
            currentUserRecordName: { try await self.container.userRecordID().recordName },
            deleteRecords: { recordIDs in
                // Atomic mode would fail the whole batch when one known ID is
                // already absent.
                try await database.modifyRecords(saving: [], deleting: recordIDs, atomically: false).deleteResults
            },
            deleteZone: { zoneID in
                let result = try await database.modifyRecordZones(saving: [], deleting: [zoneID])
                try result.deleteResults[zoneID]?.get()
            }
        )
        Self.logger.info("👋 Left share \(zoneName, privacy: .public)")
    }

    /// Any discovery or delete failure other than "already gone" throws before
    /// `deleteZone`: once share access is revoked nobody can clean up what is
    /// left behind.
    static func deleteOwnSnapshotsAndLeave(
        zoneID: CKRecordZone.ID,
        memberIDs: Set<String>,
        query: any MemberSnapshotQuerying,
        currentUserRecordName: () async throws -> String,
        creatorUserRecordName: (CKRecord) -> String? = { $0.creatorUserRecordID?.recordName },
        deleteRecords: ([CKRecord.ID]) async throws -> [CKRecord.ID: Result<Void, Error>],
        deleteZone: (CKRecordZone.ID) async throws -> Void
    ) async throws {
        let knownMemberIDs = memberIDs.filter { !$0.isEmpty }
        guard !knownMemberIDs.isEmpty else { throw SharingError.missingLocalMemberID }
        var recordIDs = Set(knownMemberIDs.map {
            CKRecord.ID(recordName: memberRecordPrefix + $0, zoneID: zoneID)
        })

        // CloudKit reports our own records under either the database-relative
        // alias or the account's stable record name.
        let ownCreatorNames: Set<String> = [CKCurrentUserDefaultName, try await currentUserRecordName()]
        do {
            var page = try await query.firstPage(recordType: memberSnapshotRecordType, zoneID: zoneID)
            while true {
                for recordResult in page.records {
                    do {
                        let record = try recordResult.get()
                        if let creator = creatorUserRecordName(record), ownCreatorNames.contains(creator) {
                            recordIDs.insert(record.recordID)
                        }
                    } catch {
                        guard CKZoneAvailability.confirmsRemoval(error) else { throw error }
                    }
                }
                guard page.hasMore else { break }
                page = try await query.nextPage()
            }
        } catch {
            guard CKZoneAvailability.confirmsRemoval(error) else { throw error }
        }

        try await deleteSnapshotRecords(Array(recordIDs), deleteRecords: deleteRecords)
        try await deleteZone(zoneID)
    }

    // MARK: - Private helpers

    private func ensureZoneExists(_ zone: CKRecordZone) async throws {
        let existing = try await privateDB.allRecordZones()
        if existing.contains(where: { $0.zoneID.zoneName == zone.zoneID.zoneName }) {
            return
        }
        try await createZone(zone)
    }

    private func createZone(_ zone: CKRecordZone) async throws {
        let result = try await privateDB.modifyRecordZones(saving: [zone], deleting: [])
        try CloudKitModifyResultValidator.validate(result.saveResults, for: zone.zoneID)
    }

    private func applyClubMeta(to rootRecord: CKRecord, club: BookClub) {
        rootRecord[Self.clubNameKey] = club.name as CKRecordValue
        rootRecord[Self.clubCreatedAtKey] = club.createdAt as CKRecordValue
    }

    private func applyClubMeta(to rootRecord: CKRecord, clubMeta: MemberShareSnapshot.ClubMeta) {
        rootRecord[Self.clubNameKey] = clubMeta.name as CKRecordValue
        rootRecord[Self.clubCreatedAtKey] = clubMeta.createdAt as CKRecordValue
    }

    private static func clubName(from record: CKRecord?) -> String? {
        (record?[Self.clubNameKey] as? String)?.trimmedOrNil
    }

    private static func applyMemberSnapshot(_ snapshot: MemberShareSnapshot, to record: CKRecord) throws {
        let data = try cloudSafeSnapshotData(from: snapshot)
        record[Self.snapshotDataKey] = data as NSData
        record[Self.snapshotUpdatedAtKey] = snapshot.capturedAt as CKRecordValue
        record[Self.memberIDKey] = snapshot.authorMemberID as CKRecordValue
        record[Self.memberNameKey] = snapshot.authorName as CKRecordValue
    }

    private static func cloudSafeSnapshotData(from snapshot: MemberShareSnapshot) throws -> Data {
        let encoder = JSONEncoder()
        let data = try encoder.encode(snapshot)
        guard data.count <= Self.maxSnapshotBytes else {
            throw SharingError.snapshotTooLarge
        }
        return data
    }

    static func decodeMemberSnapshot(from record: CKRecord) throws -> MemberShareSnapshot {
        let data: Data?
        if let value = record[Self.snapshotDataKey] as? Data {
            data = value
        } else if let value = record[Self.snapshotDataKey] as? NSData {
            data = Data(referencing: value)
        } else {
            data = nil
        }
        guard let data else { throw SharingError.malformedMemberSnapshot(record.recordID.recordName) }
        do {
            return try JSONDecoder().decode(MemberShareSnapshot.self, from: data)
        } catch {
            throw SharingError.malformedMemberSnapshot(record.recordID.recordName)
        }
    }

    private func rootRecord(zoneID: CKRecordZone.ID, in database: CKDatabase) async throws -> CKRecord {
        try await database.record(for: CKRecord.ID(recordName: Self.rootRecordName, zoneID: zoneID))
    }

    private func fetchMemberSnapshotBatch(
        zoneID: CKRecordZone.ID,
        in database: CKDatabase,
        share: CKShare
    ) async throws -> MemberSnapshotBatch {
        let currentUserRecordName = try await currentUserRecordName(
            in: share,
            databaseScope: database.databaseScope
        )
        let ownerUserRecordName = share.owner.userIdentity.userRecordID?.recordName
            ?? (database.databaseScope == .private ? currentUserRecordName : nil)
            ?? zoneID.ownerName
        let approvedParticipantUserRecordNames = Self.approvedParticipantUserRecordNames(in: share)
        let snapshots = try await Self.fetchProvenancedMemberSnapshots(
            zoneID: zoneID,
            query: queryFactory(database),
            ownerUserRecordName: ownerUserRecordName,
            currentUserRecordName: currentUserRecordName,
            approvedParticipantUserRecordNames: approvedParticipantUserRecordNames,
            decode: Self.decodeMemberSnapshot
        )
        return MemberSnapshotBatch(
            ownerUserRecordName: ownerUserRecordName,
            currentUserRecordName: currentUserRecordName,
            approvedParticipantUserRecordNames: approvedParticipantUserRecordNames,
            snapshots: snapshots
        )
    }

    private func currentUserRecordName(
        in share: CKShare,
        databaseScope: CKDatabase.Scope
    ) async throws -> String? {
        if let recordName = share.currentUserParticipant?
            .userIdentity.userRecordID?.recordName.trimmedOrNil,
           recordName != CKCurrentUserDefaultName {
            return recordName
        }
        // A private-database fetch is necessarily performed by the share
        // owner. Some hydrated shares omit `currentUserParticipant`, but the
        // owner participant still supplies the same stable identity.
        if databaseScope == .private,
           let recordName = share.owner.userIdentity.userRecordID?.recordName.trimmedOrNil,
           recordName != CKCurrentUserDefaultName {
            return recordName
        }
        // If the share supplies only the database-relative default alias, ask
        // the container for this account's stable user record ID. CloudKit
        // caches this lookup after the first request.
        return try await container.userRecordID().recordName.trimmedOrNil
    }

    private static func approvedParticipantUserRecordNames(in share: CKShare) -> Set<String> {
        Set(share.participants.compactMap { participant in
            guard participant.role == .owner || participant.acceptanceStatus == .accepted else { return nil }
            return participant.userIdentity.userRecordID?.recordName
        })
    }

    /// Records created by someone who is neither the owner nor an accepted
    /// participant are inert (authorization ignores them), so they are skipped
    /// before decoding and a malformed one cannot block sync. A record with no
    /// creator cannot be shown to be a non-participant's, so it is still
    /// decoded and fails closed.
    static func fetchProvenancedMemberSnapshots(
        zoneID: CKRecordZone.ID,
        query: any MemberSnapshotQuerying,
        ownerUserRecordName: String,
        currentUserRecordName: String?,
        approvedParticipantUserRecordNames: Set<String>,
        creatorUserRecordName: (CKRecord) -> String? = { $0.creatorUserRecordID?.recordName },
        decode: (CKRecord) throws -> MemberShareSnapshot
    ) async throws -> [ProvenancedMemberSnapshot] {
        func normalize(_ recordName: String) -> String {
            MemberSnapshotAuthorization.normalizeCurrentUserAlias(
                recordName,
                currentUserRecordName: currentUserRecordName
            )
        }
        let activeCreators = Set(approvedParticipantUserRecordNames.union([ownerUserRecordName]).map(normalize))
        var snapshots: [ProvenancedMemberSnapshot] = []
        var page = try await query.firstPage(recordType: memberSnapshotRecordType, zoneID: zoneID)
        while true {
            for recordResult in page.records {
                let record = try recordResult.get()
                let creator = creatorUserRecordName(record)
                if let creator, !activeCreators.contains(normalize(creator)) { continue }
                snapshots.append(
                    ProvenancedMemberSnapshot(
                        snapshot: try decode(record),
                        provenance: MemberSnapshotProvenance(
                            recordName: record.recordID.recordName,
                            creatorUserRecordName: creator,
                            lastModifiedUserRecordName: record.lastModifiedUserRecordID?.recordName,
                            modificationDate: record.modificationDate
                        )
                    )
                )
            }
            guard page.hasMore else { break }
            page = try await query.nextPage()
        }
        return snapshots
    }

    /// Owner-side bootstrap: write the owner's MemberShareSnapshot record
    /// immediately after creating the share so members joining for the first
    /// time have something to import.
    private func publishOwnerMemberSnapshot(
        for club: BookClub,
        context: ModelContext,
        ownerMemberID: String,
        ownerName: String,
        parentRootID: CKRecord.ID,
        participantCount: Int
    ) async throws {
        guard !ownerMemberID.isEmpty else {
            throw SharingError.missingLocalMemberID
        }
        let snapshot = MemberShareSnapshotStore.snapshot(
            from: club,
            context: context,
            authorMemberID: ownerMemberID,
            authorName: ownerName,
            includeClubMeta: true,
            shareParticipantCount: participantCount
        )
        let recordID = CKRecord.ID(recordName: Self.memberRecordPrefix + ownerMemberID, zoneID: parentRootID.zoneID)
        let record: CKRecord
        if let existing = try? await privateDB.record(for: recordID) {
            record = existing
        } else {
            record = CKRecord(recordType: Self.memberSnapshotRecordType, recordID: recordID)
        }
        // Tie the per-member record to the share root so it's covered by the
        // CKShare permissions. The caller already holds the root, so reference
        // it by ID rather than re-fetching it (a swallowed fetch error here
        // would save the snapshot outside the share).
        record.parent = CKRecord.Reference(recordID: parentRootID, action: .none)
        try await Self.saveMemberSnapshot(snapshot, record: record) {
            try await self.saveRootRecord($0, in: self.privateDB)
        }
    }

    /// Immediately after `container.accept`, the shared zone may not be
    /// queryable yet — CloudKit needs a moment to plumb the share through to
    /// `sharedCloudDatabase`. Retry with exponential backoff (250ms → 500ms →
    /// 1s, ~1.75s total budget) before giving up. Preserve the final error so
    /// callers can distinguish a materializing zone from a network or
    /// permission failure.
    private func acceptedRootRecord(zoneID: CKRecordZone.ID) async throws -> CKRecord {
        var delay: Duration = .milliseconds(250)
        var lastError: Error?
        for attempt in 0..<4 {
            do {
                return try await rootRecord(zoneID: zoneID, in: sharedDB)
            } catch {
                lastError = error
                if attempt < 3 {
                    try? await Task.sleep(for: delay)
                    delay *= 2
                }
            }
        }
        if let lastError {
            Self.logger.error("Shared root was not available after accept: \(CloudKitErrorDescriber.describe(lastError), privacy: .public)")
            throw lastError
        }
        throw SharingError.missingShare
    }

    private func database(for club: BookClub) throws -> CKDatabase {
        if club.isOwner {
            return privateDB
        }
        guard club.ownerUserRecordName?.trimmedOrNil != nil else {
            throw SharingError.missingOwnerUserRecordName
        }
        return sharedDB
    }

    private func database(for target: MemberSnapshotSyncTarget) throws -> CKDatabase {
        if target.isOwner { return privateDB }
        guard target.ownerUserRecordName?.trimmedOrNil != nil else {
            throw SharingError.missingOwnerUserRecordName
        }
        return sharedDB
    }

    private func zoneID(for target: MemberSnapshotSyncTarget) throws -> CKRecordZone.ID {
        if target.isOwner { return CKRecordZone.ID(zoneName: target.zoneName) }
        guard let ownerName = target.ownerUserRecordName?.trimmedOrNil else {
            throw SharingError.missingOwnerUserRecordName
        }
        return CKRecordZone.ID(zoneName: target.zoneName, ownerName: ownerName)
    }

    private func saveRootRecord(_ rootRecord: CKRecord, in database: CKDatabase) async throws {
        let result = try await database.modifyRecords(saving: [rootRecord], deleting: [])
        try CloudKitModifyResultValidator.validate(result.saveResults, for: rootRecord.recordID)
    }

    /// A publish can race a write from another device. Reapply the local
    /// snapshot to CloudKit's current server record once instead of allowing
    /// an older completion to overwrite or discard the latest local state.
    static func saveMemberSnapshot(
        _ snapshot: MemberShareSnapshot,
        record: CKRecord,
        save: (CKRecord) async throws -> Void
    ) async throws {
        try applyMemberSnapshot(snapshot, to: record)
        do {
            try await save(record)
        } catch {
            guard let serverRecord = conflictServerRecord(from: error) else { throw error }
            serverRecord.parent = record.parent
            try applyMemberSnapshot(snapshot, to: serverRecord)
            try await save(serverRecord)
        }
    }

    private static func conflictServerRecord(from error: Error) -> CKRecord? {
        let nsError = error as NSError
        if nsError.domain == CKErrorDomain,
           nsError.code == CKError.serverRecordChanged.rawValue {
            return nsError.userInfo[CKRecordChangedErrorServerRecordKey] as? CKRecord
        }
        if let partials = nsError.userInfo[CKPartialErrorsByItemIDKey] as? [AnyHashable: Error] {
            return partials.values.lazy.compactMap(conflictServerRecord).first
        }
        return nil
    }

    private func saveRootAndShare(rootRecord: CKRecord, share: CKShare) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        do {
            let result = try await privateDB.modifyRecords(
                saving: [rootRecord, share],
                deleting: []
            )
            return result.saveResults
        } catch {
            Self.logger.error("⚠️ CKShare modifyRecords failed: \(CloudKitErrorDescriber.describe(error), privacy: .public)")
            throw error
        }
    }

    private func markShareActive(_ share: CKShare, for club: BookClub) {
        if !club.shareIsActive { club.shareIsActive = true }
        SharedClubSync.cancelStoppedZoneCleanup(club.cloudZoneName)
        let count = Self.acceptedParticipantCount(in: share)
        if club.shareParticipantCount != count { club.shareParticipantCount = count }
        // Invitation URLs are intentionally not replicated through snapshots.
        // A private share URL is useful only after the owner adds its intended
        // recipient, and treating it as a reusable club credential is unsafe.
        if !club.inviteURLString.isEmpty { club.inviteURLString = "" }
    }

    private static func acceptedParticipantCount(in share: CKShare) -> Int {
        let count = share.participants.filter { participant in
            participant.acceptanceStatus == .accepted || participant.role == .owner
        }.count
        return max(1, count)
    }

    private static func cleanShareTitle(_ rawTitle: String?) -> String? {
        guard let rawTitle = rawTitle?.trimmedOrNil else { return nil }
        let prefix = "Book Club: "
        if rawTitle.hasPrefix(prefix) {
            return String(rawTitle.dropFirst(prefix.count)).trimmedOrNil
        }
        return rawTitle
    }
}

struct AcceptedShareInfo: Sendable {
    let zoneName: String
    let ownerUserRecordName: String
    let title: String
    let participantCount: Int
    let memberSnapshotBatch: MemberSnapshotBatch
    let isMaterializing: Bool

    init(
        zoneName: String,
        ownerUserRecordName: String,
        title: String,
        participantCount: Int,
        memberSnapshotBatch: MemberSnapshotBatch,
        isMaterializing: Bool = false
    ) {
        self.zoneName = zoneName
        self.ownerUserRecordName = ownerUserRecordName
        self.title = title
        self.participantCount = participantCount
        self.memberSnapshotBatch = memberSnapshotBatch
        self.isMaterializing = isMaterializing
    }
}

enum SharingError: LocalizedError {
    case featureDisabled
    case missingOwnerUserRecordName
    case missingLocalMemberID
    case snapshotTooLarge
    case notOwner
    case cannotLeaveOwnShare
    case missingShare
    case stoppedZoneCleanupPending
    case shareAccessRemoved
    case acceptanceResultMissing
    case conflictingLocalClub
    case missingShareParticipantIdentity
    case malformedMemberSnapshot(String)

    var errorDescription: String? {
        switch self {
        case .featureDisabled:
            return "iCloud sharing isn't available in this build yet."
        case .missingOwnerUserRecordName:
            return "The shared club is missing its CloudKit owner identifier."
        case .missingLocalMemberID:
            return "Set your member name in Settings before sharing changes."
        case .snapshotTooLarge:
            return "The shared club is too large to publish right now."
        case .notOwner:
            return "Only the club owner can delete the shared CloudKit zone."
        case .cannotLeaveOwnShare:
            return "You own this club — delete it instead of leaving."
        case .missingShare:
            return "The shared club's CloudKit share record is unavailable."
        case .stoppedZoneCleanupPending:
            return "BookLoom is still removing the previous share’s iCloud data. Try again when cleanup finishes."
        case .shareAccessRemoved:
            return "This invitation no longer grants access to the book club. Ask its owner for a new invitation."
        case .acceptanceResultMissing:
            return "CloudKit did not confirm access to this book club. Try the invitation again."
        case .conflictingLocalClub:
            return "This invitation conflicts with another club already on this device. No club data was shared. Remove the conflicting club or ask the owner to create a new invitation."
        case .missingShareParticipantIdentity:
            return "BookLoom couldn't verify this member's iCloud identity, so their access was not changed. Refresh the club and try again."
        case .malformedMemberSnapshot(let recordName):
            return "The shared club contains an unreadable member snapshot (\(recordName)). No local data was changed."
        }
    }
}

/// Distinguish CloudKit "this zone/share has been removed by the owner" errors
/// from transient network errors. We treat the former as a signal to drop the
/// local club row; the latter is just retried.
enum CKZoneAvailability {
    case available
    case zoneRemoved

    static func classify(_ error: Error) -> CKZoneAvailability {
        let ns = error as NSError
        guard ns.domain == CKErrorDomain else { return .available }
        switch ns.code {
        case CKError.zoneNotFound.rawValue,
             CKError.userDeletedZone.rawValue,
             CKError.unknownItem.rawValue:
            return .zoneRemoved
        default:
            // Walk partial errors (which is how `modifyRecords` reports
            // per-record failures) to see if any individual record failure
            // matches.
            if let partials = ns.userInfo[CKPartialErrorsByItemIDKey] as? [AnyHashable: Error] {
                for partial in partials.values {
                    if classify(partial) == .zoneRemoved { return .zoneRemoved }
                }
            }
            return .available
        }
    }

    /// True only when every reported CloudKit failure confirms that the target
    /// zone or record is already absent. Unlike `classify`, a mixed partial
    /// failure containing a network/service error must not be treated as a
    /// successful destructive operation.
    static func confirmsRemoval(_ error: Error) -> Bool {
        let ns = error as NSError
        guard ns.domain == CKErrorDomain else { return false }
        switch ns.code {
        case CKError.zoneNotFound.rawValue,
             CKError.userDeletedZone.rawValue,
             CKError.unknownItem.rawValue:
            return true
        default:
            guard let partials = ns.userInfo[CKPartialErrorsByItemIDKey] as? [AnyHashable: Error],
                  !partials.isEmpty else { return false }
            return partials.values.allSatisfy(confirmsRemoval)
        }
    }
}

enum CloudKitErrorDescriber {
    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        var parts = ["\(ns.domain)#\(ns.code): \(ns.localizedDescription)"]
        if let partials = ns.userInfo[CKPartialErrorsByItemIDKey] as? [AnyHashable: Error] {
            let details = partials.map { key, value -> String in
                let child = value as NSError
                return "\(key): \(child.domain)#\(child.code) \(child.localizedDescription)"
            }
            .sorted()
            parts.append("partialErrors=[\(details.joined(separator: "; "))]")
        }
        return parts.joined(separator: " ")
    }
}

/// CloudKit modify requests can succeed while reporting failures for individual items.
enum CloudKitModifyResultValidator {
    static func validate<ID: Hashable, Value>(
        _ results: [ID: Result<Value, Error>],
        for requestedID: ID,
        acceptingFailure: (Error) -> Bool = { _ in false }
    ) throws {
        if case .failure(let error)? = results[requestedID], !acceptingFailure(error) {
            throw error
        }
        for (id, result) in results where id != requestedID {
            if case .failure(let error) = result, !acceptingFailure(error) {
                throw error
            }
        }
    }
}

enum ShareSaveResultResolver {
    struct Resolution {
        let share: CKShare
        /// True when the share was reconstructed from the local fallback (not
        /// returned in saveResults) and should be re-fetched from the database.
        let needsHydration: Bool
    }

    static func resolve(
        saveResults: [CKRecord.ID: Result<CKRecord, Error>],
        fallback: CKShare
    ) throws -> Resolution {
        for result in saveResults.values {
            if case .success(let record) = result, let share = record as? CKShare {
                return Resolution(share: share, needsHydration: false)
            }
        }

        for result in saveResults.values {
            if case .failure(let error) = result {
                throw error
            }
        }

        return Resolution(share: fallback, needsHydration: true)
    }
}

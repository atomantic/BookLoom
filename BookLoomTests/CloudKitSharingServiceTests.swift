import CloudKit
import XCTest
@testable import BookLoom

@MainActor
final class CloudKitSharingServiceTests: XCTestCase {
    private let zoneID = CKRecordZone.ID(zoneName: "BookClub-Tests")

    func test_revocationUsesBindingsAndSweepsAdditionalSnapshotsAfterSavingShare() async throws {
        let fixture = RevocationFixture(zoneID: zoneID)
        fixture.club.memberIdentityBindings = ["phone": "member-cloud", "mac": "member-cloud"]
        fixture.createdSnapshotNames = ["MemberSnapshot-phone", "MemberSnapshot-old-install"]

        try await fixture.revoke(["phone", "mac"])

        XCTAssertEqual(fixture.targetUserRecordNames, ["member-cloud"])
        XCTAssertEqual(fixture.events, ["fetchShare", "remove", "save", "query", "delete"])
        XCTAssertEqual(Set(fixture.deletedSnapshotNames), [
            "MemberSnapshot-phone", "MemberSnapshot-mac", "MemberSnapshot-old-install"
        ])
        XCTAssertEqual(fixture.deletedSnapshotNames.count, 3)
        XCTAssertEqual(fixture.club.shareParticipantCount, 1)
    }

    func test_revocationUsesLegacyCreatorWhenAnotherSnapshotIsAlreadyAbsent() async throws {
        let fixture = RevocationFixture(zoneID: zoneID)
        fixture.creators["MemberSnapshot-phone"] = .success("legacy-cloud")
        fixture.creators["MemberSnapshot-mac"] = .failure(CKError(.unknownItem))

        try await fixture.revoke(["phone", "mac"])

        XCTAssertEqual(fixture.targetUserRecordNames, ["legacy-cloud"])
        XCTAssertEqual(Array(fixture.events.prefix(2)).sorted(), ["creator:MemberSnapshot-mac", "creator:MemberSnapshot-phone"])
        XCTAssertEqual(Array(fixture.events.dropFirst(2)), ["fetchShare", "remove", "save", "query", "delete"])
    }

    func test_revocationFailsClosedWhenLegacyCreatorIsMissing() async {
        let fixture = RevocationFixture(zoneID: zoneID)

        await expectError({ try await fixture.revoke(["phone"]) }) {
            guard case .missingShareParticipantIdentity = $0 as? SharingError else {
                return XCTFail("Expected missingShareParticipantIdentity, got \($0)")
            }
        }
        XCTAssertEqual(fixture.events, ["creator:MemberSnapshot-phone"])
    }

    func test_revocationFailsClosedWhenBindingsDisagree() async {
        let fixture = RevocationFixture(zoneID: zoneID)
        fixture.club.memberIdentityBindings = ["phone": "first-cloud", "mac": "second-cloud"]

        await expectError({ try await fixture.revoke(["phone", "mac"]) }) {
            guard case .missingShareParticipantIdentity = $0 as? SharingError else {
                return XCTFail("Expected missingShareParticipantIdentity, got \($0)")
            }
        }
        XCTAssertTrue(fixture.events.isEmpty)
    }

    func test_revocationRefusesToRemoveTheShareOwner() async {
        let fixture = RevocationFixture(zoneID: zoneID)
        fixture.club.memberIdentityBindings = ["phone": "owner-cloud"]
        fixture.participantRole = .owner

        await expectError({ try await fixture.revoke(["phone"]) }) {
            guard case .notOwner = $0 as? SharingError else {
                return XCTFail("Expected notOwner, got \($0)")
            }
        }
        XCTAssertEqual(fixture.targetUserRecordNames, ["owner-cloud"])
        XCTAssertEqual(fixture.events, ["fetchShare"])
        XCTAssertEqual(fixture.club.shareParticipantCount, 3)
    }

    func test_revocationStopsBeforeSweepingSnapshotsWhenShareSaveResultFails() async {
        let fixture = RevocationFixture(zoneID: zoneID)
        fixture.club.memberIdentityBindings = ["phone": "member-cloud"]
        let failure = cloudError(.permissionFailure)
        fixture.saveFailure = failure

        await expectError({ try await fixture.revoke(["phone"]) }) {
            XCTAssertEqual($0 as NSError, failure)
        }
        XCTAssertEqual(fixture.events, ["fetchShare", "remove", "save"])
        XCTAssertEqual(fixture.club.shareParticipantCount, 3)
    }

    func test_revocationBatchesSnapshotDeletesAndSurfacesPerRecordFailures() async {
        let fixture = RevocationFixture(zoneID: zoneID)
        fixture.club.memberIdentityBindings = ["phone": "member-cloud"]
        fixture.createdSnapshotNames = (0..<400).map { "MemberSnapshot-\($0)" }
        let failure = cloudError(.networkFailure)
        fixture.deleteFailures = [cloudError(.unknownItem), failure]

        await expectError({ try await fixture.revoke(["phone"]) }) {
            XCTAssertEqual($0 as NSError, failure)
        }
        XCTAssertEqual(fixture.events, ["fetchShare", "remove", "save", "query", "delete", "delete"])
        XCTAssertEqual(fixture.deletedBatches.map(\.count), [400, 1])
        XCTAssertEqual(Set(fixture.deletedSnapshotNames), Set(fixture.createdSnapshotNames + ["MemberSnapshot-phone"]))
        XCTAssertEqual(fixture.club.shareParticipantCount, 3)
    }

    func test_snapshotPayloadRejectsTheFirstByteOverTheLimitBeforeSaving() async throws {
        let maxSnapshotBytes = 900 * 1024
        let empty = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSinceReferenceDate: 42),
            authorMemberID: "phone",
            authorName: ""
        )
        let overhead = try JSONEncoder().encode(empty).count
        let maxNameBytes = maxSnapshotBytes - overhead
        let record = snapshotRecord()

        let atLimit = MemberShareSnapshot(
            capturedAt: empty.capturedAt,
            authorMemberID: empty.authorMemberID,
            authorName: String(repeating: "A", count: maxNameBytes)
        )
        var savedBytes: Int?
        try await CloudKitSharingService.saveMemberSnapshot(atLimit, record: record) {
            savedBytes = ($0["snapshotData"] as? Data)?.count
        }
        XCTAssertEqual(savedBytes, maxSnapshotBytes)

        let tooLarge = MemberShareSnapshot(
            capturedAt: empty.capturedAt,
            authorMemberID: empty.authorMemberID,
            authorName: atLimit.authorName + "A"
        )
        await expectError({
            try await CloudKitSharingService.saveMemberSnapshot(tooLarge, record: record) { _ in
                XCTFail("Oversized snapshot reached CloudKit save")
            }
        }) {
            guard case .snapshotTooLarge = $0 as? SharingError else {
                return XCTFail("Expected snapshotTooLarge, got \($0)")
            }
        }
    }

    func test_snapshotDecodingRejectsMissingAndCorruptData() {
        let record = snapshotRecord()
        for payload in [nil, Data("not JSON".utf8)] {
            record["snapshotData"] = payload.map { $0 as NSData }
            XCTAssertThrowsError(try CloudKitSharingService.decodeMemberSnapshot(from: record)) {
                guard case .malformedMemberSnapshot(let name) = $0 as? SharingError else {
                    return XCTFail("Expected malformedMemberSnapshot, got \($0)")
                }
                XCTAssertEqual(name, record.recordID.recordName)
            }
        }
    }

    func test_snapshotRetriesDirectConflictUsingTheServerRecord() async throws {
        try await checkSnapshotConflictRetry(wrappedInPartialFailure: false)
    }

    func test_snapshotRetriesConflictNestedInPartialFailureUsingTheServerRecord() async throws {
        try await checkSnapshotConflictRetry(wrappedInPartialFailure: true)
    }

    private func checkSnapshotConflictRetry(wrappedInPartialFailure: Bool) async throws {
        let local = snapshotRecord()
        let rootID = CKRecord.ID(recordName: "ShareRoot", zoneID: zoneID)
        local.parent = CKRecord.Reference(recordID: rootID, action: .none)
        let server = snapshotRecord()
        let stale = MemberShareSnapshot(authorMemberID: "phone", authorName: "Old name")
        server["snapshotData"] = try JSONEncoder().encode(stale) as NSData
        server["serverField"] = "keep"
        let latest = MemberShareSnapshot(authorMemberID: "phone", authorName: "New name")
        let directConflict = cloudError(.serverRecordChanged, [CKRecordChangedErrorServerRecordKey: server])
        let failure = wrappedInPartialFailure
            ? cloudError(.partialFailure, [CKPartialErrorsByItemIDKey: [local.recordID: directConflict]])
            : directConflict
        var saves: [CKRecord] = []

        try await CloudKitSharingService.saveMemberSnapshot(latest, record: local) { record in
            saves.append(record)
            if saves.count == 1 { throw failure }
        }

        XCTAssertEqual(saves.count, 2)
        XCTAssertTrue(saves.first === local)
        XCTAssertTrue(saves.last === server)
        XCTAssertEqual(server.parent?.recordID, rootID)
        XCTAssertEqual(server.parent?.action, .none as CKRecord.ReferenceAction)
        XCTAssertEqual(try CloudKitSharingService.decodeMemberSnapshot(from: server), latest)
        XCTAssertEqual(server["memberID"] as? String, latest.authorMemberID)
        XCTAssertEqual(server["memberName"] as? String, latest.authorName)
        XCTAssertEqual(server["snapshotUpdatedAt"] as? Date, latest.capturedAt)
        XCTAssertEqual(server["serverField"] as? String, "keep")
    }

    func test_removedShareFailsBeforeAcceptingOrFetchingItsRoot() async {
        await expectError({
            _ = try await self.acceptInvitation(status: .removed, accept: {
                XCTFail("Removed invitation reached CloudKit acceptance")
                return nil
            }) { _ in
                XCTFail("Removed invitation reached root fetch")
                throw CKError(.zoneNotFound)
            }
        }) {
            guard case .shareAccessRemoved = $0 as? SharingError else {
                return XCTFail("Expected shareAccessRemoved, got \($0)")
            }
        }
    }

    func test_pendingShareWithZoneNotFoundIsMaterializing() async throws {
        let share = makeShare()
        var events: [String] = []
        let accepted = try await acceptInvitation(status: .pending, accept: {
            events.append("accept")
            return .success(share)
        }) { fetchedZone in
            XCTAssertEqual(fetchedZone, share.recordID.zoneID)
            events.append("root")
            throw CKError(.zoneNotFound)
        }

        XCTAssertEqual(events, ["accept", "root"])
        XCTAssertEqual(accepted.zoneName, zoneID.zoneName)
        XCTAssertTrue(accepted.isMaterializing)
        XCTAssertTrue(accepted.memberSnapshotBatch.snapshots.isEmpty)
    }

    func test_alreadyAcceptedShareWithZoneNotFoundPropagatesFetchError() async {
        let removedZone = cloudError(.zoneNotFound)
        await expectError({
            _ = try await self.acceptInvitation(status: .accepted, accept: {
                XCTFail("An already-accepted invitation reached CloudKit acceptance")
                return nil
            }) { _ in
                throw removedZone
            }
        }) {
            XCTAssertEqual($0 as NSError, removedZone)
        }
    }

    func test_pendingSharePropagatesOtherRootFetchErrors() async {
        let failure = cloudError(.networkFailure)
        let share = makeShare()
        await expectError({
            _ = try await self.acceptInvitation(status: .pending, accept: { .success(share) }) { _ in
                throw failure
            }
        }) {
            XCTAssertEqual($0 as NSError, failure)
        }
    }

    func test_migrationRefusesNonOwnerBeforeChangingShareOrClub() async {
        let club = BookClub(name: "Shared")
        club.ownerUserRecordName = "external-owner"
        club.inviteURLString = "https://example.invalid/invite"
        club.shareParticipantCount = 5
        let share = makeShare()
        share.publicPermission = .readWrite

        await expectError({
            _ = try await CloudKitSharingService.migrateShareToPrivate(share, for: club, saveShare: { _ in
                XCTFail("A non-owner reached CloudKit save")
                return [:]
            }, fetchShare: { _ in
                XCTFail("A non-owner reached share hydration")
                return nil
            })
        }) {
            guard case .notOwner = $0 as? SharingError else {
                return XCTFail("Expected notOwner, got \($0)")
            }
        }
        XCTAssertEqual(share.publicPermission, .readWrite)
        XCTAssertEqual(club.inviteURLString, "https://example.invalid/invite")
        XCTAssertEqual(club.shareParticipantCount, 5)
    }

    func test_migrationSavesPrivatePermissionThenUpdatesClubMetadata() async throws {
        let club = BookClub(name: "Shared")
        club.inviteURLString = "https://example.invalid/invite"
        club.shareParticipantCount = 5
        let share = makeShare()
        share.publicPermission = .readWrite
        var saves = 0

        let migrated = try await CloudKitSharingService.migrateShareToPrivate(share, for: club, saveShare: {
            saves += 1
            XCTAssertTrue($0 === share)
            XCTAssertEqual($0.publicPermission, .none)
            XCTAssertEqual(club.inviteURLString, "https://example.invalid/invite")
            XCTAssertEqual(club.shareParticipantCount, 5)
            return [$0.recordID: .success($0)]
        }, fetchShare: { _ in
            XCTFail("Returned share already contains saved data")
            return nil
        })

        XCTAssertEqual(saves, 1)
        XCTAssertTrue(migrated === share)
        XCTAssertEqual(migrated.publicPermission, .none)
        XCTAssertEqual(club.inviteURLString, "")
        XCTAssertEqual(club.shareParticipantCount, 1)
    }

    private func acceptInvitation(
        status: CKShare.ParticipantAcceptanceStatus,
        accept: () async throws -> Result<CKShare, Error>?,
        fetchRoot: (CKRecordZone.ID) async throws -> CKRecord
    ) async throws -> AcceptedShareInfo {
        try await CloudKitSharingService.acceptShare(
            participantStatus: status,
            metadataShare: makeShare(),
            accept: accept,
            fetchRoot: fetchRoot,
            fetchShare: { _ in
                XCTFail("An unavailable root cannot supply a share reference")
                return nil
            },
            fetchSnapshots: { _, _ in
                XCTFail("An unavailable root cannot supply snapshots")
                throw CKError(.zoneNotFound)
            }
        )
    }

    private func snapshotRecord() -> CKRecord {
        CKRecord(
            recordType: CloudKitSharingService.memberSnapshotRecordType,
            recordID: CKRecord.ID(recordName: "MemberSnapshot-phone", zoneID: zoneID)
        )
    }

    private func makeShare() -> CKShare {
        CKShare(rootRecord: CKRecord(
            recordType: CloudKitSharingService.rootRecordType,
            recordID: CKRecord.ID(recordName: "ShareRoot", zoneID: zoneID)
        ))
    }

    private func cloudError(_ code: CKError.Code, _ userInfo: [String: Any] = [:]) -> NSError {
        NSError(domain: CKErrorDomain, code: code.rawValue, userInfo: userInfo)
    }

    private func expectError(
        _ operation: () async throws -> Void,
        verify: (Error) -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await operation()
            XCTFail("Expected an error", file: file, line: line)
        } catch {
            verify(error)
        }
    }
}

@MainActor
private final class RevocationFixture {
    let club = BookClub(name: "Shared")
    let share: CKShare
    var participantRole: CKShare.ParticipantRole = .privateUser
    var creators: [String: Result<String?, Error>] = [:]
    var createdSnapshotNames: [String] = []
    var saveFailure: Error?
    var deleteFailures: [Error] = []
    var events: [String] = []
    var targetUserRecordNames: [String] = []
    var deletedBatches: [[CKRecord.ID]] = []
    var deletedSnapshotNames: [String] { deletedBatches.flatMap { $0.map(\.recordName) } }

    init(zoneID: CKRecordZone.ID) {
        club.cloudZoneName = zoneID.zoneName
        club.shareParticipantCount = 3
        share = CKShare(rootRecord: CKRecord(
            recordType: CloudKitSharingService.rootRecordType,
            recordID: CKRecord.ID(recordName: "ShareRoot", zoneID: zoneID)
        ))
    }

    func revoke(_ memberIDs: Set<String>) async throws {
        try await CloudKitSharingService.removeMemberSnapshots(
            for: club,
            memberIDs: memberIDs,
            fetchCreator: { recordID in
                self.events.append("creator:\(recordID.recordName)")
                return try self.creators[recordID.recordName]?.get()
            },
            fetchShare: { zoneID in
                XCTAssertEqual(zoneID, self.share.recordID.zoneID)
                self.events.append("fetchShare")
                return self.share
            },
            findParticipant: { _, userRecordName in
                self.targetUserRecordNames.append(userRecordName)
                return (self.participantRole, { self.events.append("remove") })
            },
            saveShare: { share in
                self.events.append("save")
                return [share.recordID: self.saveFailure.map { .failure($0) } ?? .success(share)]
            },
            findCreatedSnapshots: { userRecordName, zoneID, _ in
                XCTAssertEqual(userRecordName, self.targetUserRecordNames.last)
                self.events.append("query")
                return self.createdSnapshotNames.map { CKRecord.ID(recordName: $0, zoneID: zoneID) }
            },
            deleteRecords: { batch in
                self.events.append("delete")
                self.deletedBatches.append(batch)
                guard !self.deleteFailures.isEmpty, let first = batch.first else { return [:] }
                return [first: .failure(self.deleteFailures.removeFirst())]
            }
        )
    }
}

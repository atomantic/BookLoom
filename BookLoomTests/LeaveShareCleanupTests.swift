import CloudKit
import XCTest
@testable import BookLoom

@MainActor
final class LeaveShareCleanupTests: XCTestCase {
    private let zoneID = CKRecordZone.ID(zoneName: "BookClub-Leave", ownerName: "owner")

    func test_leaveDeletesOwnSnapshotsFromEveryPageBeforeDroppingZone() async throws {
        let query = PagedQuery(pages: [
            [.success(record("MemberSnapshot-mac")), .success(record("MemberSnapshot-other"))],
            [.success(record("MemberSnapshot-old-install")), .success(record("MemberSnapshot-unattributed"))]
        ])
        let database = DatabaseRecorder()

        try await leave(memberIDs: ["phone", ""], query: query, database: database, creators: [
            "MemberSnapshot-mac": CKCurrentUserDefaultName,
            "MemberSnapshot-other": "someone-else",
            "MemberSnapshot-old-install": "me"
        ])

        XCTAssertEqual(
            database.deletedRecordNames,
            ["MemberSnapshot-phone", "MemberSnapshot-mac", "MemberSnapshot-old-install"]
        )
        XCTAssertEqual(database.events, ["records", "zone"])
    }

    func test_largeDeleteIsSplitIntoBoundedBatches() async throws {
        let database = DatabaseRecorder()

        try await leave(memberIDs: Set((0..<401).map(String.init)), database: database)

        XCTAssertEqual(database.events, ["records", "records", "zone"])
        XCTAssertEqual(database.deletedRecordNames.count, 401)
    }

    func test_queryFailureKeepsShare() async {
        for pages in [
            [[.failure(CKError(.networkFailure))]],
            [[], nil]
        ] as [[[Result<CKRecord, Error>]?]] {
            let database = DatabaseRecorder()

            await assertThrows {
                try await self.leave(query: PagedQuery(pages: pages), database: database)
            }

            XCTAssertEqual(database.events, [])
        }
    }

    func test_perRecordDeleteFailureKeepsShare() async {
        let database = DatabaseRecorder()
        database.failure = CKError(.networkFailure)

        await assertThrows { try await self.leave(database: database) }

        XCTAssertEqual(database.events, ["records"])
    }

    func test_alreadyAbsentRecordsStillLeave() async throws {
        let database = DatabaseRecorder()
        database.failure = CKError(.unknownItem)

        try await leave(
            query: PagedQuery(pages: [[.failure(CKError(.unknownItem))]]),
            database: database
        )

        XCTAssertEqual(database.events, ["records", "zone"])
    }

    func test_cleanupTargetCapturesEveryDeviceIdentityOfTheLocalPerson() {
        let club = BookClub(name: "Shared")
        club.memberIdentityBindings = ["phone": "me", "mac": "me", "friend": "someone-else"]

        XCTAssertEqual(ClubCleanupTarget(club, localMemberID: "phone").memberIDs, ["phone", "mac"])
        XCTAssertEqual(ClubCleanupTarget(club, localMemberID: "unbound").memberIDs, ["unbound"])
    }

    func test_pendingCleanupPersistedWithoutMemberIDsStillDecodes() throws {
        let legacy = Data("""
        {"targets":[{"zoneName":"BookClub-Old","clubName":"Old","shareIsActive":true}],
         "memberID":"phone","isCommitted":true}
        """.utf8)

        let pending = try JSONDecoder().decode(BookLoomDataReset.PendingCleanup.self, from: legacy)

        XCTAssertEqual(pending.targets.first?.zoneName, "BookClub-Old")
        XCTAssertEqual(pending.targets.first?.memberIDs, [])
    }

    private func leave(
        memberIDs: Set<String> = ["phone"],
        query: PagedQuery = PagedQuery(pages: [[]]),
        database: DatabaseRecorder,
        creators: [String: String] = [:]
    ) async throws {
        try await CloudKitSharingService.deleteOwnSnapshotsAndLeave(
            zoneID: zoneID,
            memberIDs: memberIDs,
            query: query,
            currentUserRecordName: { "me" },
            creatorUserRecordName: { creators[$0.recordID.recordName] },
            deleteRecords: database.deleteRecords,
            deleteZone: { _ in database.events.append("zone") }
        )
    }

    private func record(_ name: String) -> CKRecord {
        CKRecord(
            recordType: CloudKitSharingService.memberSnapshotRecordType,
            recordID: CKRecord.ID(recordName: name, zoneID: zoneID)
        )
    }

    private func assertThrows(_ operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("Expected an error")
        } catch {}
    }
}

/// A `nil` page stands for a continuation request that fails.
@MainActor
private final class PagedQuery: MemberSnapshotQuerying {
    private var pages: [[Result<CKRecord, Error>]?]

    init(pages: [[Result<CKRecord, Error>]?]) {
        self.pages = pages
    }

    func firstPage(recordType: String, zoneID: CKRecordZone.ID) async throws -> MemberSnapshotQueryPage {
        try await nextPage()
    }

    func nextPage() async throws -> MemberSnapshotQueryPage {
        guard let page = pages.removeFirst() else { throw CKError(.serviceUnavailable) }
        return MemberSnapshotQueryPage(records: page, hasMore: !pages.isEmpty)
    }
}

@MainActor
private final class DatabaseRecorder {
    var events: [String] = []
    var deletedRecordNames: Set<String> = []
    var failure: Error?

    func deleteRecords(_ recordIDs: [CKRecord.ID]) async throws -> [CKRecord.ID: Result<Void, Error>] {
        events.append("records")
        deletedRecordNames.formUnion(recordIDs.map(\.recordName))
        return Dictionary(uniqueKeysWithValues: recordIDs.map { id in
            (id, failure.map { .failure($0) } ?? .success(()))
        })
    }
}

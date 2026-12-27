import CloudKit
import SwiftData
import XCTest
@testable import BookLoom

/// Zones left by builds that stopped sharing without recording a cleanup marker.
@MainActor
final class StoppedShareZoneCleanupTests: XCTestCase {

    // MARK: - Discovery

    func test_discoveryReturnsOnlyClubZonesWithARootAndNoLiveShare() async throws {
        let cloud = FakeZones()
        cloud.add("BookClub-unshared", .unshared)
        cloud.add("BookClub-shared", .shared)
        cloud.add("BookClub-dangling", .danglingShare)
        cloud.add("BookClub-empty", .noRoot)
        cloud.add("com.apple.coredata.cloudkit.zone", .unshared)

        let zoneNames = try await cloud.discover()

        XCTAssertEqual(zoneNames.sorted(), ["BookClub-dangling", "BookClub-unshared"])
    }

    func test_discoveryReturnsNothingWhenAnyLookupFails() async {
        for code in [CKError.Code.networkUnavailable, .notAuthenticated, .partialFailure] {
            for failingRecord in ["ShareRoot", "share"] {
                let cloud = FakeZones()
                cloud.add("BookClub-a-unshared", .unshared)
                cloud.add("BookClub-b-broken", .shared)
                cloud.failures["BookClub-b-broken/\(failingRecord)"] = CKError(code)

                do {
                    let zoneNames = try await cloud.discover()
                    XCTFail("A failed lookup must not yield \(zoneNames)")
                } catch {
                    XCTAssertEqual((error as? CKError)?.code, code)
                }
            }
        }
    }

    func test_discoveryPropagatesAZoneListingFailure() async {
        do {
            _ = try await CloudKitSharingService.stoppedShareZoneNames(
                zoneIDs: { throw CKError(.networkUnavailable) },
                fetchRecord: { _ in throw CKError(.unknownItem) }
            )
            XCTFail("Expected the listing failure")
        } catch {
            XCTAssertEqual((error as? CKError)?.code, .networkUnavailable)
        }
    }

    // MARK: - Launch cleanup

    func test_launchDeletesUnmarkedZonesWithAndWithoutALocalClub() async throws {
        let fixture = try Fixture()
        let stopped = try fixture.insertClub(shareIsActive: false)
        let deletedClubZone = "BookClub-\(UUID().uuidString)"

        try await fixture.cleanUp(found: [stopped.cloudZoneName, deletedClubZone])

        XCTAssertEqual(Set(fixture.deletedZones), [stopped.cloudZoneName, deletedClubZone])
        XCTAssertTrue(SharedClubSync.pendingStoppedZones(defaults: fixture.defaults).isEmpty)
    }

    func test_launchNeverDeletesAZoneWhoseLocalShareIsActive() async throws {
        let fixture = try Fixture()
        let active = try fixture.insertClub(shareIsActive: true)

        try await fixture.cleanUp(found: [active.cloudZoneName])

        XCTAssertTrue(fixture.deletedZones.isEmpty)
        XCTAssertTrue(SharedClubSync.pendingStoppedZones(defaults: fixture.defaults).isEmpty)
        XCTAssertTrue(active.shareIsActive)
    }

    func test_failedCheckDeletesNothingAndTheNextLaunchRunsItAgain() async throws {
        let fixture = try Fixture()
        let stopped = try fixture.insertClub(shareIsActive: false)

        do {
            try await fixture.cleanUp(found: [], checkFailure: CKError(.networkUnavailable))
            XCTFail("Expected the failed check to be reported")
        } catch {
            XCTAssertEqual((error as? CKError)?.code, .networkUnavailable)
        }
        XCTAssertTrue(fixture.deletedZones.isEmpty)
        XCTAssertTrue(SharedClubSync.pendingStoppedZones(defaults: fixture.defaults).isEmpty)

        try await fixture.cleanUp(found: [stopped.cloudZoneName])
        XCTAssertEqual(fixture.deletedZones, [stopped.cloudZoneName])
    }

    func test_failedCheckStillRetriesZonesAlreadyMarked() async throws {
        let fixture = try Fixture()
        let zoneName = "BookClub-\(UUID().uuidString)"
        SharedClubSync.recordStoppedZone(zoneName, defaults: fixture.defaults)

        do {
            try await fixture.cleanUp(found: [], checkFailure: CKError(.networkUnavailable))
            XCTFail("Expected the failed check to be reported")
        } catch {
            XCTAssertEqual((error as? CKError)?.code, .networkUnavailable)
        }

        XCTAssertEqual(fixture.deletedZones, [zoneName])
    }

    // MARK: - Delete All My Data

    func test_resetDeletesAZoneLeftByAStoppedShare() async throws {
        let fixture = try Fixture()
        let stopped = try fixture.insertClub(shareIsActive: false)
        let zoneName = stopped.cloudZoneName
        var targetCleanups: [String] = []
        let base = DataResetSideEffects(
            cleanupCloudKit: { targets, _ in targetCleanups = targets.map(\.zoneName) },
            purgeCaches: {},
            clearImportInbox: {},
            clearNotifications: {},
            clearDefaults: {}
        )

        try await BookLoomDataReset.resetAllData(
            store: ModelContextDataResetStore(context: fixture.context),
            memberIdentity: Identity(),
            sideEffects: BookLoomDataReset.resetSideEffects(base: base) {
                try await fixture.cleanUp(found: [zoneName])
            }
        )

        XCTAssertEqual(targetCleanups, [zoneName])
        XCTAssertEqual(fixture.deletedZones, [zoneName])
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<BookClub>()), 0)
    }

    func test_deletingANeverSharedClubNeedsNoCloudKit() async throws {
        let fixture = try Fixture()
        let club = try fixture.insertClub(shareIsActive: false)

        try await SharedClubSync.cleanupBeforeDeleteThrowing(
            ClubCleanupTarget(club, localMemberID: "owner"),
            localMemberID: "owner",
            isEnabled: true,
            deleteSharedZone: { _ in throw CKError(.networkUnavailable) },
            leaveShare: { _, _, _ in throw CKError(.networkUnavailable) }
        )
    }

    // MARK: - Inviting again

    func test_invitingAgainEmptiesAStoppedZoneBeforeSharing() async throws {
        for state in [FakeZones.State.unshared, .danglingShare] {
            let cloud = FakeZones()
            cloud.add("BookClub-stopped", state)
            var recreations = 0

            let existing = try await cloud.reuse("BookClub-stopped") { recreations += 1 }

            XCTAssertNil(existing)
            XCTAssertEqual(recreations, 1)
        }
    }

    func test_invitingKeepsALiveShareAndAZoneWithoutARoot() async throws {
        let cloud = FakeZones()
        cloud.add("BookClub-shared", .shared)
        cloud.add("BookClub-new", .noRoot)

        let shared = try await cloud.reuse("BookClub-shared") { XCTFail("A live share must survive") }
        let new = try await cloud.reuse("BookClub-new") { XCTFail("Nothing to discard") }

        XCTAssertNotNil(shared)
        XCTAssertNil(new)
    }

    func test_invitingFailsWithoutDeletingWhenALookupFails() async {
        for failingRecord in ["ShareRoot", "share"] {
            let cloud = FakeZones()
            cloud.add("BookClub-shared", .shared)
            cloud.failures["BookClub-shared/\(failingRecord)"] = CKError(.networkUnavailable)

            do {
                _ = try await cloud.reuse("BookClub-shared") { XCTFail("Unknown state must not delete") }
                XCTFail("Expected the lookup failure")
            } catch {
                XCTAssertEqual((error as? CKError)?.code, .networkUnavailable)
            }
        }
    }
}

/// Private-database zones keyed by name, serving their root and share records.
@MainActor
private final class FakeZones {
    enum State { case noRoot, unshared, shared, danglingShare }

    var failures: [String: Error] = [:]
    private var zoneIDs: [CKRecordZone.ID] = []
    private var records: [CKRecord.ID: CKRecord] = [:]

    func add(_ zoneName: String, _ state: State) {
        let zoneID = CKRecordZone.ID(zoneName: zoneName)
        zoneIDs.append(zoneID)
        guard state != .noRoot else { return }
        let root = CKRecord(
            recordType: CloudKitSharingService.rootRecordType,
            recordID: CKRecord.ID(recordName: "ShareRoot", zoneID: zoneID)
        )
        records[root.recordID] = root
        guard state != .unshared else { return }
        let share = CKShare(rootRecord: root)
        if state == .shared { records[share.recordID] = share }
    }

    func fetch(_ recordID: CKRecord.ID) throws -> CKRecord {
        let kind = recordID.recordName == "ShareRoot" ? "ShareRoot" : "share"
        if let failure = failures["\(recordID.zoneID.zoneName)/\(kind)"] { throw failure }
        guard let record = records[recordID] else { throw CKError(.unknownItem) }
        return record
    }

    func discover() async throws -> [String] {
        try await CloudKitSharingService.stoppedShareZoneNames(
            zoneIDs: { self.zoneIDs },
            fetchRecord: { try self.fetch($0) }
        )
    }

    func reuse(
        _ zoneName: String,
        recreateZone: () -> Void
    ) async throws -> (root: CKRecord, share: CKShare)? {
        try await CloudKitSharingService.reusableShare(
            zoneID: CKRecordZone.ID(zoneName: zoneName),
            fetchRecord: { try self.fetch($0) },
            recreateZone: { recreateZone() }
        )
    }
}

@MainActor
private final class Fixture {
    let defaults: UserDefaults
    var deletedZones: [String] = []
    private let suite = "stopped-share-zones-\(UUID().uuidString)"
    private let container: ModelContainer
    var context: ModelContext { container.mainContext }

    init() throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let configuration = ModelConfiguration(schema: BookLoomApp.appSchema, isStoredInMemoryOnly: true)
        container = try ModelContainer(for: BookLoomApp.appSchema, configurations: [configuration])
    }

    deinit { UserDefaults.standard.removePersistentDomain(forName: suite) }

    func insertClub(shareIsActive: Bool) throws -> BookClub {
        let club = BookClub(name: "Club")
        club.shareIsActive = shareIsActive
        context.insert(club)
        try context.save()
        return club
    }

    func cleanUp(found: [String], checkFailure: Error? = nil) async throws {
        try await BookLoomDataReset.cleanUpStoppedZones(
            context: context,
            defaults: defaults,
            findStoppedZones: {
                if let checkFailure { throw checkFailure }
                return found
            },
            hasRemoteShare: { _ in false },
            deleteZone: { self.deletedZones.append($0) }
        )
    }
}

@MainActor
private final class Identity: ResetMemberIdentity {
    var name = "Owner"
    var memberID = "owner"
}

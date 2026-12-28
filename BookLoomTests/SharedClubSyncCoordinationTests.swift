import CloudKit
import Foundation
import SwiftData
import XCTest
@testable import BookLoom

/// Coordination-level tests for `SharedClubSync` and `SharedClubSyncStatus`.
///
/// `SharedClubSync`'s CloudKit I/O (publish/fetch) cannot run in CI — there is
/// no signed container or accepted share — so these tests exercise the pure
/// decision logic that surrounds the network boundary:
///   * the `Features.cloudKitSharing` short-circuit guards (which are `false`
///     under XCTest, so the network Task never starts and local rows are left
///     untouched);
///   * `saveAndPublish`'s synchronous cover-data cleanup + save, which runs
///     regardless of the feature flag;
///   * `synchronizeSharedClubs`'s fetch-then-iterate over the local store;
///   * authorization failures abort before local merge mutations;
///   * `SharedClubSyncStatus`'s record/clear/dedup coordination.
@MainActor
final class SharedClubSyncCoordinationTests: XCTestCase {
    // Status assertions key on each club's random `cloudZoneName` (a fresh
    // UUID per `BookClub`), so a recorded failure can never collide with
    // another test's zone — no shared-singleton reset is needed between tests.

    // The hosted app shares this defaults domain: restore its markers.
    private var savedPendingZones: [String]?

    override func setUp() async throws {
        savedPendingZones = UserDefaults.standard.stringArray(forKey: PendingPublishStore.key)
        UserDefaults.standard.removeObject(forKey: PendingPublishStore.key)
    }

    override func tearDown() async throws {
        UserDefaults.standard.set(savedPendingZones, forKey: PendingPublishStore.key)
    }

    // MARK: - Pending publish retry

    func test_failedPublish_marksZonePendingAndRecordsFailure() async throws {
        let (context, club) = try makeStoredSharedClub()
        let service = FlakyPublishSnapshotService()

        await publish(club, context: context, service: service)

        XCTAssertTrue(PendingPublishStore.contains(club.cloudZoneName))
        XCTAssertEqual(SharedClubSyncStatus.shared.issue(for: club)?.title, "Working offline")
    }

    func test_refreshIfNeeded_retriesPendingPublishBeforeFetchingUntilItSucceeds() async throws {
        let (context, club) = try makeStoredSharedClub()
        let service = FlakyPublishSnapshotService()
        await publish(club, context: context, service: service)

        service.events = []
        await refresh(club, context: context, service: service)

        XCTAssertEqual(service.events, ["publish", "fetch"])
        XCTAssertTrue(PendingPublishStore.contains(club.cloudZoneName))
        XCTAssertEqual(SharedClubSyncStatus.shared.issue(for: club)?.title, "Working offline")

        service.events = []
        service.publishError = nil
        await refresh(club, context: context, service: service)

        // The merge may bind the owner and publish once more afterwards.
        XCTAssertEqual(Array(service.events.prefix(2)), ["publish", "fetch"])
        await SharedClubSync.waitForPendingPublishes(zoneName: club.cloudZoneName)
        XCTAssertFalse(PendingPublishStore.contains(club.cloudZoneName))
        XCTAssertNil(SharedClubSyncStatus.shared.issue(for: club))
    }

    /// Full iCloud storage blocks writes but not reads.
    func test_refreshIfNeeded_mergesRemoteChangesWhilePublishKeepsFailing() async throws {
        let (context, club) = try makeStoredSharedClub()
        let service = FlakyPublishSnapshotService()
        service.publishError = nil
        await publish(club, context: context, service: service)
        service.publishError = CKError(.quotaExceeded)
        await publish(club, context: context, service: service)

        let remoteContext = try makeContext()
        let remoteClub = makeActiveSharedClub()
        remoteContext.insert(remoteClub)
        let book = BookSubmission(title: "Piranesi", submittedBy: "Sam", submittedByMemberID: "member-sam")
        remoteClub.addSubmission(book)
        try remoteContext.save()
        service.accept(MemberShareSnapshotStore.snapshot(
            from: remoteClub, context: remoteContext, authorMemberID: "member-sam",
            authorName: "Sam", includeClubMeta: false
        ))

        let result = await SharedClubSync.refreshResult(
            club,
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve",
            service: service,
            isEnabled: true
        )

        XCTAssertEqual(result.outcome, .newData)
        XCTAssertEqual(club.submissions?.map(\.title), ["Piranesi"])
        XCTAssertTrue(PendingPublishStore.contains(club.cloudZoneName))
        XCTAssertEqual(SharedClubSyncStatus.shared.issue(for: club)?.title, "iCloud storage is full")
    }

    func test_refreshIfNeeded_keepsPublishFailureWhenFetchAlsoFails() async throws {
        let (context, club) = try makeStoredSharedClub()
        let service = FlakyPublishSnapshotService()
        service.publishError = CKError(.quotaExceeded)
        service.fetchError = CKError(.notAuthenticated)

        await publish(club, context: context, service: service)
        let result = await SharedClubSync.refreshResult(
            club,
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve",
            service: service,
            isEnabled: true
        )

        XCTAssertEqual(result.outcome, .failed)
        XCTAssertTrue(result.isAvailable)
        XCTAssertEqual(SharedClubSyncStatus.shared.issue(for: club)?.title, "iCloud storage is full")
    }

    func test_pushRefreshFetchesAgainAfterAnOlderRefresh() async throws {
        let (context, club) = try makeStoredSharedClub()
        let service = FlakyPublishSnapshotService()
        let (captured, capture) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let captureDeadline = Task {
            try? await Task.sleep(for: .seconds(5))
            capture.finish()
        }
        defer { captureDeadline.cancel() }
        service.duringFetch = {
            capture.yield(())
            var releaseIterator = released.makeAsyncIterator()
            _ = await releaseIterator.next()
        }
        let older = Task { @MainActor in
            await SharedClubSync.refreshResult(
                club, context: context, localMemberID: "member-eve", localMemberName: "Eve",
                service: service, isEnabled: true
            )
        }

        var captureIterator = captured.makeAsyncIterator()
        guard await captureIterator.next() != nil else {
            XCTFail("The older refresh did not reach its fetch")
            return
        }
        captureDeadline.cancel()
        service.accept(MemberShareSnapshotStore.snapshot(
            from: club, context: context, authorMemberID: "member-eve",
            authorName: "Eve", includeClubMeta: true
        ))
        let (starting, start) = AsyncStream<Void>.makeStream()
        let push = Task { @MainActor in
            start.yield(())
            return await SharedClubSync.refreshResult(
                club, context: context, localMemberID: "member-eve", localMemberName: "Eve",
                service: service, isEnabled: true, refreshAfterActive: true
            )
        }
        var startIterator = starting.makeAsyncIterator()
        _ = await startIterator.next()
        release.finish()

        let olderResult = await older.value
        let pushResult = await push.value
        XCTAssertEqual(olderResult.outcome, .failed)
        XCTAssertEqual(pushResult.outcome, .newData)
        XCTAssertEqual(service.events.filter { $0 == "fetch" }.count, 2)
    }

    func test_pushRefreshRetriesWhenItsReadIsOvertakenByPublish() async throws {
        let (context, club) = try makeStoredSharedClub()
        let service = FlakyPublishSnapshotService()
        service.publishError = nil
        service.duringFetch = { [unowned self] in
            await publish(club, context: context, service: service)
        }

        let result = await SharedClubSync.refreshResult(
            club, context: context, localMemberID: "member-eve", localMemberName: "Eve",
            service: service, isEnabled: true, refreshAfterActive: true
        )

        XCTAssertEqual(Array(service.events.prefix(3)), ["fetch", "publish", "fetch"])
        XCTAssertEqual(result.outcome, .newData)
    }

    func test_refreshIfNeeded_ignoresBatchFetchedBeforeAConcurrentPublishSucceeded() async throws {
        let (context, club) = try makeStoredSharedClub()
        let service = FlakyPublishSnapshotService()
        await publish(club, context: context, service: service)
        service.duringFetch = { [unowned self] in
            service.publishError = nil
            await publish(club, context: context, service: service)
        }

        await refresh(club, context: context, service: service)

        XCTAssertFalse(PendingPublishStore.contains(club.cloudZoneName))
        // Merging the older, empty batch would report untrusted Club data.
        XCTAssertNil(SharedClubSyncStatus.shared.issue(for: club))
    }

    func test_refreshIfNeeded_ignoresBatchOvertakenByAPublishThatStartedDuringTheFetch() async throws {
        let (context, club) = try makeStoredSharedClub()
        let service = FlakyPublishSnapshotService()
        service.publishError = nil
        service.duringFetch = { [unowned self] in
            await publish(club, context: context, service: service)
        }

        await refresh(club, context: context, service: service)

        XCTAssertEqual(service.events, ["fetch", "publish"])
        XCTAssertNil(SharedClubSyncStatus.shared.issue(for: club))
    }

    func test_refreshIfNeeded_ignoresBatchWhileAPublishThatStartedDuringTheFetchIsRunning() async throws {
        let (context, club) = try makeStoredSharedClub()
        let service = FlakyPublishSnapshotService()
        service.publishError = nil
        service.duringFetch = {
            SharedClubSync.publishIfNeeded(
                club, context: context, localMemberID: "member-eve", localMemberName: "Eve",
                service: service, isEnabled: true
            )
        }

        // Authorizing the older, empty batch would report the share unavailable.
        let isAvailable = await refresh(club, context: context, service: service)

        XCTAssertTrue(isAvailable)
        await SharedClubSync.waitForPendingPublishes(zoneName: club.cloudZoneName)
        XCTAssertFalse(PendingPublishStore.contains(club.cloudZoneName))
    }

    func test_refreshIfNeeded_keepsClubWhenAPublishOvertookAMissingZoneResponse() async throws {
        let (context, club) = try makeStoredSharedClub()
        club.ownerUserRecordName = "cloud-owner"
        let service = FlakyPublishSnapshotService()
        service.publishError = nil
        service.fetchError = CKError(.zoneNotFound)
        service.duringFetch = { [unowned self] in
            await publish(club, context: context, service: service)
        }

        let isAvailable = await refresh(club, context: context, service: service)

        XCTAssertTrue(isAvailable)
        XCTAssertEqual(try context.fetch(FetchDescriptor<BookClub>()).count, 1)
    }

    /// A zone that is gone fails every retry; that must not stop the orphaned
    /// local club from being removed.
    func test_refreshIfNeeded_removesClubWhoseZoneIsGoneDespitePendingPublish() async throws {
        let (context, club) = try makeStoredSharedClub()
        club.ownerUserRecordName = "cloud-owner"
        let zoneName = club.cloudZoneName
        let service = FlakyPublishSnapshotService()
        service.publishError = CKError(.zoneNotFound)
        service.fetchError = CKError(.zoneNotFound)
        await publish(club, context: context, service: service)

        let isAvailable = await refresh(club, context: context, service: service)

        XCTAssertFalse(isAvailable)
        XCTAssertTrue(try context.fetch(FetchDescriptor<BookClub>()).isEmpty)
        XCTAssertFalse(PendingPublishStore.contains(zoneName))
        try context.save()
        XCTAssertTrue(try context.fetch(FetchDescriptor<BookClub>()).isEmpty)
    }

    /// The owner may have stopped sharing on another device before SwiftData
    /// delivered that change here, so a missing zone must not delete the club.
    func test_refreshResult_keepsOwnerClubWhenZoneIsMissing() async throws {
        for errorCode in [CKError.Code.zoneNotFound, .unknownItem] {
            for hasUnsentEdit in [false, true] {
                let (context, club) = try makeStoredSharedClub()
                club.addSubmission(BookSubmission(
                    title: "Piranesi", submittedBy: "Eve", submittedByMemberID: "member-eve"
                ))
                club.addMeeting(ClubMeeting(title: "Monthly", hostName: "Eve"))
                try context.save()
                let zoneName = club.cloudZoneName
                seedPerZoneOverrides(zoneName: zoneName)
                defer { SharedClubSync.clearLocalZoneSyncState(zoneName: zoneName) }
                if hasUnsentEdit { PendingPublishStore.insert(zoneName) }
                let service = FlakyPublishSnapshotService()
                service.publishError = CKError(errorCode)
                service.fetchError = CKError(errorCode)

                let result = await SharedClubSync.refreshResult(
                    club, context: context, localMemberID: "member-eve", localMemberName: "Eve",
                    service: service, isEnabled: true
                )

                guard case .skipped = result else {
                    XCTFail("The owner's club must be left alone, got \(result)")
                    return
                }
                XCTAssertEqual(service.events, hasUnsentEdit ? ["publish", "fetch"] : ["fetch"])
                XCTAssertTrue(club.shareIsActive)
                XCTAssertFalse(context.hasChanges)
                XCTAssertTrue(club.isAttachedToContext)
                XCTAssertEqual(club.submissions?.map(\.title), ["Piranesi"])
                XCTAssertEqual(club.meetings?.count, 1)
                XCTAssertEqual(PendingPublishStore.contains(zoneName), hasUnsentEdit)
                XCTAssertEqual(perZoneOverrideCounts(zoneName: zoneName), [1, 1, 1, 1, 1])
            }
        }
    }

    func test_refreshResultDiscardsAnUnsavedOrphanBeforeCallerAutosaves() async throws {
        let context = try makeContext()
        let club = makeActiveSharedClub()
        club.ownerUserRecordName = "cloud-owner"
        context.insert(club)
        let zoneName = club.cloudZoneName
        seedPerZoneOverrides(zoneName: zoneName)
        defer { SharedClubSync.clearLocalZoneSyncState(zoneName: zoneName) }

        let result = await SharedClubSync.refreshResult(
            club, context: context, localMemberID: "member-eve", localMemberName: "Eve",
            service: MissingZoneSnapshotService(), isEnabled: true
        )

        guard case .removed = result else {
            XCTFail("An unsaved orphan must be discarded")
            return
        }
        try context.save()
        XCTAssertTrue(try context.fetch(FetchDescriptor<BookClub>()).isEmpty)
        XCTAssertEqual(perZoneOverrideCounts(zoneName: zoneName), [0, 0, 0, 0, 0])
    }

    func test_refreshIfNeeded_clearsPerZoneOverridesWhenZoneIsRemoved() async throws {
        let (context, club) = try makeStoredSharedClub()
        club.ownerUserRecordName = "cloud-owner"
        let zoneName = club.cloudZoneName
        seedPerZoneOverrides(zoneName: zoneName)
        XCTAssertEqual(perZoneOverrideCounts(zoneName: zoneName), [1, 1, 1, 1, 1])
        defer { SharedClubSync.clearLocalZoneSyncState(zoneName: zoneName) }

        let isAvailable = await refresh(club, context: context, service: MissingZoneSnapshotService())

        XCTAssertFalse(isAvailable)
        XCTAssertEqual(perZoneOverrideCounts(zoneName: zoneName), [0, 0, 0, 0, 0])
    }

    func test_refreshResult_preservesPerZoneOverridesWhenOrphanDeletionSaveFails() async throws {
        for hasPendingEdit in [false, true] {
            let (context, club) = try makeStoredSharedClub()
            club.ownerUserRecordName = "cloud-owner"
            try context.save()
            let clubID = club.persistentModelID
            let zoneName = club.cloudZoneName
            let otherClub = BookClub(name: "Other Club")
            if hasPendingEdit { context.insert(otherClub) }
            seedPerZoneOverrides(zoneName: zoneName)
            defer { SharedClubSync.clearLocalZoneSyncState(zoneName: zoneName) }

            let result = await SharedClubSync.refreshResult(
                club, context: context, localMemberID: "member-eve", localMemberName: "Eve",
                service: MissingZoneSnapshotService(), isEnabled: true,
                saveOrphanDeletion: { _ in throw CocoaError(.fileWriteOutOfSpace) }
            )

            guard case .failed(false) = result else {
                XCTFail("Expected a failed orphan deletion")
                return
            }
            XCTAssertEqual(perZoneOverrideCounts(zoneName: zoneName), [1, 1, 1, 1, 1])
            XCTAssertEqual(context.hasChanges, hasPendingEdit)
            try context.save()
            let surviving = try context.fetch(FetchDescriptor<BookClub>())
            XCTAssertTrue(surviving.contains { $0.persistentModelID == clubID })
            if hasPendingEdit { XCTAssertTrue(surviving.contains { $0 === otherClub }) }
        }
    }

    func test_cleanupBeforeDelete_clearsPendingPublishMarker() async throws {
        let club = makeActiveSharedClub()
        PendingPublishStore.insert(club.cloudZoneName)
        PendingPublishStore.insert("another-zone")

        try await SharedClubSync.cleanupBeforeDeleteThrowing(
            ClubCleanupTarget(club, localMemberID: "member-eve"),
            localMemberID: "member-eve"
        )

        XCTAssertFalse(PendingPublishStore.contains(club.cloudZoneName))
        XCTAssertTrue(PendingPublishStore.contains("another-zone"))
    }

    func test_cleanupBeforeDelete_ownerDeletesZoneAndClearsLocalSyncState() async throws {
        let club = makeActiveSharedClub()
        let zoneName = club.cloudZoneName
        seedLocalSyncState(zoneName: zoneName)
        defer { SharedClubSync.clearLocalZoneSyncState(zoneName: zoneName) }
        var deletedZones: [String] = []

        try await SharedClubSync.cleanupBeforeDeleteThrowing(
            ClubCleanupTarget(club, localMemberID: "member-eve"),
            localMemberID: "member-eve",
            isEnabled: true,
            deleteSharedZone: { deletedZones.append($0) },
            leaveShare: { _, _, _ in XCTFail("Owner cleanup must delete the zone") }
        )

        XCTAssertEqual(deletedZones, [zoneName])
        assertLocalSyncStateCleared(zoneName: zoneName)
    }

    func test_cleanupBeforeDelete_participantLeavesWithCapturedAndCurrentIDsAndClearsLocalSyncState() async throws {
        let club = makeActiveSharedClub()
        club.ownerUserRecordName = "cloud-owner"
        club.memberIdentityBindings = ["member-eve-phone": "cloud-eve", "member-eve-mac": "cloud-eve"]
        let target = ClubCleanupTarget(club, localMemberID: "member-eve-phone")
        let zoneName = target.zoneName
        seedLocalSyncState(zoneName: zoneName)
        defer { SharedClubSync.clearLocalZoneSyncState(zoneName: zoneName) }
        var leaveCalls = 0

        try await SharedClubSync.cleanupBeforeDeleteThrowing(
            target,
            localMemberID: "member-eve-current",
            isEnabled: true,
            deleteSharedZone: { _ in XCTFail("Participant cleanup must leave the share") },
            leaveShare: { zone, owner, memberIDs in
                leaveCalls += 1
                XCTAssertEqual(zone, zoneName)
                XCTAssertEqual(owner, "cloud-owner")
                XCTAssertEqual(memberIDs, ["member-eve-phone", "member-eve-mac", "member-eve-current"])
            }
        )

        XCTAssertEqual(leaveCalls, 1)
        assertLocalSyncStateCleared(zoneName: zoneName)
    }

    func test_cleanupBeforeDelete_transientCloudKitFailurePreservesLocalSyncState() async throws {
        let club = makeActiveSharedClub()
        let zoneName = club.cloudZoneName
        seedLocalSyncState(zoneName: zoneName)
        defer { SharedClubSync.clearLocalZoneSyncState(zoneName: zoneName) }
        let originalIssue = try XCTUnwrap(SharedClubSyncStatus.shared.issue(forZone: zoneName))

        do {
            try await SharedClubSync.cleanupBeforeDeleteThrowing(
                ClubCleanupTarget(club, localMemberID: "member-eve"),
                localMemberID: "member-eve",
                isEnabled: true,
                deleteSharedZone: { _ in throw CKError(.serviceUnavailable) },
                leaveShare: { _, _, _ in XCTFail("Owner cleanup must delete the zone") }
            )
            XCTFail("Expected the transient CloudKit error to be rethrown")
        } catch let error as CKError {
            XCTAssertEqual(error.code, .serviceUnavailable)
        }

        XCTAssertEqual(perZoneOverrideCounts(zoneName: zoneName), [1, 1, 1, 1, 1])
        XCTAssertTrue(PendingPublishStore.contains(zoneName))
        XCTAssertEqual(SharedClubSyncStatus.shared.issue(forZone: zoneName), originalIssue)
    }

    func test_cleanupBeforeDelete_confirmedCloudKitRemovalClearsLocalSyncState() async throws {
        for code: CKError.Code in [.zoneNotFound, .unknownItem] {
            let club = makeActiveSharedClub()
            let zoneName = club.cloudZoneName
            seedLocalSyncState(zoneName: zoneName)
            defer { SharedClubSync.clearLocalZoneSyncState(zoneName: zoneName) }
            var deletedZones: [String] = []

            try await SharedClubSync.cleanupBeforeDeleteThrowing(
                ClubCleanupTarget(club, localMemberID: "member-eve"),
                localMemberID: "member-eve",
                isEnabled: true,
                deleteSharedZone: { zone in
                    deletedZones.append(zone)
                    throw CKError(code)
                },
                leaveShare: { _, _, _ in XCTFail("Owner cleanup must delete the zone") }
            )

            XCTAssertEqual(deletedZones, [zoneName])
            assertLocalSyncStateCleared(zoneName: zoneName)
        }
    }

    func test_cleanupBeforeDelete_drainsActivePublishAndDropsFollowUps() async throws {
        let (context, club) = try makeStoredSharedClub()
        club.ownerUserRecordName = "cloud-owner"
        let target = ClubCleanupTarget(club, localMemberID: "member-eve")
        let service = FlakyPublishSnapshotService()
        service.publishError = nil
        let publishStarted = expectation(description: "The initial publish reached CloudKit")
        let releasePublish = AsyncStream<Void>.makeStream()
        defer { releasePublish.continuation.finish() }
        service.duringPublish = {
            publishStarted.fulfill()
            for await _ in releasePublish.stream {}
            service.events.append("publish finished")
        }

        func queuePublish() {
            SharedClubSync.publishIfNeeded(
                club, context: context, localMemberID: "member-eve", localMemberName: "Eve",
                service: service, isEnabled: true
            )
        }

        queuePublish()
        guard await XCTWaiter.fulfillment(of: [publishStarted], timeout: 5) == .completed else {
            XCTFail("The initial publish did not start")
            return
        }
        queuePublish()

        let cleanupStarted = AsyncStream<Void>.makeStream()
        let cleanup = Task { @MainActor in
            cleanupStarted.continuation.finish()
            try await SharedClubSync.cleanupBeforeDeleteThrowing(
                target,
                localMemberID: "member-eve",
                isEnabled: true,
                deleteSharedZone: { _ in XCTFail("Participant cleanup must leave the share") },
                leaveShare: { _, _, _ in
                    service.events.append("cleanup")
                    XCTAssertTrue(PendingPublishStore.contains(target.zoneName))
                    queuePublish()
                    await SharedClubSync.waitForPendingPublishes(zoneName: target.zoneName)
                    throw CKError(.networkUnavailable)
                }
            )
        }
        for await _ in cleanupStarted.stream {}
        XCTAssertEqual(service.events, ["publish"])
        releasePublish.continuation.finish()

        do {
            try await cleanup.value
            XCTFail("Expected the injected CloudKit failure")
        } catch let error as CKError {
            XCTAssertEqual(error.code, .networkUnavailable)
        }

        XCTAssertEqual(service.events, ["publish", "publish finished", "cleanup"])
        XCTAssertTrue(PendingPublishStore.contains(target.zoneName))
        await publish(club, context: context, service: service)
        XCTAssertEqual(service.events, ["publish", "publish finished", "cleanup", "publish"])
        XCTAssertFalse(PendingPublishStore.contains(target.zoneName))
    }

    func test_publishIfNeeded_skipsZoneWithCommittedResetCleanup() async throws {
        let (context, staleClub) = try makeStoredSharedClub()
        let target = ClubCleanupTarget(staleClub, localMemberID: "member-eve")
        let service = FlakyPublishSnapshotService()
        service.publishError = nil

        let defaults = UserDefaults.standard
        let key = BookLoomDataReset.pendingCleanupKey
        let saved = defaults.object(forKey: key)
        defer { defaults.set(saved, forKey: key) }
        let batch = BookLoomDataReset.PendingCleanup(targets: [target], memberID: "member-eve", isCommitted: true)
        defaults.set(try JSONEncoder().encode([batch]), forKey: key)

        await publish(staleClub, context: context, service: service)

        XCTAssertTrue(service.events.isEmpty)
        XCTAssertFalse(PendingPublishStore.contains(target.zoneName))

        // Once the cleanup marker is removed, a fresh join can publish again.
        defaults.removeObject(forKey: key)
        await publish(staleClub, context: context, service: service)
        XCTAssertEqual(service.events, ["publish"])
    }

    func test_clearOwnedDefaults_removesPendingPublishMarkers() {
        // The hosted app shares this defaults domain: put everything back.
        let defaults = UserDefaults.standard
        let saved = defaults.dictionaryRepresentation().filter { $0.key.hasPrefix("net.shadowpuppet.BookLoom.") }
        defer { saved.forEach { defaults.set($0.value, forKey: $0.key) } }
        PendingPublishStore.insert("zone")

        BookLoomDataReset.clearOwnedDefaults()

        XCTAssertFalse(PendingPublishStore.contains("zone"))
    }

    // MARK: - Feature-flag short-circuit

    /// Under XCTest, `Features.cloudKitSharing` is `false`. This is the gate
    /// the whole sync surface depends on; if it ever flips on in the test
    /// runner the publish/refresh paths would try to touch CloudKit and trap.
    func test_cloudKitSharingIsDisabledUnderTests() {
        XCTAssertFalse(Features.cloudKitSharing, "Sync paths must stay gated off in the test runner")
    }

    /// With sharing disabled, `publishIfNeeded` must return without mutating
    /// the club or recording a failure — no snapshot timestamp is stamped and
    /// no background Task is started.
    func test_publishIfNeeded_noOpsWhenSharingDisabled() throws {
        let context = try makeContext()
        let club = makeActiveSharedClub()
        context.insert(club)
        try context.save()

        SharedClubSync.publishIfNeeded(
            club,
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve"
        )

        XCTAssertNil(club.lastSharedSnapshotAt, "No snapshot timestamp should be stamped while sharing is off")
        XCTAssertNil(SharedClubSyncStatus.shared.issue(for: club), "A short-circuited publish must not record a failure")
    }

    func test_publishIfNeeded_noOpsForDeletedClub() throws {
        let (context, club) = try makeStoredSharedClub()
        let zoneName = club.cloudZoneName
        context.delete(club)
        try context.save()
        XCTAssertNil(club.modelContext)

        SharedClubSync.publishIfNeeded(
            club,
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve",
            service: FlakyPublishSnapshotService(),
            isEnabled: true
        )

        XCTAssertFalse(PendingPublishStore.contains(zoneName))
        XCTAssertNil(SharedClubSyncStatus.shared.issue(forZone: zoneName))
    }

    func test_refreshIfNeeded_doesNotPublishOrRecordFailureWhenClubDeletedDuringParticipantCountFetch() async throws {
        let (context, club) = try makeStoredSharedClub()
        club.creatorMemberID = "member-owner"
        try context.save()
        let zoneName = club.cloudZoneName
        let service = SuspendedParticipantCountSnapshotService(
            batch: ownerBatch(for: club)
        )
        let refreshTask = Task { @MainActor in
            await SharedClubSync.refreshIfNeeded(
                club,
                context: context,
                localMemberID: "member-owner",
                localMemberName: "Owner",
                service: service,
                isEnabled: true
            )
        }

        guard await XCTWaiter.fulfillment(of: [service.participantCountRequested], timeout: 5) == .completed else {
            XCTFail("Refresh did not reach the suspended participant-count fetch")
            service.releaseParticipantCount()
            _ = await refreshTask.value
            return
        }

        XCTAssertEqual(club.memberIdentityBindings["member-owner"], "owner-user")
        context.delete(club)
        try context.save()
        XCTAssertNil(club.modelContext)
        service.releaseParticipantCount()
        _ = await refreshTask.value

        XCTAssertFalse(PendingPublishStore.contains(zoneName))
        XCTAssertNil(SharedClubSyncStatus.shared.issue(forZone: zoneName))
    }

    /// `refreshIfNeeded` is `async`; with sharing disabled it must return
    /// immediately without fetching, deleting the club, or recording a failure.
    func test_refreshIfNeeded_noOpsWhenSharingDisabled() async throws {
        let context = try makeContext()
        let club = makeActiveSharedClub()
        context.insert(club)
        try context.save()
        let clubID = club.persistentModelID

        await SharedClubSync.refreshIfNeeded(
            club,
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve"
        )

        let surviving = try context.fetch(FetchDescriptor<BookClub>())
        XCTAssertEqual(surviving.map(\.persistentModelID), [clubID], "A short-circuited refresh must not delete the club")
        XCTAssertNil(SharedClubSyncStatus.shared.issue(for: club))
    }

    func test_refreshIfNeeded_noOpsForInactiveShare() async throws {
        let (context, club) = try makeStoredSharedClub()
        club.shareIsActive = false
        try context.save()
        let clubID = club.persistentModelID

        let isAvailable = await SharedClubSync.refreshIfNeeded(
            club,
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve",
            service: UnexpectedSnapshotService(),
            isEnabled: true
        )

        XCTAssertTrue(isAvailable)
        let surviving = try context.fetch(FetchDescriptor<BookClub>())
        XCTAssertEqual(surviving.map(\.persistentModelID), [clubID])
    }

    func test_publishIfNeeded_noOpsForInactiveShare() async throws {
        let (context, club) = try makeStoredSharedClub()
        club.shareIsActive = false
        try context.save()

        SharedClubSync.publishIfNeeded(
            club,
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve",
            service: UnexpectedSnapshotService(),
            isEnabled: true
        )

        XCTAssertFalse(PendingPublishStore.contains(club.cloudZoneName))
        await SharedClubSync.waitForPendingPublishes(zoneName: club.cloudZoneName)
    }

    func test_publishIfNeeded_noOpsForEmptyLocalMemberID() async throws {
        let (context, club) = try makeStoredSharedClub()

        SharedClubSync.publishIfNeeded(
            club,
            context: context,
            localMemberID: "",
            localMemberName: "Eve",
            service: UnexpectedSnapshotService(),
            isEnabled: true
        )

        XCTAssertFalse(PendingPublishStore.contains(club.cloudZoneName))
        await SharedClubSync.waitForPendingPublishes(zoneName: club.cloudZoneName)
    }

    func test_synchronizeIfNeeded_noOpsForInactiveShare() async throws {
        let (context, club) = try makeStoredSharedClub()
        club.shareIsActive = false
        try context.save()

        await SharedClubSync.synchronizeIfNeeded(
            club,
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve",
            service: UnexpectedSnapshotService(),
            isEnabled: true
        )

        XCTAssertFalse(PendingPublishStore.contains(club.cloudZoneName))
    }

    /// A missing provenance-verified owner snapshot must fail the whole batch
    /// before the canonical merge can interpret the absence of remote rows as
    /// deletions. This protects existing content when an attacker overwrites,
    /// hides, or replaces records in a legacy public share.
    func test_refreshIfNeeded_rejectsUntrustedBatchWithoutMutatingLocalRows() async throws {
        let context = try makeContext()
        let club = makeActiveSharedClub()
        let submission = BookSubmission(title: "Keep Me", coverURL: "")
        context.insert(club)
        context.insert(submission)
        club.addSubmission(submission)
        try context.save()
        let submissionID = submission.persistentModelID

        await SharedClubSync.refreshIfNeeded(
            club,
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve",
            service: UntrustedBatchSnapshotService(),
            isEnabled: true
        )

        let surviving = try context.fetch(FetchDescriptor<BookSubmission>())
        XCTAssertEqual(surviving.map(\.persistentModelID), [submissionID])
        XCTAssertNotNil(SharedClubSyncStatus.shared.issue(for: club))
    }

    func test_refreshResult_rollsBackFailedMergeBeforeUnrelatedSave() async throws {
        let (context, club) = try makeStoredSharedClub()
        club.ownerUserRecordName = "owner-user"
        club.creatorMemberID = "previous-creator"
        let old = BookSubmission(title: "Previously synced", coverURL: "")
        old.selectionID = "old-remote-book"
        old.submittedByMemberID = "member-owner"
        context.insert(old)
        club.addSubmission(old)
        try context.save()
        let oldID = old.persistentModelID
        let zone = club.cloudZoneName
        defer { SharedClubSync.clearLocalZoneSyncState(zoneName: zone) }
        let service = CapturingAuthorizedBatchSnapshotService(batch: ownerBatch(for: club))
        var saveCalls = 0

        let result = await SharedClubSync.refreshResult(
            club, context: context, localMemberID: "member-eve", localMemberName: "Eve",
            service: service, isEnabled: true,
            saveMergedSnapshot: {
                saveCalls += 1
                XCTAssertEqual(club.creatorMemberID, "member-owner")
                XCTAssertTrue(context.deletedModelsArray.contains { $0.persistentModelID == oldID })
                throw CocoaError(.fileWriteOutOfSpace)
            }
        )

        guard case .failed(true) = result else { return XCTFail("Expected a failed merge") }
        XCTAssertEqual(saveCalls, 1)
        XCTAssertFalse(context.hasChanges)
        XCTAssertTrue(club.memberIdentityBindings.isEmpty)
        XCTAssertEqual(club.creatorMemberID, "previous-creator")
        XCTAssertNil(club.lastSharedSnapshotAt)
        XCTAssertNotNil(SharedClubSyncStatus.shared.issue(forZone: zone))

        context.insert(BookClub(name: "Unrelated edit"))
        try context.save()
        XCTAssertEqual(try context.fetch(FetchDescriptor<BookSubmission>()).map(\.persistentModelID), [oldID])
    }

    func test_refreshIfNeeded_keepsNewlyAcceptedClubWhileZoneMaterializes() async throws {
        let context = try makeContext()
        let club = makeActiveSharedClub(name: "Just Joined")
        club.ownerUserRecordName = "cloud-owner"
        club.shareAwaitingInitialSync = true
        context.insert(club)
        try context.save()
        let clubID = club.persistentModelID

        let isAvailable = await SharedClubSync.refreshIfNeeded(
            club,
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve",
            service: MissingZoneSnapshotService(),
            isEnabled: true
        )

        XCTAssertTrue(isAvailable, "An accepted share remains locally available during CloudKit materialization")
        XCTAssertTrue(club.shareAwaitingInitialSync)
        XCTAssertEqual(try context.fetch(FetchDescriptor<BookClub>()).map(\.persistentModelID), [clubID])
    }

    func test_refreshIfNeeded_removesPreviouslyMaterializedClubWhenZoneDisappears() async throws {
        let context = try makeContext()
        let club = makeActiveSharedClub(name: "Revoked Club")
        club.ownerUserRecordName = "cloud-owner"
        club.shareAwaitingInitialSync = false
        context.insert(club)
        try context.save()

        let isAvailable = await SharedClubSync.refreshIfNeeded(
            club,
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve",
            service: MissingZoneSnapshotService(),
            isEnabled: true
        )

        XCTAssertFalse(isAvailable)
        XCTAssertTrue(try context.fetch(FetchDescriptor<BookClub>()).isEmpty, "A real revoke must still clear the orphaned local club")
    }

    func test_refreshIfNeeded_clearsMaterializationMarkerAfterFirstSuccessfulFetch() async throws {
        let context = try makeContext()
        let club = makeActiveSharedClub(name: "Ready Club")
        club.ownerUserRecordName = "cloud-owner"
        club.shareAwaitingInitialSync = true
        context.insert(club)
        try context.save()
        let ownerSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-owner",
            authorName: "Owner",
            clubMeta: .init(
                name: "Ready Club",
                createdAt: club.createdAt,
                cloudZoneName: club.cloudZoneName,
                shareParticipantCount: 2,
                creatorMemberID: "member-owner",
                adminMemberIDs: [],
                removedMemberIDs: [],
                memberIdentityBindings: [.init(memberID: "member-owner", cloudKitUserRecordName: "cloud-owner")],
                metadataUpdatedAt: Date(timeIntervalSince1970: 5_000),
                inviteURLString: nil,
                nameUpdatedAt: Date(timeIntervalSince1970: 5_000)
            )
        )
        let service = CapturingAuthorizedBatchSnapshotService(
            batch: MemberSnapshotBatch(
                ownerUserRecordName: "cloud-owner",
                approvedParticipantUserRecordNames: ["cloud-owner"],
                snapshots: [envelope(ownerSnapshot, creator: "cloud-owner")]
            )
        )

        let isAvailable = await SharedClubSync.refreshIfNeeded(
            club,
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve",
            service: service,
            isEnabled: true
        )

        XCTAssertTrue(isAvailable)
        XCTAssertFalse(club.shareAwaitingInitialSync)
    }

    func test_refreshIfNeeded_reconcilesRemoteOwnerMetaBeforePublishingNewBinding() async throws {
        let context = try makeContext()
        let club = makeActiveSharedClub(name: "Stale Local Name")
        club.creatorMemberID = "member-owner"
        club.adminMemberIDs = ["member-stale-admin"]
        club.memberIdentityBindings = ["member-owner": "cloud-owner"]
        club.clubMetaUpdatedAt = Date(timeIntervalSince1970: 2_000)
        context.insert(club)
        try context.save()

        let remoteOwner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_000),
            authorMemberID: "member-owner",
            authorName: "Owner",
            clubMeta: .init(
                name: "Fresh Remote Name",
                createdAt: club.createdAt,
                cloudZoneName: club.cloudZoneName,
                shareParticipantCount: 2,
                creatorMemberID: "member-owner",
                adminMemberIDs: ["member-fresh-admin"],
                removedMemberIDs: ["member-departed"],
                memberIdentityBindings: [.init(memberID: "member-owner", cloudKitUserRecordName: "cloud-owner")],
                metadataUpdatedAt: Date(timeIntervalSince1970: 3_000),
                inviteURLString: nil,
                nameUpdatedAt: Date(timeIntervalSince1970: 3_000)
            )
        )
        let remoteMember = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_100),
            authorMemberID: "member-sam",
            authorName: "Sam"
        )
        let service = CapturingAuthorizedBatchSnapshotService(
            batch: MemberSnapshotBatch(
                ownerUserRecordName: "cloud-owner",
                approvedParticipantUserRecordNames: ["cloud-owner", "cloud-sam"],
                snapshots: [
                    envelope(remoteOwner, creator: "cloud-owner"),
                    envelope(remoteMember, creator: "cloud-sam")
                ]
            )
        )

        await SharedClubSync.refreshIfNeeded(
            club,
            context: context,
            localMemberID: "member-owner",
            localMemberName: "Owner",
            service: service,
            isEnabled: true
        )
        await SharedClubSync.waitForPendingPublishes(zoneName: club.cloudZoneName)

        XCTAssertEqual(club.name, "Fresh Remote Name")
        XCTAssertEqual(club.adminMemberIDs, ["member-fresh-admin"])
        XCTAssertEqual(club.removedMemberIDs, ["member-departed"])
        XCTAssertEqual(club.memberIdentityBindings["member-sam"], "cloud-sam")
        let publishedMeta = try XCTUnwrap(service.publishedSnapshots.last?.clubMeta)
        XCTAssertEqual(publishedMeta.name, "Fresh Remote Name")
        XCTAssertEqual(Set(publishedMeta.adminMemberIDs ?? []), ["member-fresh-admin"])
        XCTAssertEqual(Set(publishedMeta.removedMemberIDs ?? []), ["member-departed"])
    }

    func test_refreshIfNeeded_reactivatesAcceptedReinviteAndPublishesCleanMetadata() async throws {
        let context = try makeContext()
        let club = makeActiveSharedClub(name: "Sunday Pages")
        club.creatorMemberID = "member-owner"
        club.adminMemberIDs = ["member-sam-phone"]
        club.removedMemberIDs = ["member-sam-phone", "member-sam-mac"]
        club.memberIdentityBindings = [
            "member-owner": "cloud-owner",
            "member-sam-phone": "cloud-sam",
            "member-sam-mac": "cloud-sam"
        ]
        club.clubMetaUpdatedAt = Date(timeIntervalSince1970: 2_000)
        context.insert(club)
        try context.save()

        let remoteOwner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_000),
            authorMemberID: "member-owner",
            authorName: "Owner",
            clubMeta: .init(
                name: "Sunday Pages",
                createdAt: club.createdAt,
                cloudZoneName: club.cloudZoneName,
                shareParticipantCount: 2,
                creatorMemberID: "member-owner",
                adminMemberIDs: [],
                removedMemberIDs: ["member-sam-phone", "member-sam-mac"],
                memberIdentityBindings: [
                    .init(memberID: "member-owner", cloudKitUserRecordName: "cloud-owner"),
                    .init(memberID: "member-sam-phone", cloudKitUserRecordName: "cloud-sam"),
                    .init(memberID: "member-sam-mac", cloudKitUserRecordName: "cloud-sam")
                ],
                metadataUpdatedAt: Date(timeIntervalSince1970: 3_000),
                inviteURLString: nil,
                nameUpdatedAt: Date(timeIntervalSince1970: 3_000)
            )
        )
        let returningMember = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_100),
            authorMemberID: "member-sam-ipad",
            authorName: "Sam"
        )
        let service = CapturingAuthorizedBatchSnapshotService(
            batch: MemberSnapshotBatch(
                ownerUserRecordName: "cloud-owner",
                approvedParticipantUserRecordNames: ["cloud-owner", "cloud-sam"],
                snapshots: [
                    envelope(remoteOwner, creator: "cloud-owner"),
                    envelope(returningMember, creator: "cloud-sam")
                ]
            )
        )

        await SharedClubSync.refreshIfNeeded(
            club,
            context: context,
            localMemberID: "member-owner",
            localMemberName: "Owner",
            service: service,
            isEnabled: true
        )
        await SharedClubSync.waitForPendingPublishes(zoneName: club.cloudZoneName)

        XCTAssertTrue(club.removedMemberIDs.isEmpty)
        XCTAssertFalse(club.isAdmin(memberID: "member-sam-phone"))
        XCTAssertEqual(
            club.memberIdentityBindings,
            ["member-owner": "cloud-owner", "member-sam-ipad": "cloud-sam"]
        )
        XCTAssertEqual(club.knownMemberRoster["member-sam-ipad"], "Sam")
        let publishedMeta = try XCTUnwrap(service.publishedSnapshots.last?.clubMeta)
        XCTAssertTrue((publishedMeta.removedMemberIDs ?? []).isEmpty)
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: (publishedMeta.memberIdentityBindings ?? []).map {
                ($0.memberID, $0.cloudKitUserRecordName)
            }),
            ["member-owner": "cloud-owner", "member-sam-ipad": "cloud-sam"]
        )
        XCTAssertFalse((publishedMeta.adminMemberIDs ?? []).contains("member-sam-phone"))
    }

    func test_refreshIfNeeded_prunesDepartedAdminAndRepublishesCleanMetadata() async throws {
        let context = try makeContext()
        let club = makeActiveSharedClub(name: "Sunday Pages")
        club.creatorMemberID = "member-owner"
        club.adminMemberIDs = ["member-departed-phone", "member-departed-mac", "member-active-admin"]
        club.memberIdentityBindings = [
            "member-owner": "cloud-owner",
            "member-departed-phone": "cloud-departed",
            "member-departed-mac": "cloud-departed",
            "member-active-admin": "cloud-active-admin"
        ]
        club.clubMetaUpdatedAt = Date(timeIntervalSince1970: 2_000)
        context.insert(club)
        try context.save()

        let remoteOwner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_000),
            authorMemberID: "member-owner",
            authorName: "Owner",
            clubMeta: .init(
                name: "Sunday Pages",
                createdAt: club.createdAt,
                cloudZoneName: club.cloudZoneName,
                shareParticipantCount: 3,
                creatorMemberID: "member-owner",
                adminMemberIDs: ["member-departed-phone", "member-departed-mac", "member-active-admin"],
                removedMemberIDs: [],
                memberIdentityBindings: [
                    .init(memberID: "member-owner", cloudKitUserRecordName: "cloud-owner"),
                    .init(memberID: "member-departed-phone", cloudKitUserRecordName: "cloud-departed"),
                    .init(memberID: "member-departed-mac", cloudKitUserRecordName: "cloud-departed"),
                    .init(memberID: "member-active-admin", cloudKitUserRecordName: "cloud-active-admin")
                ],
                metadataUpdatedAt: Date(timeIntervalSince1970: 3_000),
                inviteURLString: nil,
                nameUpdatedAt: Date(timeIntervalSince1970: 3_000)
            )
        )
        let activeAdmin = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_100),
            authorMemberID: "member-active-admin",
            authorName: "Active Admin"
        )
        let service = CapturingAuthorizedBatchSnapshotService(
            batch: MemberSnapshotBatch(
                ownerUserRecordName: "cloud-owner",
                approvedParticipantUserRecordNames: ["cloud-owner", "cloud-active-admin"],
                snapshots: [
                    envelope(remoteOwner, creator: "cloud-owner"),
                    envelope(activeAdmin, creator: "cloud-active-admin")
                ]
            )
        )

        await SharedClubSync.refreshIfNeeded(
            club,
            context: context,
            localMemberID: "member-owner",
            localMemberName: "Owner",
            service: service,
            isEnabled: true
        )
        await SharedClubSync.waitForPendingPublishes(zoneName: club.cloudZoneName)

        XCTAssertEqual(club.adminMemberIDs, ["member-active-admin"])
        XCTAssertEqual(
            club.memberIdentityBindings,
            ["member-owner": "cloud-owner", "member-active-admin": "cloud-active-admin"]
        )
        XCTAssertGreaterThan(club.clubMetaUpdatedAt, Date(timeIntervalSince1970: 3_000))
        let publishedMeta = try XCTUnwrap(service.publishedSnapshots.last?.clubMeta)
        XCTAssertEqual(Set(publishedMeta.adminMemberIDs ?? []), ["member-active-admin"])
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: (publishedMeta.memberIdentityBindings ?? []).map {
                ($0.memberID, $0.cloudKitUserRecordName)
            }),
            ["member-owner": "cloud-owner", "member-active-admin": "cloud-active-admin"]
        )
    }

    func test_refreshIfNeeded_republishesPrunedAdminEvenWhenLocalBindingsAlreadyRetired() async throws {
        let context = try makeContext()
        let club = makeActiveSharedClub(name: "Sunday Pages")
        club.creatorMemberID = "member-owner"
        club.adminMemberIDs = ["member-departed"]
        // Local bindings already omit the departed admin, so `bindingsChanged`
        // is false; `retiredAdminMemberIDs` alone must still trigger a publish.
        club.memberIdentityBindings = ["member-owner": "cloud-owner"]
        club.clubMetaUpdatedAt = Date(timeIntervalSince1970: 2_000)
        context.insert(club)
        try context.save()

        let remoteOwner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_000),
            authorMemberID: "member-owner",
            authorName: "Owner",
            clubMeta: .init(
                name: "Sunday Pages",
                createdAt: club.createdAt,
                cloudZoneName: club.cloudZoneName,
                shareParticipantCount: 2,
                creatorMemberID: "member-owner",
                adminMemberIDs: ["member-departed"],
                removedMemberIDs: [],
                memberIdentityBindings: [
                    .init(memberID: "member-owner", cloudKitUserRecordName: "cloud-owner"),
                    .init(memberID: "member-departed", cloudKitUserRecordName: "cloud-departed")
                ],
                metadataUpdatedAt: Date(timeIntervalSince1970: 3_000),
                inviteURLString: nil,
                nameUpdatedAt: Date(timeIntervalSince1970: 3_000)
            )
        )
        let service = CapturingAuthorizedBatchSnapshotService(
            batch: MemberSnapshotBatch(
                ownerUserRecordName: "cloud-owner",
                approvedParticipantUserRecordNames: ["cloud-owner"],
                snapshots: [envelope(remoteOwner, creator: "cloud-owner")]
            )
        )

        await SharedClubSync.refreshIfNeeded(
            club,
            context: context,
            localMemberID: "member-owner",
            localMemberName: "Owner",
            service: service,
            isEnabled: true
        )
        await SharedClubSync.waitForPendingPublishes(zoneName: club.cloudZoneName)

        XCTAssertTrue(club.adminMemberIDs.isEmpty)
        XCTAssertGreaterThan(club.clubMetaUpdatedAt, Date(timeIntervalSince1970: 3_000))
        let publishedMeta = try XCTUnwrap(service.publishedSnapshots.last?.clubMeta)
        XCTAssertTrue((publishedMeta.adminMemberIDs ?? []).isEmpty)
    }

    func test_refreshIfNeeded_preservesUnconvergedOverridesFromLocalSnapshot() async throws {
        let context = try makeContext()
        let club = makeActiveSharedClub(name: "Sunday Pages")
        club.ownerUserRecordName = "cloud-owner"
        club.creatorMemberID = "member-owner"
        club.memberIdentityBindings = [
            "member-owner": "cloud-owner",
            "member-bob": "cloud-bob"
        ]
        context.insert(club)
        defer { ZoneOverrideStores.clearAll(forZone: club.cloudZoneName) }

        let completedAt = Date(timeIntervalSince1970: 4_000)
        club.recordStatusOverride(
            StatusOverrideEntry(
                submissionSelectionID: "sel-owner-book",
                statusRaw: BookSubmissionStatus.completed.rawValue,
                pickedAt: nil,
                completedAt: completedAt,
                occurredAt: completedAt,
                actorMemberID: "member-bob"
            )
        )
        try context.save()

        let remoteOwner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_000),
            authorMemberID: "member-owner",
            authorName: "Owner",
            clubMeta: .init(
                name: "Sunday Pages",
                createdAt: club.createdAt,
                cloudZoneName: club.cloudZoneName,
                shareParticipantCount: 2,
                creatorMemberID: "member-owner",
                adminMemberIDs: [],
                removedMemberIDs: [],
                memberIdentityBindings: [
                    .init(memberID: "member-owner", cloudKitUserRecordName: "cloud-owner"),
                    .init(memberID: "member-bob", cloudKitUserRecordName: "cloud-bob")
                ],
                metadataUpdatedAt: Date(timeIntervalSince1970: 3_000),
                inviteURLString: nil,
                nameUpdatedAt: Date(timeIntervalSince1970: 3_000)
            ),
            submissions: [
                .init(
                    selectionID: "sel-owner-book",
                    title: "Piranesi",
                    author: "Susanna Clarke",
                    isbn: "",
                    submittedBy: "Owner",
                    submittedByMemberID: "member-owner",
                    submittedAt: Date(timeIntervalSince1970: 1_000),
                    initialStatusRaw: BookSubmissionStatus.proposed.rawValue,
                    initialPickedAt: nil,
                    initialCompletedAt: nil,
                    bookDescription: "",
                    publishedYear: 2020,
                    coverURL: "",
                    externalProvider: "",
                    externalID: ""
                )
            ]
        )
        let remoteBob = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_500),
            authorMemberID: "member-bob",
            authorName: "Bob"
        )
        let service = CapturingAuthorizedBatchSnapshotService(
            batch: MemberSnapshotBatch(
                ownerUserRecordName: "cloud-owner",
                approvedParticipantUserRecordNames: ["cloud-owner", "cloud-bob"],
                snapshots: [
                    envelope(remoteOwner, creator: "cloud-owner"),
                    envelope(remoteBob, creator: "cloud-bob")
                ]
            )
        )

        await SharedClubSync.refreshIfNeeded(
            club,
            context: context,
            localMemberID: "member-bob",
            localMemberName: "Bob",
            service: service,
            isEnabled: true
        )

        let submission = try XCTUnwrap(
            context.fetch(FetchDescriptor<BookSubmission>()).first { $0.selectionID == "sel-owner-book" }
        )
        XCTAssertEqual(submission.status, .completed)
        XCTAssertEqual(submission.completedAt, completedAt)
        XCTAssertEqual(
            club.statusOverrideLog.count,
            1,
            "refreshIfNeeded must pass localSnapshot separately so offline overrides are never pruned"
        )
    }

    // MARK: - saveAndPublish synchronous half

    /// `saveAndPublish` clears persisted cover bytes and persists before it
    /// hands off to `publishIfNeeded`. That cleanup+save runs regardless of the
    /// feature flag, so it is fully testable: the in-memory image data must be
    /// gone after the call.
    func test_saveAndPublish_clearsPersistedCoverDataAndSaves() throws {
        let context = try makeContext()
        let club = makeActiveSharedClub()
        let submission = BookSubmission(title: "Cached Cover", coverURL: "https://example.com/c.jpg")
        submission.coverData = Data([1, 2, 3])
        context.insert(club)
        context.insert(submission)
        club.addSubmission(submission)
        try context.save()

        try SharedClubSync.saveAndPublish(
            context: context,
            club: club,
            localMemberID: "member-eve",
            localMemberName: "Eve"
        )

        XCTAssertNil(submission.coverData, "saveAndPublish must strip persisted cover bytes before publishing")
        XCTAssertFalse(context.hasChanges, "saveAndPublish must persist the cleanup")
    }

    // MARK: - synchronizeIfNeeded

    func test_synchronizeIfNeeded_adoptsSameMemberRemoteOverridesBeforePublishing() async throws {
        let (context, club) = try makeStoredSharedClub()
        club.ownerUserRecordName = "owner-user"
        let zoneName = club.cloudZoneName
        defer { SharedClubSync.clearLocalZoneSyncState(zoneName: zoneName) }
        try context.save()

        let owner = ownerBatch(for: club, additionalBindings: [
            .init(memberID: "member-eve", cloudKitUserRecordName: "eve-user")
        ], submissions: [
            .init(
                selectionID: "owner-submission",
                title: "Piranesi",
                author: "Susanna Clarke",
                isbn: "",
                submittedBy: "Owner",
                submittedByMemberID: "member-owner",
                submittedAt: Date(timeIntervalSince1970: 1_000),
                initialStatusRaw: BookSubmissionStatus.proposed.rawValue,
                initialPickedAt: nil,
                initialCompletedAt: nil,
                bookDescription: "",
                publishedYear: 2020,
                coverURL: "",
                externalProvider: "",
                externalID: ""
            )
        ])
        let completedAt = Date(timeIntervalSince1970: 4_000)
        let remoteEve = MemberShareSnapshot(
            authorMemberID: "member-eve",
            authorName: "Eve",
            statusOverrides: [
                .init(
                    submissionSelectionID: "owner-submission",
                    statusRaw: BookSubmissionStatus.completed.rawValue,
                    pickedAt: nil,
                    completedAt: completedAt,
                    occurredAt: completedAt
                )
            ]
        )
        let service = CapturingAuthorizedBatchSnapshotService(batch: MemberSnapshotBatch(
            ownerUserRecordName: owner.ownerUserRecordName,
            approvedParticipantUserRecordNames: ["owner-user", "eve-user"],
            snapshots: owner.snapshots + [envelope(remoteEve, creator: "eve-user")]
        ))

        XCTAssertTrue(club.statusOverrideLog.isEmpty)
        XCTAssertFalse(PendingPublishStore.contains(zoneName))
        // A local row the remote copy lacks, so that this sync has to publish.
        club.addSubmission(BookSubmission(title: "Local Pick", submittedByMemberID: "member-eve"))
        try context.save()

        await SharedClubSync.synchronizeIfNeeded(
            club, context: context, localMemberID: "member-eve", localMemberName: "Eve",
            service: service, isEnabled: true
        )

        XCTAssertEqual(service.events, ["fetch", "publish"])
        XCTAssertEqual(club.submissions?.first { $0.selectionID == "owner-submission" }?.completedAt, completedAt)
        XCTAssertEqual(club.statusOverrideLog.map(\.occurredAt), [completedAt])
        let published = try XCTUnwrap(service.publishedSnapshots.first)
        XCTAssertEqual(published.statusOverrides, remoteEve.statusOverrides)
    }

    func test_synchronizeIfNeeded_publishesNewerRemoteNameFromSecondOwnerDevice() async throws {
        let (context, club) = try makeStoredSharedClub()
        let oldVersion = Date(timeIntervalSince1970: 2_000)
        club.creatorMemberID = "member-owner"
        club.memberIdentityBindings = ["member-owner": "owner-user"]
        club.lastSharedSnapshotAt = oldVersion
        club.nameUpdatedAt = oldVersion
        club.ownerPublishedNameUpdatedAt = oldVersion
        try context.save()
        let service = CapturingAuthorizedBatchSnapshotService(
            batch: ownerBatch(for: club, name: "Renamed Sunday Pages")
        )

        await SharedClubSync.synchronizeIfNeeded(
            club, context: context, localMemberID: "member-owner", localMemberName: "Owner",
            service: service, isEnabled: true
        )

        XCTAssertEqual(service.events, ["fetch", "publish"])
        XCTAssertEqual(club.lastSharedSnapshotAt, oldVersion, "Publishing must not move the notification cutoff")
        XCTAssertEqual(club.name, "Renamed Sunday Pages")
        let publishedMeta = try XCTUnwrap(service.publishedSnapshots.first?.clubMeta)
        XCTAssertEqual(publishedMeta.name, "Renamed Sunday Pages")
        XCTAssertEqual(publishedMeta.nameUpdatedAt, Date(timeIntervalSince1970: 5_000))
    }

    func test_synchronizeIfNeeded_removesOrphanWhenPendingPublishAndFetchReportMissingZone() async throws {
        for errorCode in [CKError.Code.zoneNotFound, .unknownItem] {
            let (context, club) = try makeStoredSharedClub()
            club.ownerUserRecordName = "owner-user"
            try context.save()
            let zoneName = club.cloudZoneName
            let service = FlakyPublishSnapshotService()
            service.publishError = CKError(errorCode)
            service.fetchError = CKError(errorCode)
            PendingPublishStore.insert(zoneName)

            await SharedClubSync.synchronizeIfNeeded(
                club, context: context, localMemberID: "member-eve", localMemberName: "Eve",
                service: service, isEnabled: true
            )

            XCTAssertEqual(service.events, ["publish", "fetch"])
            XCTAssertTrue(try context.fetch(FetchDescriptor<BookClub>()).isEmpty)
            XCTAssertFalse(PendingPublishStore.contains(zoneName))
        }
    }

    func test_synchronizeIfNeeded_mergesRemoteChangesWhenPendingPublishFailsWithQuotaExceeded() async throws {
        let (context, club) = try makeStoredSharedClub()
        club.ownerUserRecordName = "owner-user"
        try context.save()
        let service = FlakyPublishSnapshotService()
        service.publishError = CKError(.quotaExceeded)
        let remoteContext = try makeContext()
        let remoteClub = makeActiveSharedClub()
        remoteClub.cloudZoneName = club.cloudZoneName
        remoteClub.creatorMemberID = "member-owner"
        remoteContext.insert(remoteClub)
        remoteClub.addSubmission(BookSubmission(
            title: "Piranesi", submittedBy: "Owner", submittedByMemberID: "member-owner"
        ))
        try remoteContext.save()
        service.accept(MemberShareSnapshotStore.snapshot(
            from: remoteClub, context: remoteContext, authorMemberID: "member-owner",
            authorName: "Owner", includeClubMeta: true
        ))
        PendingPublishStore.insert(club.cloudZoneName)

        await SharedClubSync.synchronizeIfNeeded(
            club, context: context, localMemberID: "member-eve", localMemberName: "Eve",
            service: service, isEnabled: true
        )

        XCTAssertEqual(service.events, ["publish", "fetch"])
        XCTAssertEqual(club.submissions?.map(\.title), ["Piranesi"])
        XCTAssertTrue(PendingPublishStore.contains(club.cloudZoneName))
        XCTAssertEqual(SharedClubSyncStatus.shared.issue(for: club)?.title, "iCloud storage is full")
    }

    func test_synchronizeIfNeeded_retainsClubWithoutPublishingWhenFetchFails() async throws {
        let (context, club) = try makeStoredSharedClub()
        club.ownerUserRecordName = "owner-user"
        try context.save()
        let service = FlakyPublishSnapshotService()
        service.fetchError = CKError(.networkUnavailable)

        await SharedClubSync.synchronizeIfNeeded(
            club, context: context, localMemberID: "member-eve", localMemberName: "Eve",
            service: service, isEnabled: true
        )

        XCTAssertEqual(service.events, ["fetch"])
        XCTAssertFalse(PendingPublishStore.contains(club.cloudZoneName))
        XCTAssertTrue(club.isAttachedToContext)
    }

    func test_synchronizeIfNeeded_seedsFirstOwnerSnapshotBeforeFetching() async throws {
        let (context, club) = try makeStoredSharedClub()
        club.creatorMemberID = "member-eve"
        club.memberIdentityBindings = ["member-eve": "owner-user"]
        try context.save()
        let service = FlakyPublishSnapshotService()
        service.publishError = nil

        await SharedClubSync.synchronizeIfNeeded(
            club, context: context, localMemberID: "member-eve", localMemberName: "Eve",
            service: service, isEnabled: true
        )

        XCTAssertEqual(service.events, ["publish", "fetch"])
        XCTAssertNotNil(club.lastSharedSnapshotAt)
    }

    func test_synchronizeIfNeeded_publishesOnlyWhenOwnContentChanged() async throws {
        for isOwner in [true, false] {
            let (context, club) = try makeStoredSharedClub()
            let memberID = isOwner ? "member-owner" : "member-eve"
            let service = FlakyPublishSnapshotService()
            service.publishError = nil
            if isOwner {
                club.creatorMemberID = memberID
                // Already bound, so the first sync changes no membership.
                club.memberIdentityBindings = [memberID: "owner-user"]
            } else {
                club.ownerUserRecordName = "owner-user"
                service.accept(ownerBatch(for: club).snapshots[0].snapshot)
            }
            try context.save()
            defer { SharedClubSync.clearLocalZoneSyncState(zoneName: club.cloudZoneName) }
            var name = "Eve"
            func publishesDuringSync() async -> Int {
                service.events = []
                await SharedClubSync.synchronizeIfNeeded(
                    club, context: context, localMemberID: memberID, localMemberName: name,
                    service: service, isEnabled: true
                )
                return service.events.filter { $0 == "publish" }.count
            }

            let first = await publishesDuringSync()
            XCTAssertEqual(first, 1, "A missing remote record is uploaded (owner: \(isOwner))")
            let unchanged = await publishesDuringSync()
            XCTAssertEqual(unchanged, 0, "owner: \(isOwner)")

            club.addSubmission(BookSubmission(title: "Piranesi", submittedByMemberID: memberID))
            try context.save()
            let edited = await publishesDuringSync()
            XCTAssertEqual(edited, 1, "owner: \(isOwner)")

            name = "Evelyn"
            let renamed = await publishesDuringSync()
            XCTAssertEqual(renamed, 1, "owner: \(isOwner)")

            if isOwner {
                club.name = "Monday Pages"
                club.advanceClubMetaUpdatedAt()
                try context.save()
                let detailsChanged = await publishesDuringSync()
                XCTAssertEqual(detailsChanged, 1)
            }
            let settled = await publishesDuringSync()
            XCTAssertEqual(settled, 0, "owner: \(isOwner)")
        }
    }

    // MARK: - synchronizeSharedClubs fan-out

    /// `synchronizeSharedClubs` fetches every club and iterates the active ones.
    /// With sharing disabled it is a no-op, but it must complete cleanly over a
    /// mixed store (active + inactive + no zone) and leave every row in place —
    /// proving the fetch/iterate scaffolding itself is sound.
    func test_synchronizeSharedClubs_iteratesWithoutMutatingStore() async throws {
        let context = try makeContext()
        let active = makeActiveSharedClub()
        let inactive = BookClub(name: "Local Only")
        inactive.shareIsActive = false
        context.insert(active)
        context.insert(inactive)
        try context.save()
        let before = Set(try context.fetch(FetchDescriptor<BookClub>()).map(\.persistentModelID))

        await SharedClubSync.synchronizeSharedClubs(
            in: context,
            localMemberID: "member-eve",
            localMemberName: "Eve"
        )

        let after = Set(try context.fetch(FetchDescriptor<BookClub>()).map(\.persistentModelID))
        XCTAssertEqual(after, before, "synchronizeSharedClubs must not add or drop rows while sharing is off")
    }

    /// An empty store is the boundary case for the fetch: it must not throw and
    /// must finish without recording any failure.
    func test_synchronizeSharedClubs_handlesEmptyStore() async throws {
        let context = try makeContext()

        await SharedClubSync.synchronizeSharedClubs(
            in: context,
            localMemberID: "member-eve",
            localMemberName: "Eve"
        )

        XCTAssertEqual(try context.fetch(FetchDescriptor<BookClub>()).count, 0)
    }

    // MARK: - Rows written under another member ID

    func test_firstShare_publishesAndKeepsRowsWrittenUnderAnotherID() async throws {
        let (context, club) = try makeStoredNeverSharedClub(rowsBy: "member-old")
        let service = FlakyPublishSnapshotService()
        service.publishError = nil

        try MemberShareSnapshotStore.claimRowsForFirstShare(of: club, context: context, ownerMemberID: "member-eve")
        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(club.creatorMemberID, "member-eve")
        club.shareIsActive = true
        let first = MemberShareSnapshotStore.snapshot(
            from: club, context: context, authorMemberID: "member-eve",
            authorName: "Eve", includeClubMeta: true
        )
        XCTAssertEqual(
            [
                first.submissions.count, first.meetings.count, first.polls.count, first.prompts.count,
                first.ratings.count, first.notes.count, first.votes.count, first.rsvps.count
            ],
            Array(repeating: 1, count: 8)
        )
        service.accept(first)
        await refresh(club, context: context, service: service)
        await SharedClubSync.waitForPendingPublishes(zoneName: club.cloudZoneName)

        XCTAssertEqual(try authorIDs(in: context), Array(repeating: ["member-eve"], count: 8))
        let starters = try context.fetch(FetchDescriptor<DiscussionPrompt>()).filter { $0.source == .starter }
        XCTAssertEqual(starters.map(\.createdByMemberID), [""])
    }

    func test_firstShare_leavesAuthorsAloneUnlessTheOwnersClubWasNeverShared() throws {
        let cases: [(String, (BookClub) -> Void)] = [
            ("active share without bindings", { $0.shareIsActive = true }),
            ("stopped share", { $0.memberIdentityBindings = ["member-eve": "owner-user"] }),
            ("joined club", { $0.ownerUserRecordName = "someone-else" }),
            ("removed member", { $0.removedMemberIDs = ["member-old"] })
        ]
        for (label, configure) in cases {
            let (context, club) = try makeStoredNeverSharedClub(rowsBy: "member-old")
            configure(club)
            club.creatorMemberID = "member-eve"
            try context.save()

            try MemberShareSnapshotStore.claimRowsForFirstShare(of: club, context: context, ownerMemberID: "member-eve")

            XCTAssertEqual(try authorIDs(in: context), Array(repeating: ["member-old"], count: 8), label)
        }
    }

    func test_firstShare_restoresAuthorsWhenTheSaveFails() throws {
        let (context, club) = try makeStoredNeverSharedClub(rowsBy: "member-old")
        let metadataUpdatedAt = club.clubMetaUpdatedAt

        XCTAssertThrowsError(try MemberShareSnapshotStore.claimRowsForFirstShare(
            of: club, context: context, ownerMemberID: "member-eve",
            save: { throw CocoaError(.fileWriteOutOfSpace) }
        ))

        XCTAssertEqual(try authorIDs(in: context), Array(repeating: ["member-old"], count: 8))
        XCTAssertEqual(club.creatorMemberID, "member-old")
        XCTAssertEqual(club.clubMetaUpdatedAt, metadataUpdatedAt)
    }

    /// The owner's other device has not published, so no binding names it yet.
    func test_refresh_keepsRowsFromAnIDThatWasNeverLinked() async throws {
        for alreadyBound in [false, true] {
            let (context, club) = try makeStoredSharedClub()
            let service = FlakyPublishSnapshotService()
            service.publishError = nil
            await publish(club, context: context, service: service)
            if alreadyBound {
                await refresh(club, context: context, service: service)
                await SharedClubSync.waitForPendingPublishes(zoneName: club.cloudZoneName)
                XCTAssertEqual(club.memberIdentityBindings, ["member-eve": "owner-user"])
            }
            addRows(by: "member-other-device", to: club)
            try context.save()

            await refresh(club, context: context, service: service)
            await refresh(club, context: context, service: service)
            await SharedClubSync.waitForPendingPublishes(zoneName: club.cloudZoneName)

            XCTAssertEqual(
                try authorIDs(in: context), Array(repeating: ["member-other-device"], count: 8),
                "already bound: \(alreadyBound)"
            )
        }
    }

    func test_refresh_deletesRowsFromMembersWhoLeftOrWereRemoved() async throws {
        for memberID in ["member-left", "member-removed", "member-removed-unbound"] {
            let (context, club) = try makeStoredSharedClub()
            club.memberIdentityBindings = [
                "member-eve": "owner-user",
                "member-left": "left-user",
                "member-removed": "removed-user"
            ]
            club.removedMemberIDs = ["member-removed", "member-removed-unbound"]
            try context.save()
            let service = FlakyPublishSnapshotService()
            service.publishError = nil
            await publish(club, context: context, service: service)
            addRows(by: memberID, to: club)
            try context.save()

            await refresh(club, context: context, service: service)
            await SharedClubSync.waitForPendingPublishes(zoneName: club.cloudZoneName)

            // Only the starter prompt could remain, and its book went too.
            XCTAssertEqual(try authorIDs(in: context), Array(repeating: [], count: 8), memberID)
        }
    }

    private func makeStoredNeverSharedClub(rowsBy memberID: String) throws -> (ModelContext, BookClub) {
        let context = try makeContext()
        let club = BookClub(name: "Sunday Pages")
        context.insert(club)
        club.creatorMemberID = memberID
        addRows(by: memberID, to: club)
        try context.save()
        return (context, club)
    }

    /// One row of every authored kind, plus a starter prompt that names no one.
    private func addRows(by memberID: String, named name: String = "Eve", to club: BookClub) {
        let book = BookSubmission(title: "Piranesi", submittedBy: name, submittedByMemberID: memberID)
        club.addSubmission(book)
        let rating = Rating(memberID: memberID, memberName: name, stars: 4)
        rating.submission = book
        book.ratings = [rating]
        let note = BookNote(memberID: memberID, memberName: name, text: "Loved it")
        note.submission = book
        book.notes = [note]
        let prompt = DiscussionPrompt(question: "Why the statues?")
        prompt.createdByMemberID = memberID
        prompt.submission = book
        let starter = DiscussionPrompt(question: "Favorite part?", source: .starter)
        starter.submission = book
        book.discussionPrompts = [prompt, starter]

        let meeting = ClubMeeting(title: "Kickoff", hostName: name, hostMemberID: memberID)
        club.addMeeting(meeting)
        meeting.upsertRSVP(memberID: memberID, memberName: name, status: .attending)

        let poll = SelectionPoll(title: "Next read", candidates: [book])
        poll.createdByMemberID = memberID
        club.addSelectionPoll(poll)
        poll.replaceVote(memberID: memberID, memberName: name, rankedSubmissionIDs: [book.selectionID])
    }

    /// Stored author IDs for books, meetings, polls, custom prompts, ratings,
    /// notes, votes and RSVPs, in that order. Sets, because a refresh can copy
    /// a prompt (#254).
    private func authorIDs(in context: ModelContext) throws -> [Set<String>] {
        let ids: [[String]] = [
            try context.fetch(FetchDescriptor<BookSubmission>()).map(\.submittedByMemberID),
            try context.fetch(FetchDescriptor<ClubMeeting>()).map(\.hostMemberID),
            try context.fetch(FetchDescriptor<SelectionPoll>()).map(\.createdByMemberID),
            try context.fetch(FetchDescriptor<DiscussionPrompt>()).map(\.createdByMemberID).filter { !$0.isEmpty },
            try context.fetch(FetchDescriptor<Rating>()).map(\.memberID),
            try context.fetch(FetchDescriptor<BookNote>()).map(\.memberID),
            try context.fetch(FetchDescriptor<BookVote>()).map(\.memberID),
            try context.fetch(FetchDescriptor<MeetingRSVP>()).map(\.memberID)
        ]
        return ids.map(Set.init)
    }

    // MARK: - History from a stopped share

    func test_stopAndReinvite_keepsFormerMembersRowsAndTheOwnersIDs() async throws {
        // Without the stop-time pass, as for a club stopped by an older build.
        for recordsStop in [true, false] {
            let (context, club) = try makeClubSharedWithKim()
            let zone = club.cloudZoneName
            defer { SharedClubSync.cancelStoppedZoneCleanup(zone) }
            let before = try authorNames(in: context)
            if recordsStop {
                try ClubSharingState.recordStoppedSharing(for: club, context: context, localMemberID: "member-eve")
                XCTAssertEqual(try authorIDs(in: context), historyIDs)
            }

            // What creating the new share does.
            club.shareIsActive = false
            MemberShareSnapshotStore.keepFormerMemberRows(in: club, context: context, localMemberID: "member-eve")
            try MemberShareSnapshotStore.claimRowsForFirstShare(of: club, context: context, ownerMemberID: "member-eve")
            club.shareIsActive = true
            try context.save()
            SharedClubSync.cancelStoppedZoneCleanup(zone)

            let service = FlakyPublishSnapshotService()
            service.publishError = nil
            await publish(club, context: context, service: service)
            await refresh(club, context: context, service: service)
            await refresh(club, context: context, service: service)
            await SharedClubSync.waitForPendingPublishes(zoneName: zone)
            XCTAssertEqual(try authorIDs(in: context), historyIDs, "records stop: \(recordsStop)")
            XCTAssertEqual(try authorNames(in: context), before)
            XCTAssertNil(club.memberIdentityBindings["member-kim"])
            let former = try XCTUnwrap(club.memberDigests.first(where: \.isFormerMember))
            XCTAssertEqual(former.name, "Kim")
            XCTAssertEqual(club.memberDigests.count, 2, "Eve and Kim's history")

            // Kim rejoins on the same device, which has nothing left to publish.
            service.participants = [emptySnapshot(by: "member-kim")]
            await refresh(club, context: context, service: service)
            await refresh(club, context: context, service: service)
            await SharedClubSync.waitForPendingPublishes(zoneName: zone)

            XCTAssertEqual(club.memberIdentityBindings["member-kim"], "kim-user")
            XCTAssertEqual(try authorIDs(in: context), historyIDs)
            XCTAssertEqual(try authorNames(in: context), before)
        }
    }

    /// Kim's device never saw the share end, so it still holds and publishes her rows.
    func test_rejoin_takesBackHistoryThatTheMemberStillPublishes() async throws {
        let (context, club) = try makeClubSharedWithKim()
        let zone = club.cloudZoneName
        defer { SharedClubSync.cancelStoppedZoneCleanup(zone) }
        let kimsCopy = MemberShareSnapshotStore.snapshot(
            from: club, context: context, authorMemberID: "member-kim",
            authorName: "Kim", includeClubMeta: false
        )
        let ratingCount = try context.fetchCount(FetchDescriptor<Rating>())
        let noteCount = try context.fetchCount(FetchDescriptor<BookNote>())
        try ClubSharingState.recordStoppedSharing(for: club, context: context, localMemberID: "member-eve")
        club.shareIsActive = true
        try context.save()
        SharedClubSync.cancelStoppedZoneCleanup(zone)

        let service = FlakyPublishSnapshotService()
        service.publishError = nil
        service.participants = [kimsCopy]
        await publish(club, context: context, service: service)
        await refresh(club, context: context, service: service)
        await SharedClubSync.waitForPendingPublishes(zoneName: zone)

        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Rating>()), ratingCount)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<BookNote>()), noteCount)
        XCTAssertEqual(
            Set(try context.fetch(FetchDescriptor<Rating>()).map(\.memberID)),
            ["member-eve", "member-eve-mac", "member-kim"]
        )
    }

    private var historyIDs: [Set<String>] {
        Array(repeating: ["member-eve", "member-eve-mac", "former:member-kim"], count: 8)
    }

    /// Rows by the owner on two devices and by one other member.
    private func makeClubSharedWithKim() throws -> (ModelContext, BookClub) {
        let (context, club) = try makeStoredSharedClub()
        club.creatorMemberID = "member-eve"
        club.memberIdentityBindings = [
            "member-eve": "owner-user", "member-eve-mac": "owner-user", "member-kim": "kim-user"
        ]
        club.knownMemberRoster = ["member-kim": "Kim"]
        for (memberID, name) in [("member-eve", "Eve"), ("member-eve-mac", "Eve"), ("member-kim", "Kim")] {
            addRows(by: memberID, named: name, to: club)
        }
        try context.save()
        return (context, club)
    }

    private func authorNames(in context: ModelContext) throws -> [[String]] {
        [
            try context.fetch(FetchDescriptor<BookSubmission>()).map(\.submittedBy).sorted(),
            try context.fetch(FetchDescriptor<ClubMeeting>()).map(\.hostName).sorted(),
            try context.fetch(FetchDescriptor<Rating>()).map(\.memberName).sorted(),
            try context.fetch(FetchDescriptor<BookNote>()).map(\.memberName).sorted(),
            try context.fetch(FetchDescriptor<BookVote>()).map(\.memberName).sorted(),
            try context.fetch(FetchDescriptor<MeetingRSVP>()).map(\.memberName).sorted()
        ]
    }

    private func emptySnapshot(by memberID: String) -> MemberShareSnapshot {
        MemberShareSnapshot(capturedAt: .now, authorMemberID: memberID, authorName: "Kim")
    }

    // MARK: - SharedClubSyncStatus coordination

    /// Recording then reading a failure round-trips by zone, and `issue(for:)`
    /// resolves through the club's `cloudZoneName`.
    func test_status_recordsAndSurfacesIssueByZone() {
        let club = makeActiveSharedClub()
        let status = SharedClubSyncStatus.shared

        XCTAssertNil(status.issue(for: club), "No issue before any failure")
        status.recordFailure(
            zoneName: club.cloudZoneName,
            operation: .refresh,
            error: CKError(.networkUnavailable)
        )

        let issue = status.issue(for: club)
        XCTAssertEqual(issue?.severity, .offline, "A network error classifies as a soft offline state")
    }

    /// `clearFailure` removes a recorded issue so the UI banner clears on the
    /// next successful sync tick.
    func test_status_clearFailureRemovesIssue() {
        let club = makeActiveSharedClub()
        let status = SharedClubSyncStatus.shared
        status.recordFailure(zoneName: club.cloudZoneName, operation: .publish, error: CKError(.quotaExceeded))
        XCTAssertNotNil(status.issue(for: club))

        status.clearFailure(zoneName: club.cloudZoneName)
        XCTAssertNil(status.issue(for: club), "clearFailure must drop the recorded issue")
    }

    /// Two clubs in different zones keep independent issue state — recording a
    /// failure for one must not surface on the other.
    func test_status_isolatesIssuesPerZone() {
        let clubA = makeActiveSharedClub()
        let clubB = makeActiveSharedClub()
        XCTAssertNotEqual(clubA.cloudZoneName, clubB.cloudZoneName)

        let status = SharedClubSyncStatus.shared
        status.recordFailure(zoneName: clubA.cloudZoneName, operation: .publish, error: CKError(.notAuthenticated))

        XCTAssertNotNil(status.issue(for: clubA))
        XCTAssertNil(status.issue(for: clubB), "A failure in one zone must not bleed into another")
    }

    // MARK: - Helpers

    private func seedLocalSyncState(zoneName: String) {
        seedPerZoneOverrides(zoneName: zoneName)
        PendingPublishStore.insert(zoneName)
        SharedClubSyncStatus.shared.recordFailure(
            zoneName: zoneName, operation: .publish, error: CKError(.networkUnavailable)
        )
        XCTAssertEqual(perZoneOverrideCounts(zoneName: zoneName), [1, 1, 1, 1, 1])
        XCTAssertTrue(PendingPublishStore.contains(zoneName))
        XCTAssertNotNil(SharedClubSyncStatus.shared.issue(forZone: zoneName))
    }

    private func assertLocalSyncStateCleared(
        zoneName: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(perZoneOverrideCounts(zoneName: zoneName), [0, 0, 0, 0, 0], file: file, line: line)
        XCTAssertFalse(PendingPublishStore.contains(zoneName), file: file, line: line)
        XCTAssertNil(SharedClubSyncStatus.shared.issue(forZone: zoneName), file: file, line: line)
    }

    private func seedPerZoneOverrides(zoneName: String) {
        let now = Date(timeIntervalSince1970: 1_000)
        StatusOverrideStore.append(StatusOverrideEntry(
            submissionSelectionID: "submission", statusRaw: "reading", pickedAt: now,
            completedAt: nil, occurredAt: now, actorMemberID: "member-eve"
        ), forZone: zoneName)
        SubmissionDetailsOverrideStore.append(SubmissionDetailsOverrideEntry(
            submissionSelectionID: "submission", title: "Local title", author: "Local author",
            isbn: "", bookDescription: "", publishedYear: nil, coverURL: "",
            externalProvider: "", externalID: "", updatedAt: now, actorMemberID: "member-eve"
        ), forZone: zoneName)
        SubmissionDeletionStore.append(SubmissionDeletionEntry(
            submissionSelectionID: "deleted", deletedAt: now, actorMemberID: "member-eve"
        ), forZone: zoneName)
        PollOverrideStore.append(PollOverrideEntry(
            pollID: "poll", statusRaw: "open", winnerSubmissionID: "", updatedAt: now,
            actorMemberID: "member-eve"
        ), forZone: zoneName)
        MeetingOverrideStore.append(MeetingOverrideEntry(
            meetingID: "meeting", title: "Local meeting", scheduledAt: now,
            hostName: "Eve", location: "Home", meetingURL: "https://example.test",
            reminderOffsetsRaw: "", agenda: "Agenda", completedAt: nil,
            updatedAt: now, actorMemberID: "member-eve"
        ), forZone: zoneName)
    }

    private func perZoneOverrideCounts(zoneName: String) -> [Int] {
        [
            StatusOverrideStore.entries(forZone: zoneName).count,
            SubmissionDetailsOverrideStore.entries(forZone: zoneName).count,
            SubmissionDeletionStore.entries(forZone: zoneName).count,
            PollOverrideStore.entries(forZone: zoneName).count,
            MeetingOverrideStore.entries(forZone: zoneName).count
        ]
    }

    private func makeStoredSharedClub() throws -> (ModelContext, BookClub) {
        let context = try makeContext()
        let club = makeActiveSharedClub()
        context.insert(club)
        try context.save()
        return (context, club)
    }

    private func publish(_ club: BookClub, context: ModelContext, service: any MemberSnapshotSyncing) async {
        SharedClubSync.publishIfNeeded(
            club, context: context, localMemberID: "member-eve", localMemberName: "Eve",
            service: service, isEnabled: true
        )
        await SharedClubSync.waitForPendingPublishes(zoneName: club.cloudZoneName)
    }

    @discardableResult
    private func refresh(_ club: BookClub, context: ModelContext, service: any MemberSnapshotSyncing) async -> Bool {
        await SharedClubSync.refreshIfNeeded(
            club, context: context, localMemberID: "member-eve", localMemberName: "Eve",
            service: service, isEnabled: true
        )
    }

    private func makeActiveSharedClub(name: String = "Sunday Pages") -> BookClub {
        let club = BookClub(name: name)
        club.shareIsActive = true
        club.shareParticipantCount = 2
        return club
    }

    private func makeContext() throws -> ModelContext {
        let container = try ModelContainer(
            for: BookClub.self,
            BookSubmission.self,
            Rating.self,
            BookNote.self,
            ClubMeeting.self,
            MeetingRSVP.self,
            SelectionPoll.self,
            BookVote.self,
            DiscussionPrompt.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        return ModelContext(container)
    }

    private func envelope(
        _ snapshot: MemberShareSnapshot,
        creator: String
    ) -> ProvenancedMemberSnapshot {
        ProvenancedMemberSnapshot(
            snapshot: snapshot,
            provenance: .init(
                recordName: "MemberSnapshot-\(snapshot.authorMemberID)",
                creatorUserRecordName: creator,
                lastModifiedUserRecordName: creator
            )
        )
    }

    private func ownerBatch(
        for club: BookClub,
        name: String? = nil,
        additionalBindings: [MemberShareSnapshot.MemberIdentityBinding] = [],
        submissions: [MemberShareSnapshot.SubmissionPayload] = []
    ) -> MemberSnapshotBatch {
        let ownerSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-owner",
            authorName: "Owner",
            clubMeta: .init(
                name: name ?? club.name,
                createdAt: club.createdAt,
                cloudZoneName: club.cloudZoneName,
                shareParticipantCount: club.shareParticipantCount,
                creatorMemberID: "member-owner",
                adminMemberIDs: [],
                removedMemberIDs: [],
                memberIdentityBindings: [.init(memberID: "member-owner", cloudKitUserRecordName: "owner-user")]
                    + additionalBindings,
                metadataUpdatedAt: Date(timeIntervalSince1970: 5_000),
                inviteURLString: nil,
                nameUpdatedAt: Date(timeIntervalSince1970: 5_000)
            ),
            submissions: submissions
        )
        return MemberSnapshotBatch(
            ownerUserRecordName: "owner-user",
            approvedParticipantUserRecordNames: ["owner-user"],
            snapshots: [envelope(ownerSnapshot, creator: "owner-user")]
        )
    }
}

private final class UnexpectedSnapshotService: MemberSnapshotSyncing {
    func publishMemberSnapshot(
        _ snapshot: MemberShareSnapshot,
        target: MemberSnapshotSyncTarget,
        localMemberID: String
    ) async throws {
        XCTFail("Unexpected CloudKit snapshot publish")
        throw CKError(.networkUnavailable)
    }

    func fetchMemberSnapshotBatch(target: MemberSnapshotSyncTarget) async throws -> MemberSnapshotBatch {
        XCTFail("Unexpected CloudKit snapshot fetch")
        throw CKError(.networkUnavailable)
    }

    func fetchAcceptedParticipantCount(target: MemberSnapshotSyncTarget) async throws -> Int {
        XCTFail("Unexpected CloudKit participant-count fetch")
        throw CKError(.networkUnavailable)
    }
}

private final class UntrustedBatchSnapshotService: MemberSnapshotSyncing {
    func publishMemberSnapshot(
        _ snapshot: MemberShareSnapshot,
        target: MemberSnapshotSyncTarget,
        localMemberID: String
    ) async throws {}

    func fetchMemberSnapshotBatch(target: MemberSnapshotSyncTarget) async throws -> MemberSnapshotBatch {
        MemberSnapshotBatch(ownerUserRecordName: "owner-user", approvedParticipantUserRecordNames: ["owner-user"], snapshots: [])
    }

    func fetchAcceptedParticipantCount(target: MemberSnapshotSyncTarget) async throws -> Int { 0 }
}

@MainActor
private final class FlakyPublishSnapshotService: MemberSnapshotSyncing {
    var publishError: Error? = CKError(.networkUnavailable)
    var fetchError: Error?
    var events: [String] = []
    var duringFetch: (() async -> Void)?
    var duringPublish: (() async -> Void)?
    private var accepted: [ProvenancedMemberSnapshot] = []
    /// Snapshots published by Kim, once she has joined the share.
    var participants: [MemberShareSnapshot] = []

    func publishMemberSnapshot(
        _ snapshot: MemberShareSnapshot,
        target: MemberSnapshotSyncTarget,
        localMemberID: String
    ) async throws {
        events.append("publish")
        let hook = duringPublish
        duringPublish = nil
        await hook?()
        if let publishError { throw publishError }
        accept(snapshot)
    }

    /// Echo accepted writes back so the following fetch is trusted.
    func accept(_ snapshot: MemberShareSnapshot) {
        accepted.removeAll { $0.snapshot.authorMemberID == snapshot.authorMemberID }
        accepted.append(ProvenancedMemberSnapshot(
            snapshot: snapshot,
            provenance: .init(
                recordName: "MemberSnapshot-\(snapshot.authorMemberID)",
                creatorUserRecordName: "owner-user",
                lastModifiedUserRecordName: "owner-user"
            )
        ))
    }

    func fetchMemberSnapshotBatch(target: MemberSnapshotSyncTarget) async throws -> MemberSnapshotBatch {
        events.append("fetch")
        let joined = participants.map { snapshot in
            ProvenancedMemberSnapshot(
                snapshot: snapshot,
                provenance: .init(
                    recordName: "MemberSnapshot-\(snapshot.authorMemberID)",
                    creatorUserRecordName: "kim-user",
                    lastModifiedUserRecordName: "kim-user"
                )
            )
        }
        let batch = MemberSnapshotBatch(
            ownerUserRecordName: "owner-user",
            approvedParticipantUserRecordNames: joined.isEmpty ? ["owner-user"] : ["owner-user", "kim-user"],
            snapshots: accepted + joined
        )
        let hook = duringFetch
        duringFetch = nil
        await hook?()
        if let fetchError { throw fetchError }
        return batch
    }

    func fetchAcceptedParticipantCount(target: MemberSnapshotSyncTarget) async throws -> Int { 2 }
}

private final class MissingZoneSnapshotService: MemberSnapshotSyncing {
    func publishMemberSnapshot(
        _ snapshot: MemberShareSnapshot,
        target: MemberSnapshotSyncTarget,
        localMemberID: String
    ) async throws {}

    func fetchMemberSnapshotBatch(target: MemberSnapshotSyncTarget) async throws -> MemberSnapshotBatch {
        throw CKError(.unknownItem)
    }

    func fetchAcceptedParticipantCount(target: MemberSnapshotSyncTarget) async throws -> Int { 0 }
}

private final class CapturingAuthorizedBatchSnapshotService: MemberSnapshotSyncing {
    let batch: MemberSnapshotBatch
    var publishedSnapshots: [MemberShareSnapshot] = []
    var events: [String] = []

    init(batch: MemberSnapshotBatch) {
        self.batch = batch
    }

    func publishMemberSnapshot(
        _ snapshot: MemberShareSnapshot,
        target: MemberSnapshotSyncTarget,
        localMemberID: String
    ) async throws {
        events.append("publish")
        publishedSnapshots.append(snapshot)
    }

    func fetchMemberSnapshotBatch(target: MemberSnapshotSyncTarget) async throws -> MemberSnapshotBatch {
        events.append("fetch")
        return batch
    }

    func fetchAcceptedParticipantCount(target: MemberSnapshotSyncTarget) async throws -> Int { 2 }
}

@MainActor
private final class SuspendedParticipantCountSnapshotService: MemberSnapshotSyncing {
    let batch: MemberSnapshotBatch
    let participantCountRequested = XCTestExpectation(description: "Participant count fetch started")
    private let releaseCount = AsyncStream<Void>.makeStream()

    init(batch: MemberSnapshotBatch) {
        self.batch = batch
    }

    func releaseParticipantCount() {
        releaseCount.continuation.finish()
    }

    func publishMemberSnapshot(
        _ snapshot: MemberShareSnapshot,
        target: MemberSnapshotSyncTarget,
        localMemberID: String
    ) async throws {}

    func fetchMemberSnapshotBatch(target: MemberSnapshotSyncTarget) async throws -> MemberSnapshotBatch {
        batch
    }

    func fetchAcceptedParticipantCount(target: MemberSnapshotSyncTarget) async throws -> Int {
        participantCountRequested.fulfill()
        for await _ in releaseCount.stream {}
        return 2
    }
}

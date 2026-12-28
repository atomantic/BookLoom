import CloudKit
import SwiftData
import XCTest
@testable import BookLoom

@MainActor
final class DeterministicFailureSeamTests: XCTestCase {
    // The hosted app shares this defaults domain: restore its markers.
    private var savedPendingZones: [String]?

    override func setUp() async throws {
        savedPendingZones = UserDefaults.standard.stringArray(forKey: PendingPublishStore.key)
    }

    override func tearDown() async throws {
        UserDefaults.standard.set(savedPendingZones, forKey: PendingPublishStore.key)
    }

    func test_snapshotQueryDiscardsFirstPageWhenLaterPageFails() async {
        let record = CKRecord(recordType: "MemberShareSnapshot")
        let query = StubSnapshotQuery(
            first: MemberSnapshotQueryPage(records: [.success(record)], hasMore: true),
            nextError: TestFailure.expected
        )
        var decodedRecordNames: [String] = []

        do {
            _ = try await CloudKitSharingService.fetchProvenancedMemberSnapshots(
                zoneID: .default,
                query: query,
                ownerUserRecordName: "cloud-owner",
                currentUserRecordName: "cloud-me",
                approvedParticipantUserRecordNames: [],
                decode: { record in
                    decodedRecordNames.append(record.recordID.recordName)
                    return MemberShareSnapshot(authorMemberID: "member", authorName: "Reader")
                }
            )
            XCTFail("Expected the later page failure to abort the query")
        } catch {
            XCTAssertEqual(error as? TestFailure, .expected)
        }

        XCTAssertEqual(decodedRecordNames, [record.recordID.recordName])
        XCTAssertEqual(query.nextPageCallCount, 1)
    }

    func test_snapshotQueryRejectsIndividualRecordFailure() async {
        let good = CKRecord(recordType: "MemberShareSnapshot")
        let query = StubSnapshotQuery(
            first: MemberSnapshotQueryPage(
                records: [.success(good), .failure(TestFailure.expected)],
                hasMore: false
            )
        )

        do {
            _ = try await CloudKitSharingService.fetchProvenancedMemberSnapshots(
                zoneID: .default,
                query: query,
                ownerUserRecordName: "cloud-owner",
                currentUserRecordName: "cloud-me",
                approvedParticipantUserRecordNames: [],
                decode: { _ in MemberShareSnapshot(authorMemberID: "member", authorName: "Reader") }
            )
            XCTFail("Expected an individual record failure to abort the snapshot set")
        } catch {
            XCTAssertEqual(error as? TestFailure, .expected)
        }
    }

    func test_snapshotQueryRejectsDecoderFailureWithoutReturningPartialSet() async {
        let first = CKRecord(recordType: "MemberShareSnapshot")
        let invalid = CKRecord(recordType: "MemberShareSnapshot")
        let query = StubSnapshotQuery(
            first: MemberSnapshotQueryPage(records: [.success(first), .success(invalid)], hasMore: false)
        )
        var decodedCount = 0

        do {
            _ = try await CloudKitSharingService.fetchProvenancedMemberSnapshots(
                zoneID: .default,
                query: query,
                ownerUserRecordName: "cloud-owner",
                currentUserRecordName: "cloud-me",
                approvedParticipantUserRecordNames: [],
                decode: { record in
                    decodedCount += 1
                    if record.recordID == invalid.recordID { throw TestFailure.expected }
                    return MemberShareSnapshot(authorMemberID: "member", authorName: "Reader")
                }
            )
            XCTFail("Expected decoder failure to abort the snapshot set")
        } catch {
            XCTAssertEqual(error as? TestFailure, .expected)
        }

        XCTAssertEqual(decodedCount, 2)
    }

    func test_cloudKitInboxAwaitsConfiguredHandlerAndReturnsItsResult() async throws {
        let inbox = CloudKitChangeInbox()
        let gate = ManualGate()
        var started = false
        var completed = false
        inbox.configure {
            started = true
            await gate.wait()
            return .newData
        }

        let notification = Task { @MainActor in
            let result = await inbox.handleRemoteNotification(timeout: .seconds(5))
            completed = true
            return result
        }
        try await waitUntil { started }
        XCTAssertFalse(completed)

        gate.release()
        let result = await notification.value
        XCTAssertEqual(result, .newData)
        XCTAssertTrue(completed)
    }

    func test_cloudKitInboxDeadlineReportsFailureWhileSharedRefreshCanFinish() async throws {
        let inbox = CloudKitChangeInbox()
        let gate = ManualGate()
        var finished = false
        inbox.configure {
            await gate.wait()
            finished = true
            return .newData
        }

        let result = await inbox.handleRemoteNotification(timeout: .milliseconds(20))
        XCTAssertEqual(result, .failed)
        XCTAssertFalse(finished)

        gate.release()
        try await waitUntil { finished }
    }

    func test_cloudKitInboxBuffersBeforeConfigurationAndDrainsWithOneRefresh() async throws {
        let inbox = CloudKitChangeInbox()
        var started = 0
        var completed = 0
        var refreshes = 0
        let pushes = (0..<2).map { _ in
            Task { @MainActor in
                started += 1
                let result = await inbox.handleRemoteNotification()
                completed += 1
                return result
            }
        }
        try await waitUntil { started == pushes.count }
        XCTAssertEqual(completed, 0)

        inbox.configure {
            refreshes += 1
            return .newData
        }
        for push in pushes {
            let result = await push.value
            XCTAssertEqual(result, .newData)
        }
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(completed, 2)
    }

    func test_refreshRequestsCoalesceAndNeverOverlap() async throws {
        let inbox = CloudKitChangeInbox()
        let coordinator = CloudRefreshCoordinator()
        let gate = ManualGate()
        var requests = 0
        var passes = 0
        var completed = 0
        inbox.configure {
            requests += 1
            return await coordinator.request {
                passes += 1
                if passes == 1 {
                    await gate.wait()
                    return .newData
                }
                return .noData
            }
        }

        let first = Task { @MainActor in await inbox.handleRemoteNotification() }
        try await waitUntil { passes == 1 }

        let followUps = (0..<2).map { _ in
            Task { @MainActor in
                let result = await inbox.handleRemoteNotification()
                completed += 1
                return result
            }
        }
        try await waitUntil { requests == 3 }
        XCTAssertEqual(passes, 1)
        XCTAssertEqual(completed, 0)

        gate.release()
        let firstResult = await first.value
        XCTAssertEqual(firstResult, .newData)
        for push in followUps {
            let result = await push.value
            XCTAssertEqual(result, .noData)
        }
        XCTAssertEqual(passes, 2)
        XCTAssertEqual(completed, 2)
    }

    /// A write queued behind an in-flight publish keeps the zone pending when
    /// only the older write reaches CloudKit.
    func test_queuedWriteThatFailsLeavesZonePending() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let club = BookClub(name: "First")
        club.shareIsActive = true
        club.creatorMemberID = "local"
        context.insert(club)
        try context.save()
        let service = ControlledSnapshotService()
        service.failsAfterFirstPublish = true

        SharedClubSync.publishIfNeeded(
            club, context: context, localMemberID: "local", localMemberName: "Reader",
            service: service, isEnabled: true
        )
        try await waitUntil { service.published.count == 1 }
        SharedClubSync.publishIfNeeded(
            club, context: context, localMemberID: "local", localMemberName: "Reader",
            service: service, isEnabled: true
        )
        service.releaseFirstPublish()
        await SharedClubSync.waitForPendingPublishes(zoneName: club.cloudZoneName)

        XCTAssertEqual(service.published.count, 2)
        XCTAssertTrue(PendingPublishStore.contains(club.cloudZoneName))
    }

    func test_stoppedSharingDropsQueuedPublishAndDrainsInFlightPublishBeforeDeletingZone() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let club = BookClub(name: "Stopped")
        club.shareIsActive = true
        context.insert(club)
        try context.save()
        let zone = club.cloudZoneName
        defer { SharedClubSync.cancelStoppedZoneCleanup(zone) }
        let service = ControlledSnapshotService()
        defer { service.releaseFirstPublish() }

        SharedClubSync.publishIfNeeded(
            club, context: context, localMemberID: "reader", localMemberName: "Reader",
            service: service, isEnabled: true
        )
        try await waitUntil { service.published.count == 1 }
        SharedClubSync.publishIfNeeded(
            club, context: context, localMemberID: "reader", localMemberName: "Reader",
            service: service, isEnabled: true
        )
        try ClubSharingState.recordStoppedSharing(for: club, context: context)

        var cleanupStarted = false
        var deletedZones: [String] = []
        let removal = Task { @MainActor in
            cleanupStarted = true
            try await SharedClubSync.deleteStoppedZoneIfNeeded(
                zoneName: zone,
                context: context,
                deleteZone: { deletedZones.append($0) }
            )
        }
        try await waitUntil { cleanupStarted }
        XCTAssertTrue(deletedZones.isEmpty)

        service.releaseFirstPublish()
        try await removal.value
        XCTAssertEqual(service.published.count, 1)
        XCTAssertEqual(deletedZones, [zone])
        XCTAssertNil(club.lastSharedSnapshotAt)
        XCTAssertFalse(SharedClubSync.pendingStoppedZones().contains(zone))
    }

    func test_stoppedZoneRetrySurvivesResetAndSkipsResharedClubs() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = try makeContainer()
        let context = container.mainContext
        let stopped = BookClub(name: "Stopped")
        let reshared = BookClub(name: "Reshared")
        reshared.shareIsActive = true
        context.insert(stopped)
        context.insert(reshared)
        try context.save()

        let zone = stopped.cloudZoneName
        let deletedClubZone = "BookClub-\(UUID().uuidString)"
        try ClubSharingState.recordStoppedSharing(for: stopped, context: context, defaults: defaults)
        do {
            try await SharedClubSync.deleteStoppedZoneIfNeeded(
                zoneName: zone,
                context: context,
                defaults: defaults,
                deleteZone: {
                    XCTAssertEqual($0, zone)
                    throw CKError(.networkUnavailable)
                }
            )
            XCTFail("Expected the network error so the zone remains pending")
        } catch let error as CKError {
            XCTAssertEqual(error.code, .networkUnavailable)
        }

        BookLoomDataReset.clearOwnedDefaults(defaults: defaults)
        XCTAssertEqual(SharedClubSync.pendingStoppedZones(defaults: defaults), [zone])
        SharedClubSync.recordStoppedZone(reshared.cloudZoneName, defaults: defaults)
        SharedClubSync.recordStoppedZone(deletedClubZone, defaults: defaults)

        var deletedZones: Set<String> = []
        try await SharedClubSync.retryPendingStoppedZones(
            context: context,
            defaults: defaults,
            hasRemoteShare: {
                XCTAssertEqual($0, reshared.cloudZoneName)
                return true
            },
            deleteZone: {
                deletedZones.insert($0)
                if $0 == deletedClubZone { throw CKError(.zoneNotFound) }
            }
        )
        XCTAssertEqual(deletedZones, [zone, deletedClubZone])
        XCTAssertTrue(SharedClubSync.pendingStoppedZones(defaults: defaults).isEmpty)
        XCTAssertTrue(reshared.shareIsActive)
    }

    func test_interruptedStopWaitsForCloudKitConfirmationBeforeRepairingLocalState() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let container = try makeContainer()
        let context = container.mainContext
        let club = BookClub(name: "Interrupted stop")
        club.shareIsActive = true
        context.insert(club)
        try context.save()
        let zone = club.cloudZoneName
        SharedClubSync.recordStoppedZone(zone, defaults: defaults)

        do {
            try await SharedClubSync.retryPendingStoppedZones(
                context: context,
                defaults: defaults,
                hasRemoteShare: { _ in throw CKError(.networkUnavailable) },
                deleteZone: { _ in XCTFail("Unconfirmed lookup must not delete the zone") }
            )
            XCTFail("Expected the uncertainty to leave cleanup pending")
        } catch let error as CKError {
            XCTAssertEqual(error.code, .networkUnavailable)
        }
        XCTAssertTrue(club.shareIsActive)
        XCTAssertEqual(SharedClubSync.pendingStoppedZones(defaults: defaults), [zone])

        var deletedZones: [String] = []
        try await SharedClubSync.retryPendingStoppedZones(
            context: context,
            defaults: defaults,
            hasRemoteShare: { _ in false },
            deleteZone: {
                XCTAssertFalse(club.shareIsActive)
                deletedZones.append($0)
            }
        )
        XCTAssertEqual(deletedZones, [zone])
        XCTAssertTrue(SharedClubSync.pendingStoppedZones(defaults: defaults).isEmpty)
    }

    func test_reshareWaitsForAnInFlightStoppedZoneDeletion() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let club = BookClub(name: "Stopped")
        context.insert(club)
        try context.save()
        let zone = club.cloudZoneName
        try ClubSharingState.recordStoppedSharing(for: club, context: context)
        defer { SharedClubSync.cancelStoppedZoneCleanup(zone) }
        let gate = ManualGate()
        defer { gate.release() }
        var events: [String] = []
        let removal = Task { @MainActor in
            try await SharedClubSync.deleteStoppedZoneIfNeeded(
                zoneName: zone,
                context: context,
                deleteZone: { _ in
                    events.append("delete started")
                    await gate.wait()
                    events.append("delete completed")
                }
            )
        }
        try await waitUntil { events == ["delete started"] }

        let reshare = Task { @MainActor in
            events.append("reshare requested")
            try await SharedClubSync.withShareCreation(zoneName: zone, context: context) {
                events.append("reshare started")
            }
        }
        try await waitUntil { events.contains("reshare requested") }
        XCTAssertEqual(events, ["delete started", "reshare requested"])
        gate.release()
        try await removal.value
        try await reshare.value
        XCTAssertEqual(events, ["delete started", "reshare requested", "delete completed", "reshare started"])
    }

    func test_reshareRetainsPendingCleanupOnFailureAndRetriesBeforeCreatingShare() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let club = BookClub(name: "Stopped")
        context.insert(club)
        try context.save()
        let zone = club.cloudZoneName
        let suite = "stopped-zone-reshare-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try ClubSharingState.recordStoppedSharing(for: club, context: context, defaults: defaults)

        do {
            try await SharedClubSync.withShareCreation(
                zoneName: zone,
                context: context,
                defaults: defaults,
                deleteZone: { _ in throw CKError(.networkUnavailable) }
            ) {
                XCTFail("The old zone must be cleaned up before creating a share.")
            }
            XCTFail("Expected the deletion failure to propagate.")
        } catch {
            XCTAssertEqual((error as? CKError)?.code, .networkUnavailable)
        }
        XCTAssertEqual(SharedClubSync.pendingStoppedZones(defaults: defaults), [zone])

        var deletedZones: [String] = []
        try await SharedClubSync.withShareCreation(
            zoneName: zone,
            context: context,
            defaults: defaults,
            deleteZone: { deletedZones.append($0) }
        ) {
            XCTAssertEqual(deletedZones, [zone])
            XCTAssertTrue(SharedClubSync.pendingStoppedZones(defaults: defaults).isEmpty)
        }
    }

    func test_overlappingPublishesSerializeAndNewestSnapshotWins() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let club = BookClub(name: "First")
        club.shareIsActive = true
        club.creatorMemberID = "local"
        context.insert(club)
        try context.save()
        let service = ControlledSnapshotService()

        SharedClubSync.publishIfNeeded(
            club,
            context: context,
            localMemberID: "local",
            localMemberName: "Reader",
            service: service,
            isEnabled: true
        )
        try await waitUntil { service.published.count == 1 }

        club.name = "Newest"
        SharedClubSync.publishIfNeeded(
            club,
            context: context,
            localMemberID: "local",
            localMemberName: "Reader",
            service: service,
            isEnabled: true
        )
        XCTAssertTrue(PendingPublishStore.contains(club.cloudZoneName))
        service.releaseFirstPublish()
        await SharedClubSync.waitForPendingPublishes(zoneName: club.cloudZoneName)

        XCTAssertFalse(PendingPublishStore.contains(club.cloudZoneName))
        XCTAssertEqual(service.maximumActivePublishes, 1)
        XCTAssertEqual(service.published.count, 2)
        XCTAssertEqual(service.published.last?.clubMeta?.name, "Newest")
    }

    func test_synchronizeWaitsForPublishBeforeFetching() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let club = BookClub(name: "Ordered sync")
        club.shareIsActive = true
        club.creatorMemberID = "local"
        context.insert(club)
        try context.save()
        let service = PublishThenFetchSnapshotService()

        let synchronization = Task { @MainActor in
            await SharedClubSync.synchronizeIfNeeded(
                club,
                context: context,
                localMemberID: "local",
                localMemberName: "Reader",
                service: service,
                isEnabled: true
            )
        }

        try await waitUntil { service.events == ["publish-start"] }
        XCTAssertEqual(service.events, ["publish-start"])

        service.releasePublish()
        await synchronization.value

        XCTAssertEqual(service.events, ["publish-start", "publish-end", "fetch"])
    }

    func test_synchronizeKeepsPublishFailureVisibleWhileFetching() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let club = BookClub(name: "Failed owner publish")
        club.shareIsActive = true
        club.creatorMemberID = "local"
        context.insert(club)
        try context.save()
        let service = FailingPublishSnapshotService()

        await SharedClubSync.synchronizeIfNeeded(
            club,
            context: context,
            localMemberID: "local",
            localMemberName: "Reader",
            service: service,
            isEnabled: true
        )

        XCTAssertEqual(service.events, ["publish", "fetch"])
        XCTAssertEqual(
            SharedClubSyncStatus.shared.issue(for: club)?.title,
            "iCloud storage is full"
        )
    }

    func test_refreshesForSameZoneCoalesceIntoOneFetch() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let club = BookClub(name: "Coalesced refresh")
        club.shareIsActive = true
        context.insert(club)
        try context.save()
        let service = GatedRefreshSnapshotService()

        let first = Task { @MainActor in
            await SharedClubSync.refreshIfNeeded(
                club,
                context: context,
                localMemberID: "local",
                localMemberName: "Reader",
                service: service,
                isEnabled: true
            )
        }
        try await waitUntil { service.fetchCount == 1 }

        let second = Task { @MainActor in
            await SharedClubSync.refreshIfNeeded(
                club,
                context: context,
                localMemberID: "local",
                localMemberName: "Reader",
                service: service,
                isEnabled: true
            )
        }
        await Task.yield()
        service.releaseFetch()

        _ = await first.value
        _ = await second.value

        XCTAssertEqual(service.fetchCount, 1)
        XCTAssertEqual(service.maximumActiveFetches, 1)
    }

    func test_publishCompletionDoesNotTouchClubDeletedWhileRequestWasInFlight() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let club = BookClub(name: "Delete during publish")
        club.shareIsActive = true
        club.creatorMemberID = "local"
        context.insert(club)
        try context.save()
        let zoneName = club.cloudZoneName
        let service = ControlledSnapshotService()

        SharedClubSync.publishIfNeeded(
            club,
            context: context,
            localMemberID: "local",
            localMemberName: "Reader",
            service: service,
            isEnabled: true
        )
        try await waitUntil { service.published.count == 1 }

        context.delete(club)
        try context.save()
        service.releaseFirstPublish()
        await SharedClubSync.waitForPendingPublishes(zoneName: zoneName)

        XCTAssertTrue(try context.fetch(FetchDescriptor<BookClub>()).isEmpty)
        XCTAssertEqual(service.published.count, 1)
        XCTAssertFalse(context.hasChanges)
    }

    func test_queuedPublishDoesNotReadClubDeletedBeforeTaskStarts() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let club = BookClub(name: "Delete before publish task")
        club.shareIsActive = true
        club.creatorMemberID = "local"
        context.insert(club)
        try context.save()
        let zoneName = club.cloudZoneName
        let service = ControlledSnapshotService()

        SharedClubSync.publishIfNeeded(
            club,
            context: context,
            localMemberID: "local",
            localMemberName: "Reader",
            service: service,
            isEnabled: true
        )
        context.delete(club)
        try context.save()
        await SharedClubSync.waitForPendingPublishes(zoneName: zoneName)

        XCTAssertTrue(service.published.isEmpty)
    }

    func test_persistentBootstrapFailureSelectsOnlyRecoveryPresentation() {
        let factory = FailingPersistentContainerFactory()

        let bootstrap = ModelBootstrap.make(
            schema: BookLoomApp.appSchema,
            sampleDataEnabled: false,
            factory: factory
        )

        XCTAssertEqual(factory.requestedStorage, [.persistentCloudKit, .memory])
        XCTAssertEqual(bootstrap.presentation, .recovery)
        XCTAssertNotNil(bootstrap.errorMessage)
    }

    func test_sharingStartupWaitsForOnboardingAndStartsOnlyOnce() {
        var gate = SharingStartupGate()

        XCTAssertFalse(gate.applicationDidBecomeReady(identityIsConfigured: false))
        XCTAssertFalse(gate.identityConfigurationDidChange(isConfigured: false))
        XCTAssertTrue(gate.identityConfigurationDidChange(isConfigured: true))
        XCTAssertFalse(gate.identityConfigurationDidChange(isConfigured: true))
        XCTAssertTrue(gate.isApplicationReady)
        XCTAssertTrue(gate.hasStarted)
    }

    func test_sharingStartupCoalescesWindowAndBackgroundRequests() async throws {
        let state = SharingStartupState()
        let gate = ManualGate()
        defer { gate.release() }
        var started = false
        var secondRequested = false
        var secondCompleted = false
        let windowStartup = Task { @MainActor in
            await state.prepare(for: "member", isCurrent: { true }) {
                started = true
                await gate.wait()
                state.isReady = true
            }
        }
        try await waitUntil { started }
        let pushStartup = Task { @MainActor in
            secondRequested = true
            await state.prepare(for: "member", isCurrent: { true }) { XCTFail("Startup should run once for this identity") }
            secondCompleted = true
        }
        try await waitUntil { secondRequested }
        XCTAssertFalse(secondCompleted)
        XCTAssertFalse(state.isReady)

        gate.release()
        await windowStartup.value
        await pushStartup.value
        XCTAssertTrue(state.isReady)
        XCTAssertTrue(secondCompleted)

        await state.prepare(for: "replacement", isCurrent: { true }) {
            XCTAssertFalse(state.isReady)
            state.isReady = true
        }
        XCTAssertTrue(state.isReady)
    }

    func test_sharingStartupIgnoresSupersededIdentityAfterWaiting() async throws {
        let state = SharingStartupState()
        let gate = ManualGate()
        defer { gate.release() }
        let currentMemberID = "current"
        var currentStarted = false
        var staleRequested = false
        let current = Task { @MainActor in
            await state.prepare(for: "current", isCurrent: { currentMemberID == "current" }) {
                currentStarted = true
                await gate.wait()
                state.isReady = true
            }
        }
        try await waitUntil { currentStarted }
        let stale = Task { @MainActor in
            staleRequested = true
            await state.prepare(for: "old", isCurrent: { currentMemberID == "old" }) {
                XCTFail("A superseded identity must not start sharing")
            }
        }
        try await waitUntil { staleRequested }
        gate.release()
        await current.value
        await stale.value
        XCTAssertTrue(state.isReady)
    }

    func test_sharingStartupRestartsAfterResetAndReonboarding() {
        var gate = SharingStartupGate()

        XCTAssertTrue(gate.applicationDidBecomeReady(identityIsConfigured: true))
        XCTAssertFalse(gate.identityConfigurationDidChange(isConfigured: false))
        XCTAssertTrue(gate.isApplicationReady)
        XCTAssertFalse(gate.hasStarted)

        XCTAssertTrue(gate.identityConfigurationDidChange(isConfigured: true))
        XCTAssertFalse(gate.identityConfigurationDidChange(isConfigured: true))
        XCTAssertTrue(gate.hasStarted)
    }

    func test_sharingStartupStartsImmediatelyForConfiguredUpgrade() {
        var gate = SharingStartupGate()

        XCTAssertTrue(gate.applicationDidBecomeReady(identityIsConfigured: true))
        XCTAssertFalse(gate.applicationDidBecomeReady(identityIsConfigured: true))
    }

    func test_sharingStartupHandlesOnboardingCompletingBeforeAppReadiness() {
        var gate = SharingStartupGate()

        XCTAssertFalse(gate.identityConfigurationDidChange(isConfigured: true))
        XCTAssertTrue(gate.applicationDidBecomeReady(identityIsConfigured: true))
    }

    func test_pendingCleanupWaitsForProofOfLocalDeletionAfterFetchFailure() throws {
        let club = BookClub(name: "Keep")
        var pending = BookLoomDataReset.PendingCleanup(
            targets: [ClubCleanupTarget(club, localMemberID: "stable-id")], memberID: "stable-id", isCommitted: false
        )
        let unavailable = StubResetStore(clubs: [club], books: [], failure: .fetch)
        XCTAssertThrowsError(try pending.confirmLocalDeletion(in: unavailable))
        XCTAssertFalse(pending.isCommitted)

        let existing = StubResetStore(clubs: [club], books: [], failure: nil)
        try pending.confirmLocalDeletion(in: existing)
        XCTAssertFalse(pending.isCommitted)

        let deleted = StubResetStore(clubs: [BookClub(name: "Other")], books: [], failure: nil)
        try pending.confirmLocalDeletion(in: deleted)
        XCTAssertTrue(pending.isCommitted)
    }

    func test_resetFetchFailurePreservesIdentityRowsAndSideEffects() async {
        let club = BookClub(name: "Keep")
        let book = LibraryBook(title: "Keep")
        let store = StubResetStore(clubs: [club], books: [book], failure: .fetch)
        let identity = StubIdentity(name: "Reader", memberID: "stable-id")
        let effects = ResetEffectsRecorder()

        await XCTAssertThrowsErrorAsync {
            try await BookLoomDataReset.resetAllData(
                store: store,
                memberIdentity: identity,
                sideEffects: effects.sideEffects
            )
        }

        XCTAssertEqual(store.durableClubs.count, 1)
        XCTAssertEqual(store.durableBooks.count, 1)
        XCTAssertEqual(identity.memberID, "stable-id")
        XCTAssertEqual(identity.name, "Reader")
        XCTAssertEqual(effects.callCount, 0)
    }

    func test_resetSaveFailurePreservesIdentityDurableRowsAndSideEffects() async {
        let club = BookClub(name: "Keep")
        let book = LibraryBook(title: "Keep")
        let store = StubResetStore(clubs: [club], books: [book], failure: .save)
        let identity = StubIdentity(name: "Reader", memberID: "stable-id")
        let effects = ResetEffectsRecorder()

        await XCTAssertThrowsErrorAsync {
            try await BookLoomDataReset.resetAllData(
                store: store,
                memberIdentity: identity,
                sideEffects: effects.sideEffects
            )
        }

        XCTAssertEqual(store.durableClubs.count, 1)
        XCTAssertEqual(store.durableBooks.count, 1)
        XCTAssertEqual(identity.memberID, "stable-id")
        XCTAssertEqual(identity.name, "Reader")
        XCTAssertEqual(effects.callCount, 0)
    }

    func test_successfulResetDeletesClubCascadesAndIndependentLibraryRoots() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let club = BookClub(name: "Delete")
        club.cloudZoneName = "BookClub-Reset"
        context.insert(club)
        context.insert(LibraryBook(title: "Independent root"))
        try context.save()
        let identity = StubIdentity(name: "Reader", memberID: "old-id")
        let effects = ResetEffectsRecorder()

        try await BookLoomDataReset.resetAllData(
            store: ModelContextDataResetStore(context: context),
            memberIdentity: identity,
            sideEffects: effects.sideEffects
        )

        XCTAssertTrue(try context.fetch(FetchDescriptor<BookClub>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<LibraryBook>()).isEmpty)
        XCTAssertEqual(identity.name, "")
        XCTAssertNotEqual(identity.memberID, "old-id")
        XCTAssertEqual(effects.callCount, 5)
        XCTAssertEqual(
            effects.events,
            ["purgeCaches", "clearImportInbox", "clearNotifications", "clearDefaults", "cleanupCloudKit"]
        )
        XCTAssertEqual(effects.cleanupTargets.map(\.zoneName), ["BookClub-Reset"])
    }

    func test_failedResetSaveRollsBackSoLaterSaveKeepsClubsAndShelf() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ResetSaveRollback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("reset.store")
        let configuration = ModelConfiguration(schema: BookLoomApp.appSchema, url: url, cloudKitDatabase: .none)
        let container = try ModelContainer(for: BookLoomApp.appSchema, configurations: [configuration])
        let context = container.mainContext
        context.insert(BookClub(name: "Keep Club"))
        context.insert(LibraryBook(title: "Keep Shelf Book"))
        try context.save()

        // Cap file growth at zero bytes so the reset's save fails the way a
        // full disk would, while fetches still succeed.
        var originalLimit = rlimit()
        XCTAssertEqual(getrlimit(RLIMIT_FSIZE, &originalLimit), 0)
        let previousHandler = signal(SIGXFSZ, SIG_IGN)
        func setDiskFull(_ full: Bool) {
            var limit = full ? rlimit(rlim_cur: 0, rlim_max: originalLimit.rlim_max) : originalLimit
            setrlimit(RLIMIT_FSIZE, &limit)
        }
        setDiskFull(true)
        addTeardownBlock {
            setDiskFull(false)
            signal(SIGXFSZ, previousHandler)
        }

        let identity = StubIdentity(name: "Reader", memberID: "stable-id")
        let effects = ResetEffectsRecorder()
        await XCTAssertThrowsErrorAsync {
            try await BookLoomDataReset.resetAllData(
                store: ModelContextDataResetStore(context: context),
                memberIdentity: identity,
                sideEffects: effects.sideEffects
            )
        }
        XCTAssertFalse(context.hasChanges, "a failed reset save must not leave deletions pending")
        XCTAssertEqual(effects.callCount, 0)

        // Space is back; an unrelated save must not finish the reset.
        setDiskFull(false)
        context.insert(LibraryBook(title: "Later Book"))
        try context.save()

        XCTAssertEqual(try context.fetch(FetchDescriptor<BookClub>()).map(\.name), ["Keep Club"])
        XCTAssertEqual(
            Set(try context.fetch(FetchDescriptor<LibraryBook>()).map(\.title)),
            ["Keep Shelf Book", "Later Book"]
        )
        XCTAssertEqual(identity.memberID, "stable-id")
    }

    func test_clearOwnedDefaultsRemovesLegacyActiveClubAndRapidReaderKeysWhilePreservingPendingCleanup() throws {
        let suiteName = "BookLoomDataResetTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keysToClear = [
            "net.shadowpuppet.PlotLoom.appearance",
            "net.shadowpuppet.PlotLoom.replayWelcome",
            "net.shadowpuppet.PlotLoom.memberName",
            "net.shadowpuppet.PlotLoom.memberID",
            "net.shadowpuppet.BookLoom.activeClubZoneName",
            RapidReaderProgressStore.storageKey,
            MeetingReminderScheduler.remotelyCompletedKey,
            PollOverrideStore.prefix + "BookClub-TestZone",
            MeetingOverrideStore.prefix + "BookClub-TestZone"
        ]
        for key in keysToClear {
            defaults.set("value-\(key)", forKey: key)
        }
        let pendingData = Data("pending-cleanup".utf8)
        defaults.set(pendingData, forKey: BookLoomDataReset.pendingCleanupKey)
        defaults.set("keep-me", forKey: "unrelated.other.app.key")

        BookLoomDataReset.clearOwnedDefaults(defaults: defaults)

        for key in keysToClear {
            XCTAssertNil(defaults.object(forKey: key), "Expected \(key) to be cleared")
        }
        XCTAssertEqual(defaults.data(forKey: BookLoomDataReset.pendingCleanupKey), pendingData)
        XCTAssertEqual(defaults.string(forKey: "unrelated.other.app.key"), "keep-me")
    }

    func test_cloudKitFailureAfterSaveStillCompletesLocalErasureAndRetainsPendingCleanup() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let club = BookClub(name: "Offline Delete")
        let zoneName = "BookClub-Offline"
        club.cloudZoneName = zoneName
        club.shareIsActive = true
        context.insert(club)
        context.insert(LibraryBook(title: "Offline root"))
        try context.save()

        let suiteName = "BookLoomOfflineReset.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let identity = StubIdentity(name: "Reader", memberID: "old-id")
        let effects = ResetEffectsRecorder(cloudKitError: TestFailure.expected)
        let activePublish = PublishThenFetchSnapshotService()
        SharedClubSync.publishIfNeeded(
            club, context: context, localMemberID: identity.memberID, localMemberName: identity.name,
            service: activePublish, isEnabled: true
        )
        do {
            try await waitUntil { activePublish.events == ["publish-start"] }
        } catch {
            activePublish.releasePublish()
            await SharedClubSync.waitForPendingPublishes(zoneName: zoneName)
            throw error
        }

        // Retain the service only through the queued request so we can check
        // whether reset released that request while the active write is blocked.
        weak var queuedPublish: FailingPublishSnapshotService?
        do {
            let service = FailingPublishSnapshotService()
            queuedPublish = service
            SharedClubSync.publishIfNeeded(
                club, context: context, localMemberID: identity.memberID, localMemberName: identity.name,
                service: service, isEnabled: true
            )
        }
        XCTAssertNotNil(queuedPublish)

        var localErasureNotifiedBeforeCloudKit = false
        do {
            try await BookLoomDataReset.resetAllData(
                store: ModelContextDataResetStore(context: context),
                memberIdentity: identity,
                sideEffects: effects.sideEffects,
                persistCleanupRecovery: true,
                defaults: defaults,
                onLocalErasureComplete: {
                    localErasureNotifiedBeforeCloudKit = !effects.events.contains("cleanupCloudKit")
                }
            )
            XCTFail("Expected cloudKitDeferred error")
        } catch DataResetError.cloudKitDeferred(let underlying, let localCleanupError) {
            XCTAssertEqual(underlying as? TestFailure, .expected)
            XCTAssertNil(localCleanupError)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertNil(queuedPublish)
        activePublish.releasePublish()
        await SharedClubSync.waitForPendingPublishes(zoneName: zoneName)

        XCTAssertTrue(localErasureNotifiedBeforeCloudKit)
        XCTAssertTrue(try context.fetch(FetchDescriptor<BookClub>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<LibraryBook>()).isEmpty)
        XCTAssertEqual(identity.name, "")
        XCTAssertNotEqual(identity.memberID, "old-id")
        XCTAssertEqual(
            effects.events,
            ["purgeCaches", "clearImportInbox", "clearNotifications", "clearDefaults", "cleanupCloudKit"]
        )
        XCTAssertEqual(effects.cleanupTargets.map(\.zoneName), ["BookClub-Offline"])
        XCTAssertFalse(defaults.bool(forKey: BookLoomDataReset.pendingLocalCleanupKey))
        XCTAssertFalse(defaults.bool(forKey: BookLoomDataReset.pendingCachePurgeKey))

        let persistedBatches = BookLoomDataReset.loadPendingCleanups(defaults: defaults)
        XCTAssertEqual(persistedBatches.count, 1)
        let persisted = try XCTUnwrap(persistedBatches.first)
        XCTAssertTrue(persisted.isCommitted)
        XCTAssertEqual(persisted.memberID, "old-id")
        XCTAssertEqual(persisted.targets.map(\.zoneName), ["BookClub-Offline"])

        // A follow-up reset with no remaining clubs must not clear the prior
        // deferred CloudKit cleanup record.
        let followUpEffects = ResetEffectsRecorder()
        try await BookLoomDataReset.resetAllData(
            store: ModelContextDataResetStore(context: context),
            memberIdentity: identity,
            sideEffects: followUpEffects.sideEffects,
            persistCleanupRecovery: true,
            defaults: defaults
        )
        let afterEmptyReset = BookLoomDataReset.loadPendingCleanups(defaults: defaults)
        XCTAssertEqual(afterEmptyReset.count, 1)
        XCTAssertEqual(afterEmptyReset.first?.memberID, "old-id")
        XCTAssertEqual(afterEmptyReset.first?.targets.map(\.zoneName), ["BookClub-Offline"])

        // A second reset with a newly created club stores its own batch without
        // overwriting the earlier pending batch (even if its save fails or its
        // own CloudKit cleanup succeeds).
        let secondClub = BookClub(name: "Second Club")
        secondClub.cloudZoneName = "BookClub-Second"
        let failingSecondStore = StubResetStore(clubs: [secondClub], books: [], failure: .save)
        await XCTAssertThrowsErrorAsync {
            try await BookLoomDataReset.resetAllData(
                store: failingSecondStore,
                memberIdentity: identity,
                sideEffects: ResetEffectsRecorder().sideEffects,
                persistCleanupRecovery: true,
                defaults: defaults
            )
        }
        let afterFailedSecondSave = BookLoomDataReset.loadPendingCleanups(defaults: defaults)
        XCTAssertEqual(afterFailedSecondSave.count, 1)
        XCTAssertEqual(afterFailedSecondSave.first?.targets.map(\.zoneName), ["BookClub-Offline"])

        context.insert(secondClub)
        try context.save()
        let secondMemberID = identity.memberID
        let secondEffects = ResetEffectsRecorder(cloudKitError: TestFailure.expected)
        await XCTAssertThrowsErrorAsync {
            try await BookLoomDataReset.resetAllData(
                store: ModelContextDataResetStore(context: context),
                memberIdentity: identity,
                sideEffects: secondEffects.sideEffects,
                persistCleanupRecovery: true,
                defaults: defaults
            )
        }
        let bothPending = BookLoomDataReset.loadPendingCleanups(defaults: defaults)
        XCTAssertEqual(bothPending.count, 2)
        XCTAssertEqual(bothPending.map(\.memberID), ["old-id", secondMemberID])
        XCTAssertEqual(bothPending.map { $0.targets.map(\.zoneName) }, [["BookClub-Offline"], ["BookClub-Second"]])
        XCTAssertTrue(bothPending.allSatisfy(\.isCommitted))
    }

    func test_resetAllDataPersistsLocalCleanupCheckpointAndRetriesOnNextLaunch() async throws {
        let suiteName = "BookLoomLocalCleanupCheckpoint.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = StubResetStore(clubs: [], books: [], failure: .none)
        let identity = StubIdentity(name: "Reader", memberID: "old-id")
        let failingEffects = ResetEffectsRecorder(purgeCachesError: TestFailure.expected)

        do {
            try await BookLoomDataReset.resetAllData(
                store: store,
                memberIdentity: identity,
                sideEffects: failingEffects.sideEffects,
                persistCleanupRecovery: true,
                defaults: defaults
            )
            XCTFail("Expected localCleanupIncomplete error")
        } catch DataResetError.localCleanupIncomplete(let underlying) {
            XCTAssertEqual(underlying as? TestFailure, .expected)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // Only the cache-purge checkpoint remains set; identity/settings erasure
        // already completed synchronously.
        XCTAssertFalse(defaults.bool(forKey: BookLoomDataReset.pendingLocalCleanupKey))
        XCTAssertTrue(defaults.bool(forKey: BookLoomDataReset.pendingCachePurgeKey))

        // A retry that still fails cache purge keeps the cache checkpoint set
        // and does not touch newly created identity or settings.
        let postResetIdentity = StubIdentity(name: "New Reader", memberID: "new-id")
        let retryStillFailing = ResetEffectsRecorder(purgeCachesError: TestFailure.expected)
        await BookLoomDataReset.retryPendingLocalCleanup(
            memberIdentity: postResetIdentity,
            sideEffects: retryStillFailing.sideEffects,
            defaults: defaults
        )
        XCTAssertTrue(defaults.bool(forKey: BookLoomDataReset.pendingCachePurgeKey))
        XCTAssertEqual(postResetIdentity.name, "New Reader")
        XCTAssertEqual(postResetIdentity.memberID, "new-id")
        XCTAssertEqual(retryStillFailing.events, ["purgeCaches"])

        // A subsequent successful cache-only retry clears the cache checkpoint
        // without erasing post-reset identity, settings, or inbox.
        let retrySuccess = ResetEffectsRecorder()
        var notified = false
        await BookLoomDataReset.retryPendingLocalCleanup(
            memberIdentity: postResetIdentity,
            sideEffects: retrySuccess.sideEffects,
            defaults: defaults,
            onLocalErasureComplete: { notified = true }
        )
        XCTAssertFalse(defaults.bool(forKey: BookLoomDataReset.pendingCachePurgeKey))
        XCTAssertFalse(notified)
        XCTAssertEqual(postResetIdentity.name, "New Reader")
        XCTAssertEqual(postResetIdentity.memberID, "new-id")
        XCTAssertEqual(retrySuccess.events, ["purgeCaches"])

        // Simulating a crash before synchronous identity/settings erasure runs
        // resumes full local erasure and clears both checkpoints.
        defaults.set(true, forKey: BookLoomDataReset.pendingLocalCleanupKey)
        defaults.set(true, forKey: BookLoomDataReset.pendingCachePurgeKey)
        let crashIdentity = StubIdentity(name: "Surviving", memberID: "surviving-id")
        let crashRetry = ResetEffectsRecorder()
        var crashNotified = false
        await BookLoomDataReset.retryPendingLocalCleanup(
            memberIdentity: crashIdentity,
            sideEffects: crashRetry.sideEffects,
            defaults: defaults,
            onLocalErasureComplete: { crashNotified = true }
        )
        XCTAssertFalse(defaults.bool(forKey: BookLoomDataReset.pendingLocalCleanupKey))
        XCTAssertFalse(defaults.bool(forKey: BookLoomDataReset.pendingCachePurgeKey))
        XCTAssertTrue(crashNotified)
        XCTAssertEqual(crashIdentity.name, "")
        XCTAssertNotEqual(crashIdentity.memberID, "surviving-id")
        XCTAssertEqual(
            crashRetry.events,
            ["purgeCaches", "clearImportInbox", "clearNotifications", "clearDefaults"]
        )
    }

    func test_accelerandoPurgeCacheAndSharedImportInboxClearRemoveCachedData() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookLoomResetArtifacts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let cacheFile = tempDir.appendingPathComponent("accelerando.html")
        try Data("cached".utf8).write(to: cacheFile)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheFile.path))
        try AccelerandoBookService.purgeCache(cacheURL: cacheFile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheFile.path))
        // Purging an already absent cache succeeds without error.
        try AccelerandoBookService.purgeCache(cacheURL: cacheFile)

        let suiteName = "BookLoomResetInbox.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let queueFile = tempDir.appendingPathComponent(SharedImportInbox.queueFileName)
        let lockFile = queueFile.appendingPathExtension("lock")
        let url = try XCTUnwrap(URL(string: "https://www.goodreads.com/book/show/12345"))

        SharedImportInbox.enqueue(url, defaults: defaults, fileURL: queueFile)
        XCTAssertTrue(FileManager.default.fileExists(atPath: queueFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lockFile.path))

        SharedImportInbox.clear(defaults: defaults, fileURL: queueFile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: queueFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lockFile.path))
        XCTAssertEqual(SharedImportInbox.pendingCount(defaults: defaults, fileURL: queueFile), 0)
    }

    func test_restorationSkipsCommittedResetZonesUntilCleanupSucceeds() async throws {
        let suiteName = "BookLoomRestorationCleanupTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let deletedClub = BookClub(name: "Deleted Club")
        deletedClub.cloudZoneName = "BookClub-Deleted"
        deletedClub.ownerUserRecordName = "cloud-owner"
        let retainedClub = BookClub(name: "Retained Club")
        retainedClub.cloudZoneName = "BookClub-Retained"
        retainedClub.ownerUserRecordName = "cloud-owner"
        let legacyClub = BookClub(name: "Legacy Share")
        legacyClub.cloudZoneName = "BookClub-Legacy"
        legacyClub.shareIsActive = true
        let blankOwnerClub = BookClub(name: "Blank Owner")
        blankOwnerClub.cloudZoneName = "BookClub-BlankOwner"
        blankOwnerClub.ownerUserRecordName = ""
        let localClub = BookClub(name: "Local Club")
        localClub.cloudZoneName = "BookClub-Local"
        let memberID = "member"
        let batches = [
            BookLoomDataReset.PendingCleanup(
                targets: [deletedClub, legacyClub, blankOwnerClub, localClub].map {
                    ClubCleanupTarget($0, localMemberID: memberID)
                },
                memberID: memberID,
                isCommitted: true
            ),
            BookLoomDataReset.PendingCleanup(
                targets: [ClubCleanupTarget(retainedClub, localMemberID: memberID)],
                memberID: memberID,
                isCommitted: false
            )
        ]
        defaults.set(try JSONEncoder().encode(batches), forKey: BookLoomDataReset.pendingCleanupKey)

        func restores(_ zoneName: String, ownerName: String = "cloud-owner") -> Bool {
            let keys = CloudKitSharingService.restorationSkipKeys(
                for: [],
                pendingCleanups: BookLoomDataReset.loadPendingCleanups(defaults: defaults)
            )
            return CloudKitSharingService.shouldRestore(
                CKRecordZone.ID(zoneName: zoneName, ownerName: ownerName),
                skippingZoneKeys: keys
            )
        }

        XCTAssertFalse(restores(deletedClub.cloudZoneName))
        XCTAssertTrue(restores(deletedClub.cloudZoneName, ownerName: "other-owner"))
        XCTAssertFalse(restores(legacyClub.cloudZoneName))
        XCTAssertFalse(restores(blankOwnerClub.cloudZoneName))
        XCTAssertTrue(restores(localClub.cloudZoneName))
        XCTAssertTrue(restores(retainedClub.cloudZoneName))

        let store = StubResetStore(clubs: [retainedClub], books: [], failure: nil)
        await BookLoomDataReset.retryPendingCloudKitCleanup(
            store: store,
            cleanupCloudKit: { _, _ in throw CKError(.networkUnavailable) },
            defaults: defaults
        )
        XCTAssertFalse(restores(deletedClub.cloudZoneName))

        await BookLoomDataReset.retryPendingCloudKitCleanup(
            store: store,
            cleanupCloudKit: { _, _ in },
            defaults: defaults
        )
        XCTAssertTrue(restores(deletedClub.cloudZoneName))
        XCTAssertTrue(restores(legacyClub.cloudZoneName))
        XCTAssertTrue(restores(blankOwnerClub.cloudZoneName))
    }

    func test_retryPendingCloudKitCleanupRemovesLegacySingleRecordAfterSuccess() async throws {
        let suiteName = "BookLoomLegacyCleanupTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let club = BookClub(name: "Legacy Club")
        club.cloudZoneName = "BookClub-Legacy"
        struct LegacyPendingCleanup: Encodable {
            let targets: [ClubCleanupTarget]
            let memberID: String
            let isCommitted: Bool
        }
        let legacyPayload = try JSONEncoder().encode(
            LegacyPendingCleanup(
                targets: [ClubCleanupTarget(club, localMemberID: "legacy-member-id")],
                memberID: "legacy-member-id",
                isCommitted: false
            )
        )
        defaults.set(legacyPayload, forKey: BookLoomDataReset.pendingCleanupKey)

        var cleanedZones: [String] = []
        var cleanedMemberIDs: [String] = []
        let emptyStore = StubResetStore(clubs: [], books: [], failure: nil)

        await BookLoomDataReset.retryPendingCloudKitCleanup(
            store: emptyStore,
            cleanupCloudKit: { targets, memberID in
                cleanedZones.append(contentsOf: targets.map(\.zoneName))
                cleanedMemberIDs.append(memberID)
            },
            defaults: defaults
        )

        XCTAssertEqual(cleanedZones, ["BookClub-Legacy"])
        XCTAssertEqual(cleanedMemberIDs, ["legacy-member-id"])
        XCTAssertTrue(BookLoomDataReset.loadPendingCleanups(defaults: defaults).isEmpty)
        XCTAssertNil(defaults.object(forKey: BookLoomDataReset.pendingCleanupKey))
    }

    private func makeContainer() throws -> ModelContainer {
        let configuration = ModelConfiguration(schema: BookLoomApp.appSchema, isStoredInMemoryOnly: true)
        return try ModelContainer(for: BookLoomApp.appSchema, configurations: [configuration])
    }

    private func waitUntil(_ predicate: @escaping @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw TestFailure.timeout }
            await Task.yield()
        }
    }
}

@MainActor
final class DataResetNoticeTests: XCTestCase {
    func test_cloudKitDeferredNoticeAndDismissal() {
        let notice = DataResetNotice()
        notice.present(error: DataResetError.cloudKitDeferred(underlying: TestFailure.expected))

        XCTAssertEqual(notice.title, "Local data deleted")
        XCTAssertTrue(notice.message?.contains("iCloud cleanup will retry") == true)
        XCTAssertTrue(notice.isPresented)
        notice.dismiss()
        XCTAssertFalse(notice.isPresented)
        XCTAssertNil(notice.message)
    }

    func test_cloudKitDeferredWithLocalCleanupError() {
        let notice = DataResetNotice()
        notice.present(error: DataResetError.cloudKitDeferred(
            underlying: TestFailure.expected,
            localCleanupError: TestFailure.timeout
        ))

        XCTAssertEqual(notice.title, "Cleanup incomplete")
        XCTAssertTrue(notice.message?.contains("some local cache files could not be removed") == true)
        XCTAssertTrue(notice.message?.contains(TestFailure.timeout.localizedDescription) == true)
        XCTAssertTrue(notice.message?.contains(TestFailure.expected.localizedDescription) == true)
    }

    func test_localCleanupIncompleteNotice() {
        let notice = DataResetNotice()
        notice.present(error: DataResetError.localCleanupIncomplete(underlying: TestFailure.expected))

        XCTAssertEqual(notice.title, "Local cleanup incomplete")
        XCTAssertTrue(notice.message?.contains("some local cache files could not be removed") == true)
        XCTAssertTrue(notice.message?.contains(TestFailure.expected.localizedDescription) == true)
    }

    func test_genericPreCommitErrorNotice() {
        let notice = DataResetNotice()
        notice.present(error: TestFailure.expected)

        XCTAssertEqual(notice.title, "Couldn't delete all data")
        XCTAssertTrue(notice.message?.contains("Nothing else will be cleared") == true)
        XCTAssertTrue(notice.message?.contains(TestFailure.expected.localizedDescription) == true)
        notice.dismiss()
        XCTAssertNil(notice.message)
    }
}

private enum TestFailure: Error, Equatable {
    case expected
    case timeout
}

@MainActor
final class StubSnapshotQuery: MemberSnapshotQuerying {
    let first: MemberSnapshotQueryPage
    let firstError: Error?
    let next: MemberSnapshotQueryPage
    let nextError: Error?
    private(set) var nextPageCallCount = 0

    init(
        first: MemberSnapshotQueryPage,
        firstError: Error? = nil,
        next: MemberSnapshotQueryPage = MemberSnapshotQueryPage(records: [], hasMore: false),
        nextError: Error? = nil
    ) {
        self.first = first
        self.firstError = firstError
        self.next = next
        self.nextError = nextError
    }

    func firstPage(recordType: String, zoneID: CKRecordZone.ID) async throws -> MemberSnapshotQueryPage {
        if let firstError { throw firstError }
        return first
    }

    func nextPage() async throws -> MemberSnapshotQueryPage {
        nextPageCallCount += 1
        if let nextError { throw nextError }
        return next
    }
}

@MainActor
private final class ManualGate {
    private var isReleased = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        guard !isReleased else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        isReleased = true
        continuation?.resume()
        continuation = nil
    }
}

@MainActor
private final class ControlledSnapshotService: MemberSnapshotSyncing {
    var failsAfterFirstPublish = false
    private(set) var published: [MemberShareSnapshot] = []
    private(set) var maximumActivePublishes = 0
    private var activePublishes = 0
    private var firstContinuation: CheckedContinuation<Void, Never>?

    func publishMemberSnapshot(_ snapshot: MemberShareSnapshot, target: MemberSnapshotSyncTarget, localMemberID: String) async throws {
        activePublishes += 1
        maximumActivePublishes = max(maximumActivePublishes, activePublishes)
        published.append(snapshot)
        if published.count == 1 {
            await withCheckedContinuation { firstContinuation = $0 }
        }
        activePublishes -= 1
        if failsAfterFirstPublish, published.count > 1 { throw CKError(.networkUnavailable) }
    }

    func fetchMemberSnapshotBatch(target: MemberSnapshotSyncTarget) async throws -> MemberSnapshotBatch {
        MemberSnapshotBatch(ownerUserRecordName: "owner-user", approvedParticipantUserRecordNames: ["owner-user"], snapshots: [])
    }
    func fetchAcceptedParticipantCount(target: MemberSnapshotSyncTarget) async throws -> Int { 1 }

    func releaseFirstPublish() {
        firstContinuation?.resume()
        firstContinuation = nil
    }
}

@MainActor
private final class PublishThenFetchSnapshotService: MemberSnapshotSyncing {
    private let publishGate = ManualGate()
    private(set) var events: [String] = []

    func publishMemberSnapshot(
        _ snapshot: MemberShareSnapshot,
        target: MemberSnapshotSyncTarget,
        localMemberID: String
    ) async throws {
        events.append("publish-start")
        await publishGate.wait()
        events.append("publish-end")
    }

    func fetchMemberSnapshotBatch(target: MemberSnapshotSyncTarget) async throws -> MemberSnapshotBatch {
        events.append("fetch")
        return MemberSnapshotBatch(
            ownerUserRecordName: "owner-user",
            approvedParticipantUserRecordNames: ["owner-user"],
            snapshots: []
        )
    }

    func fetchAcceptedParticipantCount(target: MemberSnapshotSyncTarget) async throws -> Int { 1 }

    func releasePublish() {
        publishGate.release()
    }
}

@MainActor
private final class FailingPublishSnapshotService: MemberSnapshotSyncing {
    private(set) var events: [String] = []

    func publishMemberSnapshot(
        _ snapshot: MemberShareSnapshot,
        target: MemberSnapshotSyncTarget,
        localMemberID: String
    ) async throws {
        events.append("publish")
        throw CKError(.quotaExceeded)
    }

    func fetchMemberSnapshotBatch(target: MemberSnapshotSyncTarget) async throws -> MemberSnapshotBatch {
        events.append("fetch")
        return MemberSnapshotBatch(
            ownerUserRecordName: "owner-user",
            approvedParticipantUserRecordNames: ["owner-user"],
            snapshots: []
        )
    }

    func fetchAcceptedParticipantCount(target: MemberSnapshotSyncTarget) async throws -> Int { 1 }
}

@MainActor
private final class GatedRefreshSnapshotService: MemberSnapshotSyncing {
    private let fetchGate = ManualGate()
    private(set) var fetchCount = 0
    private(set) var maximumActiveFetches = 0
    private var activeFetches = 0

    func publishMemberSnapshot(
        _ snapshot: MemberShareSnapshot,
        target: MemberSnapshotSyncTarget,
        localMemberID: String
    ) async throws {}

    func fetchMemberSnapshotBatch(target: MemberSnapshotSyncTarget) async throws -> MemberSnapshotBatch {
        fetchCount += 1
        activeFetches += 1
        maximumActiveFetches = max(maximumActiveFetches, activeFetches)
        await fetchGate.wait()
        activeFetches -= 1
        return MemberSnapshotBatch(
            ownerUserRecordName: "owner-user",
            approvedParticipantUserRecordNames: ["owner-user"],
            snapshots: []
        )
    }

    func fetchAcceptedParticipantCount(target: MemberSnapshotSyncTarget) async throws -> Int { 1 }

    func releaseFetch() {
        fetchGate.release()
    }
}

@MainActor
private final class FailingPersistentContainerFactory: ModelContainerBuilding {
    private(set) var requestedStorage: [ModelContainerStorage] = []

    func makeContainer(schema: Schema, storage: ModelContainerStorage) throws -> ModelContainer {
        requestedStorage.append(storage)
        if storage == .persistentCloudKit { throw TestFailure.expected }
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return try ModelContainer(for: schema, configurations: [configuration])
    }
}

@MainActor
private final class StubIdentity: ResetMemberIdentity {
    var name: String
    var memberID: String

    init(name: String, memberID: String) {
        self.name = name
        self.memberID = memberID
    }
}

@MainActor
private final class StubResetStore: DataResetStore {
    enum Failure { case fetch, save }

    private(set) var durableClubs: [BookClub]
    private(set) var durableBooks: [LibraryBook]
    private let failure: Failure?
    private var deletedClubs: [BookClub] = []
    private var deletedBooks: [LibraryBook] = []

    init(clubs: [BookClub], books: [LibraryBook], failure: Failure?) {
        durableClubs = clubs
        durableBooks = books
        self.failure = failure
    }

    func fetchClubs() throws -> [BookClub] {
        if failure == .fetch { throw TestFailure.expected }
        return durableClubs
    }

    func fetchLibraryBooks() throws -> [LibraryBook] { durableBooks }
    func delete(_ club: BookClub) { deletedClubs.append(club) }
    func delete(_ book: LibraryBook) { deletedBooks.append(book) }

    func save() throws {
        if failure == .save { throw TestFailure.expected }
        durableClubs.removeAll { club in deletedClubs.contains { $0 === club } }
        durableBooks.removeAll { book in deletedBooks.contains { $0 === book } }
    }
}

@MainActor
private final class ResetEffectsRecorder {
    private(set) var callCount = 0
    private(set) var events: [String] = []
    private(set) var cleanupTargets: [ClubCleanupTarget] = []
    private let cloudKitError: Error?
    private let purgeCachesError: Error?

    init(cloudKitError: Error? = nil, purgeCachesError: Error? = nil) {
        self.cloudKitError = cloudKitError
        self.purgeCachesError = purgeCachesError
    }

    var sideEffects: DataResetSideEffects {
        DataResetSideEffects(
            cleanupCloudKit: { [weak self] targets, _ in
                self?.cleanupTargets = targets
                self?.events.append("cleanupCloudKit")
                self?.callCount += 1
                if let error = self?.cloudKitError {
                    throw error
                }
            },
            purgeCaches: { [weak self] in
                self?.events.append("purgeCaches")
                self?.callCount += 1
                if let error = self?.purgeCachesError {
                    throw error
                }
            },
            clearImportInbox: { [weak self] in
                self?.events.append("clearImportInbox")
                self?.callCount += 1
            },
            clearNotifications: { [weak self] in
                self?.events.append("clearNotifications")
                self?.callCount += 1
            },
            clearDefaults: { [weak self] in
                self?.events.append("clearDefaults")
                self?.callCount += 1
            }
        )
    }
}

@MainActor
private func XCTAssertThrowsErrorAsync(
    _ expression: @MainActor () async throws -> Void,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        try await expression()
        XCTFail("Expected error", file: file, line: line)
    } catch {
        // Expected.
    }
}

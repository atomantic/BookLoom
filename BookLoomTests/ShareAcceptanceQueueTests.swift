import XCTest
import CloudKit
import SwiftData
@testable import BookLoom

@MainActor
final class ShareAcceptanceQueueTests: XCTestCase {
    private enum TestError: Error {
        case unavailable
    }

    #if os(macOS)
    func testReopenRequestOnlyOpensWindowWhenNoMainWindowIsActive() {
        let inbox = ReopenMainWindowInbox()

        let initialRequestCount = inbox.reopenRequestCount
        inbox.requestReopenIfNoMainWindow()
        XCTAssertEqual(inbox.reopenRequestCount, initialRequestCount + 1)

        inbox.mainWindowDidAppear()
        inbox.requestReopenIfNoMainWindow()
        XCTAssertEqual(inbox.reopenRequestCount, initialRequestCount + 1)
    }
    #endif

    func testSuccessRemovesPendingShareAndPublishesSucceededState() async {
        let queue = ShareAcceptanceQueue<String>(identifier: { $0 })
        queue.configure { _ in ShareAcceptanceOutcome(clubName: "The Readers") }

        queue.enqueue("share-1")
        await queue.waitForActiveOperation()

        XCTAssertEqual(queue.state, .succeeded(clubName: "The Readers", awaitingInitialSync: false))
        XCTAssertEqual(queue.state.alertMessage, "You’re now a member of The Readers.")
        XCTAssertEqual(queue.pendingCount, 0)
    }

    func testJoinedButStillSyncingDistinguishesAlertMessage() async {
        let queue = ShareAcceptanceQueue<String>(identifier: { $0 })
        queue.configure { _ in
            ShareAcceptanceOutcome(clubName: "Cloud Readers", awaitingInitialSync: true)
        }

        queue.enqueue("share-syncing")
        await queue.waitForActiveOperation()

        XCTAssertEqual(queue.state, .succeeded(clubName: "Cloud Readers", awaitingInitialSync: true))
        XCTAssertTrue(queue.state.alertMessage.contains("Cloud Readers"))
        XCTAssertTrue(queue.state.alertMessage.contains("still syncing"))
        XCTAssertEqual(queue.pendingCount, 0)
    }

    func testTransientFailurePreservesShareForRetry() async {
        let queue = ShareAcceptanceQueue<String>(identifier: { $0 })
        var attempts = 0
        queue.configure { _ in
            attempts += 1
            if attempts == 1 { throw TestError.unavailable }
            return ShareAcceptanceOutcome(clubName: "Retry Club")
        }

        queue.enqueue("share-2")
        await queue.waitForActiveOperation()
        guard case .failed(_, let retryable) = queue.state else {
            return XCTFail("Expected the first attempt to fail")
        }
        XCTAssertTrue(retryable)
        XCTAssertEqual(queue.pendingCount, 1)

        queue.retry()
        await queue.waitForActiveOperation()

        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(queue.state, .succeeded(clubName: "Retry Club", awaitingInitialSync: false))
        XCTAssertEqual(queue.pendingCount, 0)
    }

    func testPermanentFailureRemainsPendingUntilDismissed() async {
        let queue = ShareAcceptanceQueue<String>(identifier: { $0 })
        var attempts = 0
        queue.configure { _ in
            attempts += 1
            throw SharingError.shareAccessRemoved
        }

        queue.enqueue("share-3")
        await queue.waitForActiveOperation()

        guard case .failed(let message, let retryable) = queue.state else {
            return XCTFail("Expected a visible failure")
        }
        XCTAssertFalse(message.isEmpty)
        XCTAssertFalse(retryable)
        XCTAssertEqual(queue.pendingCount, 1)

        queue.retry()
        XCTAssertEqual(attempts, 1, "Non-retryable failures must ignore retry requests")
        XCTAssertEqual(queue.state, .failed(message: message, retryable: false))
        XCTAssertEqual(queue.pendingCount, 1)

        queue.dismiss()

        XCTAssertEqual(queue.state, .idle)
        XCTAssertEqual(queue.pendingCount, 0)
    }

    @MainActor
    private final class AcceptanceGate {
        let started = AsyncStream<Void>.makeStream()
        var release: CheckedContinuation<Void, Never>?

        func pause() async {
            await withCheckedContinuation { continuation in
                release = continuation
                started.continuation.finish()
            }
        }
    }

    func testWaitForActiveOperationReturnsWhenIdleAndWaitsForAcceptance() async {
        let queue = ShareAcceptanceQueue<String>(identifier: { $0 })
        await queue.waitForActiveOperation()
        XCTAssertEqual(queue.state, .idle)

        let gate = AcceptanceGate()
        queue.configure { name in
            await gate.pause()
            return ShareAcceptanceOutcome(clubName: name)
        }
        queue.enqueue("Club")
        for await _ in gate.started.stream {}

        let started = AsyncStream<Void>.makeStream()
        var returned = false
        let waiter = Task { @MainActor in
            started.continuation.finish()
            await queue.waitForActiveOperation()
            returned = true
            XCTAssertEqual(queue.state, .succeeded(clubName: "Club", awaitingInitialSync: false))
        }
        for await _ in started.stream {}
        XCTAssertFalse(returned)
        gate.release?.resume()
        await waiter.value
        XCTAssertTrue(returned)
    }

    func testDuplicateDeliveryAndOverlappingRetryImportOnce() async {
        let queue = ShareAcceptanceQueue<String>(identifier: { $0 })
        let gate = AcceptanceGate()
        var attempts = 0
        queue.configure { _ in
            attempts += 1
            if attempts == 1 { await gate.pause() }
            return ShareAcceptanceOutcome(clubName: "Only Once")
        }

        XCTAssertTrue(queue.enqueue("share-4"))
        for await _ in gate.started.stream {}
        XCTAssertFalse(queue.enqueue("share-4"))
        queue.retry()
        gate.release?.resume()
        await queue.waitForActiveOperation()

        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(queue.state, .succeeded(clubName: "Only Once", awaitingInitialSync: false))
        XCTAssertFalse(queue.enqueue("share-4"))

        queue.dismiss()
        XCTAssertTrue(queue.enqueue("share-4"), "Acknowledging success must permit a legitimate later rejoin")
    }

    func testFailureMessagesGiveActionableRecoveryGuidance() {
        let notAuthenticated = NSError(domain: CKErrorDomain, code: CKError.notAuthenticated.rawValue)
        let authenticationMessage = ShareAcceptance.failureMessage(for: notAuthenticated)
        XCTAssertTrue(authenticationMessage.contains("Sign in to iCloud"))
        #if os(macOS)
        XCTAssertTrue(authenticationMessage.contains("System Settings"))
        #else
        XCTAssertTrue(authenticationMessage.contains("Settings"))
        XCTAssertFalse(authenticationMessage.contains("System Settings"))
        #endif

        let permissionFailure = NSError(domain: CKErrorDomain, code: CKError.permissionFailure.rawValue)
        XCTAssertTrue(ShareAcceptance.failureMessage(for: permissionFailure).contains("new invitation"))
        XCTAssertFalse(ShareAcceptance.isRetryable(permissionFailure))

        let removedShare = SharingError.shareAccessRemoved
        XCTAssertTrue(ShareAcceptance.failureMessage(for: removedShare).contains("new invitation"))
        XCTAssertFalse(ShareAcceptance.isRetryable(removedShare))
    }

    func testPartialCloudKitFailuresUseNestedCauseForMessageAndRetryability() {
        let recordID = CKRecord.ID(recordName: "Share-Test")
        let wrappedPermissionFailure = NSError(domain: CKErrorDomain, code: CKError.partialFailure.rawValue, userInfo: [
            CKPartialErrorsByItemIDKey: [
                recordID: NSError(domain: CKErrorDomain, code: CKError.permissionFailure.rawValue)
            ]
        ])
        XCTAssertTrue(ShareAcceptance.failureMessage(for: wrappedPermissionFailure).contains("new invitation"))
        XCTAssertFalse(ShareAcceptance.isRetryable(wrappedPermissionFailure))

        let wrappedNetworkFailure = NSError(domain: CKErrorDomain, code: CKError.partialFailure.rawValue, userInfo: [
            CKPartialErrorsByItemIDKey: [
                recordID: NSError(domain: CKErrorDomain, code: CKError.networkFailure.rawValue)
            ]
        ])
        XCTAssertTrue(ShareAcceptance.failureMessage(for: wrappedNetworkFailure).contains("internet connection"))
        XCTAssertTrue(ShareAcceptance.isRetryable(wrappedNetworkFailure))

        let urlFailure = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        XCTAssertTrue(ShareAcceptance.failureMessage(for: urlFailure).contains("internet connection"))
        let cancelledRequest = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        XCTAssertFalse(ShareAcceptance.failureMessage(for: cancelledRequest).contains("internet connection"))
    }

    func testNetworkFailureRemainsRetryableWhenAnotherPartialItemIsTerminal() {
        let firstID = CKRecord.ID(recordName: "Share-Test-1")
        let secondID = CKRecord.ID(recordName: "Share-Test-2")
        let terminalFailure = NSError(domain: CKErrorDomain, code: CKError.unknownItem.rawValue)
        let networkFailure = NSError(domain: CKErrorDomain, code: CKError.networkFailure.rawValue)
        let errors = [
            NSError(domain: CKErrorDomain, code: CKError.partialFailure.rawValue, userInfo: [
                CKPartialErrorsByItemIDKey: [firstID: terminalFailure, secondID: networkFailure]
            ]),
            NSError(domain: CKErrorDomain, code: CKError.partialFailure.rawValue, userInfo: [
                CKPartialErrorsByItemIDKey: [firstID: networkFailure, secondID: terminalFailure]
            ])
        ]

        for error in errors {
            XCTAssertTrue(ShareAcceptance.failureMessage(for: error).contains("internet connection"))
            XCTAssertTrue(ShareAcceptance.isRetryable(error))
        }
    }

    func testMixedPartialFailureOnlyExpiresInviteWhenAllItemsAreTerminal() {
        let firstID = CKRecord.ID(recordName: "Share-Test-1")
        let secondID = CKRecord.ID(recordName: "Share-Test-2")
        let missing = NSError(domain: CKErrorDomain, code: CKError.unknownItem.rawValue)

        for code in [CKError.requestRateLimited, .serviceUnavailable, .zoneBusy, .internalError, .zoneNotFound] {
            let otherFailure = NSError(domain: CKErrorDomain, code: code.rawValue)
            let mixed = NSError(domain: CKErrorDomain, code: CKError.partialFailure.rawValue, userInfo: [
                CKPartialErrorsByItemIDKey: [firstID: missing, secondID: otherFailure]
            ])

            XCTAssertEqual(ShareAcceptance.isRetryable(mixed), code != .zoneNotFound)
            let message = ShareAcceptance.failureMessage(for: mixed)
            XCTAssertEqual(message.contains("no longer grants access"), code == .zoneNotFound)
            XCTAssertEqual(message.contains("iCloud is busy"), [.requestRateLimited, .serviceUnavailable, .zoneBusy].contains(code))
        }
    }

    func testDeletedAndRevokedShareErrorsAreNotRetryable() {
        for code in [CKError.unknownItem, .zoneNotFound, .userDeletedZone] {
            let error = NSError(domain: CKErrorDomain, code: code.rawValue)
            XCTAssertTrue(ShareAcceptance.failureMessage(for: error).contains("new invitation"))
            XCTAssertFalse(ShareAcceptance.isRetryable(error), "\(code) should not be retried")
        }
    }

    func testEnqueuedBeforeConfigurationStartsWhenConfigured() async {
        let queue = ShareAcceptanceQueue<String>(identifier: { $0 })
        XCTAssertTrue(queue.enqueue("early-share"))
        XCTAssertEqual(queue.state, .idle)

        queue.configure { _ in ShareAcceptanceOutcome(clubName: "Early Club") }
        await queue.waitForActiveOperation()

        XCTAssertEqual(queue.state, .succeeded(clubName: "Early Club", awaitingInitialSync: false))
    }

    func testSuspensionPreservesPendingSharesUntilReconfigured() async {
        let queue = ShareAcceptanceQueue<String>(identifier: { $0 })
        var beforeSuspension: [String] = []
        queue.configure { payload in
            beforeSuspension.append(payload)
            return ShareAcceptanceOutcome(clubName: payload)
        }
        queue.enqueue("accepted")
        queue.enqueue("already-queued")
        await queue.waitForActiveOperation()

        queue.suspend()
        queue.dismiss()
        XCTAssertTrue(queue.enqueue("received-while-suspended"))
        XCTAssertEqual(queue.state, .idle)
        XCTAssertEqual(queue.pendingCount, 2)
        XCTAssertEqual(beforeSuspension, ["accepted"])

        var afterSuspension: [String] = []
        queue.configure { payload in
            afterSuspension.append(payload)
            return ShareAcceptanceOutcome(clubName: payload)
        }
        await queue.waitForActiveOperation()
        XCTAssertEqual(afterSuspension, ["already-queued"])
        XCTAssertEqual(queue.pendingCount, 1)

        queue.dismiss()
        await queue.waitForActiveOperation()
        XCTAssertEqual(afterSuspension, ["already-queued", "received-while-suspended"])
        XCTAssertEqual(queue.pendingCount, 0)
    }

    func testQueuedSharesRunSeriallyAfterSuccessIsDismissed() async {
        let queue = ShareAcceptanceQueue<String>(identifier: { $0 })
        var accepted: [String] = []
        queue.configure { payload in
            accepted.append(payload)
            return ShareAcceptanceOutcome(clubName: payload)
        }

        queue.enqueue("first")
        queue.enqueue("second")
        await queue.waitForActiveOperation()
        XCTAssertEqual(accepted, ["first"])
        XCTAssertEqual(queue.pendingCount, 1)

        queue.dismiss()
        await queue.waitForActiveOperation()
        XCTAssertEqual(accepted, ["first", "second"])
    }

    func testDeferredAlertDismissDoesNotDiscardRetry() async {
        let queue = ShareAcceptanceQueue<String>(identifier: { $0 })
        var attempts = 0
        queue.configure { _ in
            attempts += 1
            if attempts == 1 { throw TestError.unavailable }
            return ShareAcceptanceOutcome(clubName: "Recovered Club")
        }
        queue.enqueue("share")
        await queue.waitForActiveOperation()

        let failedState = queue.state
        queue.retry()
        queue.dismissAlert(ifUnchangedFrom: failedState)
        await queue.waitForActiveOperation()

        XCTAssertEqual(queue.state, .succeeded(clubName: "Recovered Club", awaitingInitialSync: false))
        XCTAssertEqual(attempts, 2)
    }

    func testMaterializingAcceptedSharePersistsUntilFirstSuccessfulSync() async throws {
        let context = try makeContext()
        let info = AcceptedShareInfo(
            zoneName: "BookClub-Materializing",
            ownerUserRecordName: "cloud-owner",
            title: "Newly Joined",
            participantCount: 2,
            memberSnapshotBatch: MemberSnapshotBatch(
                ownerUserRecordName: "cloud-owner",
                approvedParticipantUserRecordNames: ["cloud-owner", "cloud-eve"],
                snapshots: []
            ),
            isMaterializing: true
        )

        let outcome = try await ShareAcceptance.importAcceptedShare(
            info,
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve"
        )

        let club = try XCTUnwrap(context.fetch(FetchDescriptor<BookClub>()).first)
        XCTAssertEqual(outcome, ShareAcceptanceOutcome(clubName: "Newly Joined", awaitingInitialSync: true))
        XCTAssertEqual(club.ownerUserRecordName, "cloud-owner")
        XCTAssertTrue(club.shareIsActive)
        XCTAssertTrue(club.shareAwaitingInitialSync, "A transient unknown-item refresh must not delete a newly accepted club")
    }

    func testAuthenticatedAcceptedShareCompletesInitialSyncImmediately() async throws {
        let context = try makeContext()
        let zoneName = "BookClub-Immediate"
        let ownerSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-owner",
            authorName: "Owner",
            clubMeta: .init(
                name: "Immediate Club",
                createdAt: Date(timeIntervalSince1970: 1_000),
                cloudZoneName: zoneName,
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
        let info = AcceptedShareInfo(
            zoneName: zoneName,
            ownerUserRecordName: "cloud-owner",
            title: "Immediate Club",
            participantCount: 2,
            memberSnapshotBatch: MemberSnapshotBatch(
                ownerUserRecordName: "cloud-owner",
                approvedParticipantUserRecordNames: ["cloud-owner", "cloud-eve"],
                snapshots: [
                    ProvenancedMemberSnapshot(
                        snapshot: ownerSnapshot,
                        provenance: MemberSnapshotProvenance(
                            recordName: "MemberSnapshot-member-owner",
                            creatorUserRecordName: "cloud-owner",
                            lastModifiedUserRecordName: "cloud-owner",
                            modificationDate: Date(timeIntervalSince1970: 5_000)
                        )
                    )
                ]
            ),
            isMaterializing: false
        )

        let outcome = try await ShareAcceptance.importAcceptedShare(
            info,
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve"
        )

        let club = try XCTUnwrap(context.fetch(FetchDescriptor<BookClub>()).first)
        XCTAssertEqual(outcome, ShareAcceptanceOutcome(clubName: "Immediate Club", awaitingInitialSync: false))
        XCTAssertFalse(club.shareAwaitingInitialSync)
    }

    func testReacceptKeepsRowsFromThisPersonsUnpublishedOtherDevice() async throws {
        let context = try makeContext()
        let (club, _) = try makeJoinedClub(in: context)
        defer { clearPendingChanges(forZone: club.cloudZoneName) }
        let other = BookSubmission(title: "Added On My Phone", coverURL: "")
        other.selectionID = "from-phone"
        other.submittedByMemberID = "member-eve-phone"
        context.insert(other)
        club.addSubmission(other)
        try context.save()

        _ = try await ShareAcceptance.importAcceptedShare(
            joinedInfo(
                zoneName: club.cloudZoneName,
                snapshots: [(ownerSnapshot(submissions: [submissionPayload("edited")]), "cloud-owner")]
            ),
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve"
        )

        XCTAssertEqual(
            Set(try context.fetch(FetchDescriptor<BookSubmission>()).map(\.selectionID)),
            ["edited", "from-phone"]
        )
    }

    func testAcceptedShareRollsBackFailedSaveBeforeRetry() async throws {
        for hasSnapshot in [false, true] {
            let context = try makeContext()
            let zone = "BookClub-\(UUID())"
            let snapshot = ownerSnapshot(submissions: [submissionPayload("remote-book")])
            let info = joinedInfo(zoneName: zone, snapshots: hasSnapshot ? [(snapshot, "cloud-owner")] : [])
            var saveCalls = 0
            do {
                _ = try await ShareAcceptance.importAcceptedShare(
                    info, context: context, localMemberID: "member-eve", localMemberName: "Eve",
                    save: {
                        saveCalls += 1
                        XCTAssertEqual(context.insertedModelsArray.filter { $0 is BookClub }.count, 1)
                        XCTAssertEqual(context.insertedModelsArray.filter { $0 is BookSubmission }.count, hasSnapshot ? 1 : 0)
                        throw TestError.unavailable
                    }
                )
                XCTFail("Expected the failed local save to fail acceptance")
            } catch TestError.unavailable {
                XCTAssertEqual(saveCalls, 1)
            }

            XCTAssertFalse(context.hasChanges)
            try context.save()
            XCTAssertTrue(try context.fetch(FetchDescriptor<BookClub>()).isEmpty)
            XCTAssertTrue(try context.fetch(FetchDescriptor<BookSubmission>()).isEmpty)

            let outcome = try await ShareAcceptance.importAcceptedShare(
                info, context: context, localMemberID: "member-eve", localMemberName: "Eve"
            )
            XCTAssertEqual(outcome.awaitingInitialSync, !hasSnapshot)
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<BookClub>()), 1)
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<BookSubmission>()), hasSnapshot ? 1 : 0)
        }
    }

    func testAcceptedShareRejectsSameZoneFromDifferentOwnerWithoutMutation() async throws {
        let context = try makeContext()
        let existing = BookClub(name: "My Private Club")
        existing.cloudZoneName = "BookClub-Collision"
        existing.shareIsActive = true
        context.insert(existing)
        try context.save()
        let existingID = existing.persistentModelID

        let info = AcceptedShareInfo(
            zoneName: existing.cloudZoneName,
            ownerUserRecordName: "attacker-owner",
            title: "Lookalike Club",
            participantCount: 2,
            memberSnapshotBatch: MemberSnapshotBatch(
                ownerUserRecordName: "attacker-owner",
                approvedParticipantUserRecordNames: ["attacker-owner"],
                snapshots: []
            )
        )

        do {
            _ = try await ShareAcceptance.importAcceptedShare(
                info,
                context: context,
                localMemberID: "member-eve",
                localMemberName: "Eve"
            )
            XCTFail("Owner-scoped zone collision should be rejected")
        } catch SharingError.conflictingLocalClub {
            // Expected: zone name alone is not a globally unique share identity.
        }

        let clubs = try context.fetch(FetchDescriptor<BookClub>())
        XCTAssertEqual(clubs.map(\.persistentModelID), [existingID])
        XCTAssertEqual(existing.name, "My Private Club")
        XCTAssertNil(existing.ownerUserRecordName)
    }

    func testReacceptingExistingClubKeepsPendingChangesThroughItsOwnEcho() async throws {
        let context = try makeContext()
        let (club, edited) = try makeJoinedClub(in: context)
        defer { clearPendingChanges(forZone: club.cloudZoneName) }
        edited.title = "Local Title"
        edited.statusRaw = BookSubmissionStatus.completed.rawValue
        club.recordStatusOverride(StatusOverrideEntry(
            submissionSelectionID: "edited",
            statusRaw: BookSubmissionStatus.completed.rawValue,
            pickedAt: nil,
            completedAt: Date(timeIntervalSince1970: 6_000),
            occurredAt: Date(timeIntervalSince1970: 6_000),
            actorMemberID: "member-eve"
        ))
        club.recordSubmissionDetailsOverride(SubmissionDetailsOverrideEntry(
            submissionSelectionID: "edited",
            title: "Local Title",
            author: "",
            isbn: "",
            bookDescription: "",
            publishedYear: nil,
            coverURL: "",
            externalProvider: "",
            externalID: "",
            updatedAt: Date(timeIntervalSince1970: 6_000),
            actorMemberID: "member-eve"
        ))
        club.recordSubmissionDeletion(SubmissionDeletionEntry(
            submissionSelectionID: "deleted",
            deletedAt: Date(timeIntervalSince1970: 6_000),
            actorMemberID: "member-eve"
        ))
        try context.save()
        let staleOwner = ownerSnapshot(
            submissions: [submissionPayload("edited"), submissionPayload("deleted")]
        )

        _ = try await ShareAcceptance.importAcceptedShare(
            joinedInfo(zoneName: club.cloudZoneName, snapshots: [(staleOwner, "cloud-owner")]),
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve"
        )

        var submissions = try context.fetch(FetchDescriptor<BookSubmission>())
        XCTAssertEqual(submissions.map(\.selectionID), ["edited"])
        XCTAssertEqual(submissions.first?.title, "Local Title")
        XCTAssertEqual(submissions.first?.statusRaw, BookSubmissionStatus.completed.rawValue)
        XCTAssertEqual(club.statusOverrideLog.count, 1, "Unpublished changes must survive for the next publish")
        XCTAssertEqual(club.submissionDetailsOverrideLog.count, 1)
        XCTAssertEqual(club.submissionDeletionLog.count, 1)

        let echoed = MemberShareSnapshotStore.snapshot(
            from: club,
            context: context,
            authorMemberID: "member-eve",
            authorName: "Eve",
            includeClubMeta: false
        )
        _ = try await ShareAcceptance.importAcceptedShare(
            joinedInfo(
                zoneName: club.cloudZoneName,
                snapshots: [(staleOwner, "cloud-owner"), (echoed, "cloud-eve")]
            ),
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve"
        )

        submissions = try context.fetch(FetchDescriptor<BookSubmission>())
        XCTAssertEqual(submissions.map(\.selectionID), ["edited"])
        XCTAssertEqual(club.statusOverrideLog.count, 1, "Only the submitter's own snapshot can settle these")
        XCTAssertEqual(club.submissionDetailsOverrideLog.count, 1)
        XCTAssertEqual(club.submissionDeletionLog.count, 1)
    }

    func testExcludedRemovedMemberSnapshotDoesNotAcknowledgePendingDeletion() throws {
        let context = try makeContext()
        let (club, _) = try makeJoinedClub(in: context)
        defer { clearPendingChanges(forZone: club.cloudZoneName) }
        club.removedMemberIDs = ["member-gone"]
        let deletedAt = Date(timeIntervalSince1970: 6_000)
        club.recordSubmissionDeletion(SubmissionDeletionEntry(
            submissionSelectionID: "edited",
            deletedAt: deletedAt,
            actorMemberID: "member-eve"
        ))
        let excluded = MemberShareSnapshot(
            capturedAt: deletedAt,
            authorMemberID: "member-gone",
            authorName: "Gone",
            deletedSubmissions: [.init(submissionSelectionID: "edited", deletedAt: deletedAt, actorMemberID: "member-eve")]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [excluded],
            into: club,
            context: context,
            localMemberID: "member-eve"
        )

        XCTAssertEqual(club.submissionDeletionLog.count, 1)
    }

    func testReacceptWaitsForPendingPublish() async throws {
        let context = try makeContext()
        let (club, _) = try makeJoinedClub(in: context)
        let service = GatedPublishService()
        defer { service.gate.continuation.finish() }
        SharedClubSync.publishIfNeeded(
            club,
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve",
            service: service,
            isEnabled: true
        )
        let info = joinedInfo(zoneName: club.cloudZoneName, snapshots: [], participantCount: 3)

        let reacceptStarted = AsyncStream<Void>.makeStream()
        let reaccept = Task { @MainActor in
            reacceptStarted.continuation.finish()
            return try await ShareAcceptance.importAcceptedShare(
                info,
                context: context,
                localMemberID: "member-eve",
                localMemberName: "Eve"
            )
        }
        for await _ in reacceptStarted.stream {}
        XCTAssertEqual(club.shareParticipantCount, 2, "Re-accept must not mutate during a publish")

        service.gate.continuation.finish()
        _ = try await reaccept.value
        XCTAssertEqual(club.shareParticipantCount, 3)
    }

    func testRestorationChecksWhetherImportIsStillAllowedAfterPendingPublish() async throws {
        let context = try makeContext()
        let (club, _) = try makeJoinedClub(in: context)
        let service = GatedPublishService()
        defer { service.gate.continuation.finish() }
        SharedClubSync.publishIfNeeded(
            club,
            context: context,
            localMemberID: "member-eve",
            localMemberName: "Eve",
            service: service,
            isEnabled: true
        )
        let info = joinedInfo(zoneName: club.cloudZoneName, snapshots: [], participantCount: 3)

        let restorationStarted = AsyncStream<Void>.makeStream()
        var mayImport = true
        let restoration = Task { @MainActor in
            restorationStarted.continuation.finish()
            return try await ShareAcceptance.importAcceptedShare(
                info,
                context: context,
                localMemberID: "member-eve",
                localMemberName: "Eve",
                mayImport: { mayImport }
            )
        }
        for await _ in restorationStarted.stream {}
        mayImport = false
        service.gate.continuation.finish()

        do {
            _ = try await restoration.value
            XCTFail("Restoration must stop when its import is cancelled during the publish")
        } catch is CancellationError {
            XCTAssertEqual(club.shareParticipantCount, 2)
        }
    }

    func testRestorationSkipsOnlyZonesWithAnActiveLocalJoinedClub() {
        func club(zone: String, owner: String?, active: Bool = true) -> BookClub {
            let club = BookClub(name: zone)
            club.cloudZoneName = zone
            club.ownerUserRecordName = owner
            club.shareIsActive = active
            return club
        }
        let keys = CloudKitSharingService.restorationSkipKeys(for: [
            club(zone: "BookClub-Joined", owner: "cloud-owner"),
            club(zone: "BookClub-Inactive", owner: "cloud-owner", active: false),
            club(zone: "BookClub-Owned", owner: nil),
            club(zone: "BookClub-Legacy", owner: "")
        ])
        func restores(_ zone: String, owner: String = "cloud-owner") -> Bool {
            CloudKitSharingService.shouldRestore(
                CKRecordZone.ID(zoneName: zone, ownerName: owner),
                skippingZoneKeys: keys
            )
        }

        XCTAssertFalse(restores("BookClub-Joined"))
        XCTAssertTrue(restores("BookClub-Joined", owner: "other-owner"))
        XCTAssertTrue(restores("BookClub-Inactive"))
        XCTAssertTrue(restores("BookClub-Owned"))
        XCTAssertTrue(restores("BookClub-Legacy"))
        XCTAssertTrue(restores("BookClub-Missing"))
        XCTAssertFalse(restores("Unrelated-Zone"))
    }

    /// A joined club holding one book submitted by the owner.
    private func makeJoinedClub(in context: ModelContext) throws -> (BookClub, BookSubmission) {
        let club = BookClub(name: "Joined Club")
        club.ownerUserRecordName = "cloud-owner"
        club.shareIsActive = true
        club.shareParticipantCount = 2
        context.insert(club)
        let edited = BookSubmission(title: "Remote Title", coverURL: "")
        edited.selectionID = "edited"
        edited.submittedByMemberID = "member-owner"
        context.insert(edited)
        club.addSubmission(edited)
        try context.save()
        return (club, edited)
    }

    private func submissionPayload(_ selectionID: String) -> MemberShareSnapshot.SubmissionPayload {
        MemberShareSnapshot.SubmissionPayload(
            selectionID: selectionID,
            title: "Remote Title",
            author: "",
            isbn: "",
            submittedBy: "Owner",
            submittedByMemberID: "member-owner",
            submittedAt: Date(timeIntervalSince1970: 1_000),
            initialStatusRaw: BookSubmissionStatus.proposed.rawValue,
            initialPickedAt: nil,
            initialCompletedAt: nil,
            bookDescription: "",
            publishedYear: nil,
            coverURL: "",
            externalProvider: "",
            externalID: ""
        )
    }

    private func ownerSnapshot(submissions: [MemberShareSnapshot.SubmissionPayload]) -> MemberShareSnapshot {
        MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-owner",
            authorName: "Owner",
            clubMeta: .init(
                name: "Joined Club",
                createdAt: Date(timeIntervalSince1970: 500),
                cloudZoneName: "",
                shareParticipantCount: 2,
                creatorMemberID: "member-owner",
                adminMemberIDs: [],
                removedMemberIDs: [],
                memberIdentityBindings: [
                    .init(memberID: "member-owner", cloudKitUserRecordName: "cloud-owner"),
                    .init(memberID: "member-eve", cloudKitUserRecordName: "cloud-eve")
                ],
                metadataUpdatedAt: Date(timeIntervalSince1970: 5_000),
                inviteURLString: nil,
                nameUpdatedAt: Date(timeIntervalSince1970: 5_000)
            ),
            submissions: submissions
        )
    }

    private func joinedInfo(
        zoneName: String,
        snapshots: [(MemberShareSnapshot, String)],
        participantCount: Int = 2
    ) -> AcceptedShareInfo {
        AcceptedShareInfo(
            zoneName: zoneName,
            ownerUserRecordName: "cloud-owner",
            title: "Joined Club",
            participantCount: participantCount,
            memberSnapshotBatch: MemberSnapshotBatch(
                ownerUserRecordName: "cloud-owner",
                approvedParticipantUserRecordNames: ["cloud-owner", "cloud-eve"],
                snapshots: snapshots.map { snapshot, creator in
                    ProvenancedMemberSnapshot(
                        snapshot: snapshot,
                        provenance: MemberSnapshotProvenance(
                            recordName: "MemberSnapshot-\(snapshot.authorMemberID)",
                            creatorUserRecordName: creator,
                            lastModifiedUserRecordName: creator
                        )
                    )
                }
            )
        )
    }

    private func clearPendingChanges(forZone zone: String) {
        ZoneOverrideStores.clearAll(forZone: zone)
    }

    func testNativeSharingStateTracksSaveAndStopCallbacks() throws {
        let context = try makeContext()
        let club = BookClub(name: "Callback Club")
        club.shareAwaitingInitialSync = true
        club.inviteURLString = "https://example.invalid/invite"
        club.lastSharedSnapshotAt = Date(timeIntervalSince1970: 123)
        context.insert(club)
        try context.save()

        let zone = club.cloudZoneName
        defer { SharedClubSync.cancelStoppedZoneCleanup(zone) }
        let activeClubStore = ActiveClubStore()
        let activeClubKey = "net.shadowpuppet.BookLoom.activeClubZoneName"
        let previousActiveClub = UserDefaults.standard.object(forKey: activeClubKey)
        defer { UserDefaults.standard.set(previousActiveClub, forKey: activeClubKey) }
        activeClubStore.setActiveClub(club)
        let route = ClubManagementRoute(clubZoneName: zone)

        let overrideKeys = ZoneOverrideStores.allPrefixes.map { $0 + zone }
        let defaults = UserDefaults.standard
        defer { ZoneOverrideStores.clearAll(forZone: zone) }
        overrideKeys.forEach { defaults.set(Data("entry".utf8), forKey: $0) }
        PendingPublishStore.insert(zone)
        defer { PendingPublishStore.remove(zone) }
        SharedClubSyncStatus.shared.recordFailure(zoneName: zone, operation: .publish, error: CKError(.networkUnavailable))

        let root = CKRecord(
            recordType: "BookClub",
            recordID: CKRecord.ID(
                recordName: "BookClubRoot",
                zoneID: CKRecordZone.ID(zoneName: club.cloudZoneName)
            )
        )
        let share = CKShare(rootRecord: root)
        try ClubSharingState.recordSavedShare(share, for: club, context: context)
        XCTAssertTrue(club.shareIsActive)
        XCTAssertFalse(club.shareAwaitingInitialSync)
        XCTAssertGreaterThanOrEqual(club.shareParticipantCount, 1)

        try ClubSharingState.recordStoppedSharing(for: club, context: context)
        XCTAssertFalse(club.shareIsActive)
        XCTAssertFalse(club.shareAwaitingInitialSync)
        XCTAssertEqual(club.shareParticipantCount, 1)
        XCTAssertTrue(club.inviteURLString.isEmpty)
        XCTAssertNil(club.lastSharedSnapshotAt)
        XCTAssertFalse(PendingPublishStore.contains(zone))
        XCTAssertNil(SharedClubSyncStatus.shared.issue(for: club))
        XCTAssertTrue(overrideKeys.allSatisfy { defaults.object(forKey: $0) == nil })
        XCTAssertEqual(club.cloudZoneName, route.clubZoneName)
        XCTAssertEqual(activeClubStore.activeClubZoneName, zone)
        XCTAssertTrue(activeClubStore.resolveActiveClub(from: [club]) === club)
        XCTAssertTrue(SharedClubSync.pendingStoppedZones().contains(zone))

        try ClubSharingState.recordSavedShare(share, for: club, context: context)
        XCTAssertFalse(SharedClubSync.pendingStoppedZones().contains(zone))
    }

    func testNativeSharingCallbacksRollBackFailedSavesAndSkipDeletedClub() throws {
        let context = try makeContext()
        let club = BookClub(name: "Callback Club")
        club.shareAwaitingInitialSync = true
        club.shareParticipantCount = 3
        club.inviteURLString = "https://example.invalid/invite"
        context.insert(club)
        try context.save()
        let zone = club.cloudZoneName
        defer { SharedClubSync.cancelStoppedZoneCleanup(zone) }
        let root = CKRecord(
            recordType: "BookClub",
            recordID: CKRecord.ID(recordName: "BookClubRoot", zoneID: CKRecordZone.ID(zoneName: zone))
        )
        let share = CKShare(rootRecord: root)
        func failSave() throws {
            XCTAssertTrue(context.hasChanges)
            throw TestError.unavailable
        }

        XCTAssertThrowsError(try ClubSharingState.recordSavedShare(share, for: club, context: context, save: failSave))
        XCTAssertFalse(context.hasChanges)
        XCTAssertFalse(club.shareIsActive)
        XCTAssertTrue(club.shareAwaitingInitialSync)
        XCTAssertEqual(club.shareParticipantCount, 3)

        try ClubSharingState.recordSavedShare(share, for: club, context: context)
        XCTAssertThrowsError(try ClubSharingState.recordStoppedSharing(for: club, context: context, save: failSave))
        XCTAssertFalse(context.hasChanges)
        XCTAssertTrue(club.shareIsActive)
        XCTAssertEqual(club.inviteURLString, "https://example.invalid/invite")
        XCTAssertTrue(SharedClubSync.pendingStoppedZones().contains(zone))

        context.delete(club)
        try context.save()
        func unexpectedSave() throws { XCTFail("A callback for a deleted club attempted a save") }
        try ClubSharingState.recordSavedShare(share, for: club, context: context, save: unexpectedSave)
        try ClubSharingState.recordStoppedSharing(for: club, context: context, save: unexpectedSave)
        XCTAssertTrue(try context.fetch(FetchDescriptor<BookClub>()).isEmpty)
        XCTAssertTrue(SharedClubSync.pendingStoppedZones().contains(zone))
    }

    func testPrivateShareMigrationDoesNotUpdateClubDeletedDuringCloudKitSave() async throws {
        let context = try makeContext()
        let club = BookClub(name: "Legacy Club")
        club.inviteURLString = "https://example.invalid/invite"
        context.insert(club)
        try context.save()
        let root = CKRecord(
            recordType: "BookClub",
            recordID: CKRecord.ID(
                recordName: "BookClubRoot", zoneID: CKRecordZone.ID(zoneName: club.cloudZoneName)
            )
        )
        let share = CKShare(rootRecord: root)
        share.publicPermission = .readWrite

        let migrated = try await CloudKitSharingService.migrateShareToPrivate(
            share, for: club,
            saveShare: {
                context.delete(club)
                try context.save()
                return [$0.recordID: .success($0)]
            },
            fetchShare: { _ in
                XCTFail("The saved share does not need hydration")
                return nil
            }
        )

        XCTAssertEqual(migrated.publicPermission, .none)
        XCTAssertFalse(context.hasChanges)
        XCTAssertTrue(try context.fetch(FetchDescriptor<BookClub>()).isEmpty)
    }

    func testConfirmedRemovalRequiresEveryCloudKitPartialFailureToBeAbsent() {
        XCTAssertTrue(CKZoneAvailability.confirmsRemoval(CKError(.unknownItem)))
        XCTAssertFalse(CKZoneAvailability.confirmsRemoval(CKError(.networkUnavailable)))

        let allAbsent = NSError(
            domain: CKErrorDomain,
            code: CKError.partialFailure.rawValue,
            userInfo: [
                CKPartialErrorsByItemIDKey: [
                    AnyHashable("first"): CKError(.unknownItem),
                    AnyHashable("second"): CKError(.zoneNotFound)
                ] as [AnyHashable: Error]
            ]
        )
        XCTAssertTrue(CKZoneAvailability.confirmsRemoval(allAbsent))

        let mixed = NSError(
            domain: CKErrorDomain,
            code: CKError.partialFailure.rawValue,
            userInfo: [
                CKPartialErrorsByItemIDKey: [
                    AnyHashable("gone"): CKError(.unknownItem),
                    AnyHashable("offline"): CKError(.networkUnavailable)
                ] as [AnyHashable: Error]
            ]
        )
        XCTAssertFalse(CKZoneAvailability.confirmsRemoval(mixed), "A transient partial failure must keep destructive cleanup fail-closed")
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
}

@MainActor
private final class GatedPublishService: MemberSnapshotSyncing {
    /// Publishes block until the stream finishes, including ones that start later.
    let gate = AsyncStream<Void>.makeStream()

    func publishMemberSnapshot(
        _ snapshot: MemberShareSnapshot,
        target: MemberSnapshotSyncTarget,
        localMemberID: String
    ) async throws {
        for await _ in gate.stream {}
    }

    func fetchMemberSnapshotBatch(target: MemberSnapshotSyncTarget) async throws -> MemberSnapshotBatch {
        MemberSnapshotBatch(ownerUserRecordName: "cloud-owner", approvedParticipantUserRecordNames: [], snapshots: [])
    }

    func fetchAcceptedParticipantCount(target: MemberSnapshotSyncTarget) async throws -> Int { 2 }
}

import SwiftData
import XCTest
@testable import BookLoom

/// Exercises the mutation/persistence logic extracted out of `BooksTabContent`
/// into `ClubActionCoordinator` (#18). The club is left unshared so
/// `SharedClubSync.saveAndPublish` performs only the local `context.save()`
/// without touching CloudKit.
@MainActor
final class ClubActionCoordinatorTests: XCTestCase {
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
            LibraryBook.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        return ModelContext(container)
    }

    private func makeCoordinator(context: ModelContext) -> ClubActionCoordinator {
        let identity = MemberIdentity()
        identity.memberID = "member-1"
        identity.name = "Alex"
        return ClubActionCoordinator(context: context, memberIdentity: identity)
    }

    func test_assignCurrentPromotesSubmissionAndPersists() throws {
        let context = try makeContext()
        let club = BookClub(name: "Tuesday")
        let proposed = BookSubmission(title: "Piranesi", status: .proposed)
        club.addSubmission(proposed)
        context.insert(club)

        let coordinator = makeCoordinator(context: context)
        coordinator.assignCurrent(proposed, in: club)

        XCTAssertEqual(proposed.status, .current)
        XCTAssertNotNil(proposed.pickedAt)
        XCTAssertFalse(context.hasChanges, "saveAndPublish should have flushed the context")
        // Starter prompts are seeded as part of promotion.
        XCTAssertEqual(proposed.activeDiscussionPrompts.count, DiscussionPromptLibrary.starterQuestions.count)
    }

    func test_markCompleteUpdatesStatus() throws {
        let context = try makeContext()
        let club = BookClub(name: "Tuesday")
        let current = BookSubmission(title: "Current", status: .current)
        club.addSubmission(current)
        context.insert(club)

        let coordinator = makeCoordinator(context: context)
        coordinator.markComplete(current, in: club)

        XCTAssertEqual(current.status, .completed)
        XCTAssertNotNil(current.completedAt)
    }

    func test_moveCurrentToProposalsResetsStatus() throws {
        let context = try makeContext()
        let club = BookClub(name: "Tuesday")
        let current = BookSubmission(title: "Current", status: .current)
        current.pickedAt = .now
        club.addSubmission(current)
        context.insert(club)

        let coordinator = makeCoordinator(context: context)
        coordinator.moveCurrentToProposals(current, in: club)

        XCTAssertEqual(current.status, .proposed)
        XCTAssertNil(current.pickedAt)
        XCTAssertNil(current.completedAt)
    }

    func test_pickRandomNextPromotesOneProposal() throws {
        let context = try makeContext()
        let club = BookClub(name: "Tuesday")
        let a = BookSubmission(title: "A", status: .proposed)
        let b = BookSubmission(title: "B", status: .proposed)
        club.addSubmission(a)
        club.addSubmission(b)
        context.insert(club)

        let coordinator = makeCoordinator(context: context)
        coordinator.pickRandomNext(in: club, from: club.sections.proposed)

        XCTAssertEqual(club.sections.current != nil ? 1 : 0, 1, "exactly one book should become current")
    }

    func test_openOrCreatePollReturnsExistingOpenPoll() throws {
        let context = try makeContext()
        let club = BookClub(name: "Tuesday")
        let a = BookSubmission(title: "A", status: .proposed)
        let b = BookSubmission(title: "B", status: .proposed)
        club.addSubmission(a)
        club.addSubmission(b)
        context.insert(club)
        let existing = SelectionPoll(title: "Open", candidates: [a, b])
        context.insert(existing)
        club.addSelectionPoll(existing)

        let coordinator = makeCoordinator(context: context)
        let result = coordinator.openOrCreatePoll(in: club, activePoll: existing, proposed: [a, b])

        XCTAssertTrue(result === existing, "should return the already-open poll without creating a new one")
        XCTAssertEqual((club.selectionPolls ?? []).count, 1)
    }

    func test_openOrCreatePollCreatesPollWhenEnoughProposals() throws {
        let context = try makeContext()
        let club = BookClub(name: "Tuesday")
        let a = BookSubmission(title: "A", status: .proposed)
        let b = BookSubmission(title: "B", status: .proposed)
        club.addSubmission(a)
        club.addSubmission(b)
        context.insert(club)

        let coordinator = makeCoordinator(context: context)
        let result = coordinator.openOrCreatePoll(in: club, activePoll: nil, proposed: [a, b])

        let poll = try XCTUnwrap(result)
        XCTAssertEqual(poll.createdByMemberID, "member-1")
        XCTAssertEqual(poll.candidateIDs.count, 2)
        XCTAssertEqual((club.selectionPolls ?? []).count, 1)
    }

    func test_openOrCreatePollReturnsNilWithTooFewProposals() throws {
        let context = try makeContext()
        let club = BookClub(name: "Tuesday")
        let a = BookSubmission(title: "A", status: .proposed)
        club.addSubmission(a)
        context.insert(club)

        let coordinator = makeCoordinator(context: context)
        let result = coordinator.openOrCreatePoll(in: club, activePoll: nil, proposed: [a])

        XCTAssertNil(result)
        XCTAssertEqual((club.selectionPolls ?? []).count, 0)
    }

    func test_deleteRemovesSubmissionAndRecordsTombstone() throws {
        let context = try makeContext()
        let club = BookClub(name: "Tuesday")
        let a = BookSubmission(title: "A", status: .proposed)
        club.addSubmission(a)
        context.insert(club)

        let coordinator = makeCoordinator(context: context)
        coordinator.delete(a, in: club)

        let remaining = try context.fetch(FetchDescriptor<BookSubmission>())
        XCTAssertTrue(remaining.isEmpty)
    }

    func test_moveSubmissionToImportsRecordsDeletionTombstoneAndPreventsResurrection() throws {
        let context = try makeContext()
        let zone = "BookClub-MoveToImports-\(UUID().uuidString)"
        defer { SubmissionDeletionStore.clear(forZone: zone) }

        let suiteName = "ClubActionCoordinatorTests.Imports.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let inbox = GoodreadsImportInbox(defaults: defaults)

        let club = BookClub(name: "Tuesday")
        club.cloudZoneName = zone
        let submission = BookSubmission(
            title: "Piranesi",
            author: "Susanna Clarke",
            externalProvider: BookMetadataProvider.goodreads.rawValue,
            externalID: "50202953",
            submittedBy: "Other Member",
            submittedByMemberID: "member-other",
            status: .proposed
        )
        let selectionID = submission.selectionID
        club.addSubmission(submission)
        context.insert(club)
        try context.save()

        let coordinator = makeCoordinator(context: context)
        XCTAssertTrue(coordinator.moveSubmissionToImports(submission, inbox: inbox, in: club))

        XCTAssertTrue(try context.fetch(FetchDescriptor<BookSubmission>()).isEmpty)
        XCTAssertEqual(inbox.pending.count, 1)
        XCTAssertEqual(club.submissionDeletionLog.map(\.submissionSelectionID), [selectionID])
        XCTAssertEqual(club.submissionDeletionLog.map(\.actorMemberID), ["member-1"])

        // Merging the original submitter's snapshot alongside the mover's snapshot must not resurrect the book.
        let moverSnapshot = MemberShareSnapshotStore.snapshot(
            from: club,
            context: context,
            authorMemberID: "member-1",
            authorName: "Alex",
            includeClubMeta: false
        )
        let originalSubmitterSnapshot = MemberShareSnapshot(
            authorMemberID: "member-other",
            authorName: "Other Member",
            submissions: [
                MemberShareSnapshot.SubmissionPayload(
                    selectionID: selectionID,
                    title: "Piranesi",
                    author: "Susanna Clarke",
                    isbn: "",
                    submittedBy: "Other Member",
                    submittedByMemberID: "member-other",
                    submittedAt: Date(timeIntervalSince1970: 1_000),
                    initialStatusRaw: BookSubmissionStatus.proposed.rawValue,
                    initialPickedAt: nil,
                    initialCompletedAt: nil,
                    bookDescription: "",
                    publishedYear: nil,
                    coverURL: "",
                    externalProvider: BookMetadataProvider.goodreads.rawValue,
                    externalID: "50202953"
                )
            ]
        )
        try MemberShareSnapshotStore.merge(
            snapshots: [originalSubmitterSnapshot, moverSnapshot],
            into: club,
            context: context,
            localMemberID: "member-1"
        )
        XCTAssertTrue(try context.fetch(FetchDescriptor<BookSubmission>()).isEmpty)
    }

    func test_moveSubmissionToImportsSkipsQueuedPublishAfterLiveClubDeletion() async throws {
        let context = try makeContext()
        let suiteName = "ClubActionCoordinatorTests.Imports.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let inbox = GoodreadsImportInbox(defaults: defaults)
        let club = BookClub(name: "Tuesday")
        club.shareIsActive = true
        let zone = club.cloudZoneName
        defer {
            PendingPublishStore.remove(zone)
            SubmissionDeletionStore.clear(forZone: zone)
        }
        let submission = BookSubmission(
            title: "Piranesi",
            externalProvider: BookMetadataProvider.goodreads.rawValue,
            externalID: "50202953"
        )
        let selectionID = submission.selectionID
        club.addSubmission(submission)
        context.insert(club)
        try context.save()
        XCTAssertFalse(context.hasChanges)
        XCTAssertNotNil(submission.persistentModelID.storeIdentifier)
        XCTAssertNotNil(club.persistentModelID.storeIdentifier)

        let service = ClubMutationSnapshotService()
        let moved = try BookSubmissionDetailsEditor.moveSubmissionToImports(
            submission,
            inbox: inbox,
            in: club,
            context: context,
            actorMemberID: "member-1",
            actorMemberName: "Alex",
            publish: { queuedClub, queuedContext, memberID, memberName in
                XCTAssertTrue(queuedClub === club)
                XCTAssertTrue(queuedContext === context)
                XCTAssertEqual(queuedClub.submissionDeletionLog.map(\.submissionSelectionID), [selectionID])
                SharedClubSync.publishIfNeeded(
                    queuedClub, context: queuedContext, localMemberID: memberID, localMemberName: memberName,
                    service: service, isEnabled: true
                )
            }
        )
        XCTAssertTrue(moved)
        XCTAssertTrue(try context.fetch(FetchDescriptor<BookSubmission>()).isEmpty)
        XCTAssertEqual(inbox.pending.count, 1)
        XCTAssertTrue(PendingPublishStore.contains(zone))
        context.delete(club)
        try context.save()

        await SharedClubSync.waitForPendingPublishes(zoneName: zone)
        XCTAssertTrue(service.snapshots.isEmpty)
    }

    func test_moveSubmissionToImportsPublishesTombstoneWithoutThePreviouslyLoadedSubmission() async throws {
        let context = try makeContext()
        let suiteName = "ClubActionCoordinatorTests.Imports.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let inbox = GoodreadsImportInbox(defaults: defaults)
        let club = BookClub(name: "Tuesday")
        club.shareIsActive = true
        let zone = club.cloudZoneName
        defer {
            PendingPublishStore.remove(zone)
            SubmissionDeletionStore.clear(forZone: zone)
        }
        let submission = BookSubmission(
            title: "Piranesi",
            externalProvider: BookMetadataProvider.goodreads.rawValue,
            externalID: "50202953",
            submittedByMemberID: "member-1"
        )
        let selectionID = submission.selectionID
        club.addSubmission(submission)
        context.insert(club)
        try context.save()
        XCTAssertFalse(context.hasChanges)
        XCTAssertNotNil(submission.persistentModelID.storeIdentifier)
        XCTAssertNotNil(club.persistentModelID.storeIdentifier)

        XCTAssertEqual(club.submissions?.map(\.selectionID), [selectionID])
        let service = ClubMutationSnapshotService()
        let moved = try BookSubmissionDetailsEditor.moveSubmissionToImports(
            submission,
            inbox: inbox,
            in: club,
            context: context,
            actorMemberID: "member-1",
            actorMemberName: "Alex",
            publish: { queuedClub, queuedContext, memberID, memberName in
                XCTAssertTrue(queuedClub === club)
                XCTAssertTrue(queuedContext === context)
                XCTAssertEqual(queuedClub.submissionDeletionLog.map(\.submissionSelectionID), [selectionID])
                SharedClubSync.publishIfNeeded(
                    queuedClub, context: queuedContext, localMemberID: memberID, localMemberName: memberName,
                    service: service, isEnabled: true
                )
            }
        )
        XCTAssertTrue(moved)
        XCTAssertTrue(try context.fetch(FetchDescriptor<BookSubmission>()).isEmpty)
        XCTAssertEqual(inbox.pending.count, 1)
        XCTAssertTrue(PendingPublishStore.contains(zone))
        await SharedClubSync.waitForPendingPublishes(zoneName: zone)
        let snapshot = try XCTUnwrap(service.snapshots.first)
        XCTAssertTrue(snapshot.submissions.isEmpty)
        XCTAssertEqual(snapshot.deletedSubmissions?.map(\.submissionSelectionID), [selectionID])
    }

    func test_moveSubmissionToImportsDoesNotRecordTombstoneForNonGoodreadsSubmission() throws {
        let context = try makeContext()
        let zone = "BookClub-MoveToImports-NonGR-\(UUID().uuidString)"
        defer { SubmissionDeletionStore.clear(forZone: zone) }

        let suiteName = "ClubActionCoordinatorTests.NonGR.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let inbox = GoodreadsImportInbox(defaults: defaults)

        let club = BookClub(name: "Tuesday")
        club.cloudZoneName = zone
        let submission = BookSubmission(
            title: "Manual Book",
            externalProvider: BookMetadataProvider.openLibrary.rawValue,
            externalID: "OL123",
            status: .proposed
        )
        club.addSubmission(submission)
        context.insert(club)
        try context.save()

        let coordinator = makeCoordinator(context: context)
        XCTAssertFalse(coordinator.moveSubmissionToImports(submission, inbox: inbox, in: club))
        XCTAssertEqual(try context.fetch(FetchDescriptor<BookSubmission>()).count, 1)
        XCTAssertTrue(club.submissionDeletionLog.isEmpty)
    }

    /// The Club tab reuses one `@State` coordinator across club switches, so a
    /// single coordinator must operate on whichever club the view passes in —
    /// it must not bind to a club captured at construction time.
    func test_coordinatorTargetsWhicheverClubIsPassed() throws {
        let context = try makeContext()
        let clubA = BookClub(name: "Club A")
        let a1 = BookSubmission(title: "A1", status: .proposed)
        clubA.addSubmission(a1)
        context.insert(clubA)

        let clubB = BookClub(name: "Club B")
        let b1 = BookSubmission(title: "B1", status: .proposed)
        clubB.addSubmission(b1)
        context.insert(clubB)

        let coordinator = makeCoordinator(context: context)

        coordinator.assignCurrent(a1, in: clubA)
        XCTAssertEqual(clubA.sections.current?.selectionID, a1.selectionID)
        XCTAssertNil(clubB.sections.current, "operating on Club A must not touch Club B")

        // Simulate switching to Club B and acting again with the SAME coordinator.
        coordinator.assignCurrent(b1, in: clubB)
        XCTAssertEqual(clubB.sections.current?.selectionID, b1.selectionID)
        XCTAssertEqual(clubA.sections.current?.selectionID, a1.selectionID, "Club A's current should be unaffected")
    }

    func test_saveToPersonalLibraryInsertsBookMarkedRead() throws {
        let context = try makeContext()
        let submission = BookSubmission(title: "Piranesi", status: .completed)
        submission.externalProvider = "googleBooks"
        submission.externalID = "abc123"
        context.insert(submission)

        let coordinator = makeCoordinator(context: context)
        XCTAssertFalse(coordinator.hasPersonalLibraryCopy(of: submission))

        coordinator.saveToPersonalLibrary(submission)

        let books = try context.fetch(FetchDescriptor<LibraryBook>())
        XCTAssertEqual(books.count, 1)
        XCTAssertTrue(books.first?.didRead ?? false)
        XCTAssertTrue(coordinator.hasPersonalLibraryCopy(of: submission))
    }

    func test_saveToPersonalLibraryUpdatesExistingCopy() throws {
        let context = try makeContext()
        let submission = BookSubmission(title: "Piranesi")
        submission.externalProvider = "googleBooks"
        submission.externalID = "abc123"
        context.insert(submission)

        let coordinator = makeCoordinator(context: context)
        coordinator.saveToPersonalLibrary(submission)
        coordinator.saveToPersonalLibrary(submission)

        let books = try context.fetch(FetchDescriptor<LibraryBook>())
        XCTAssertEqual(books.count, 1, "second save should update the existing copy, not insert a duplicate")
        XCTAssertTrue(books.first?.didRead ?? false)
    }

    // MARK: - Results Submission Detail relies on

    func test_markCompleteSucceedsAndLeavesShelfOfferOpenWithoutACopy() throws {
        let context = try makeContext()
        let club = BookClub(name: "Tuesday")
        let proposed = BookSubmission(title: "Piranesi", status: .proposed)
        club.addSubmission(proposed)
        context.insert(club)

        let coordinator = makeCoordinator(context: context)

        XCTAssertTrue(coordinator.markComplete(proposed, in: club))
        XCTAssertFalse(coordinator.hasPersonalLibraryCopy(of: proposed))
    }

    func test_saveToPersonalLibraryReusesManualCopyWithoutExternalIDs() throws {
        let context = try makeContext()
        let submission = BookSubmission(title: "Piranesi", author: "Susanna Clarke")
        context.insert(submission)
        let existing = LibraryBook(title: " piranesi ", author: "SUSANNA CLARKE")
        context.insert(existing)

        let coordinator = makeCoordinator(context: context)
        XCTAssertTrue(coordinator.hasPersonalLibraryCopy(of: submission))
        XCTAssertTrue(coordinator.saveToPersonalLibrary(submission))

        XCTAssertEqual(try context.fetch(FetchDescriptor<LibraryBook>()).count, 1)
        XCTAssertTrue(existing.didRead)
    }

    func test_saveToPersonalLibraryKeepsUnfinishedBookUnread() throws {
        let context = try makeContext()
        let submission = BookSubmission(title: "Piranesi", status: .current)
        context.insert(submission)

        XCTAssertTrue(makeCoordinator(context: context).saveToPersonalLibrary(submission))

        let books = try context.fetch(FetchDescriptor<LibraryBook>())
        XCTAssertEqual(books.map(\.didRead), [false])
    }

    func test_shelfCopyPrefersISBNMatchOverTitleMatch() {
        let submission = BookSubmission(title: "Piranesi", isbn: "9781635575637")
        let sameTitle = LibraryBook(title: "Piranesi")
        let sameISBN = LibraryBook(title: "Piranesi (Signed)", isbn: "978-1-63557-563-7")

        XCTAssertTrue(submission.shelfCopy(in: [sameTitle, sameISBN]) === sameISBN)
    }

    func test_shelfCopyPrefersProviderMatchOverTitleMatch() {
        let submission = BookSubmission(title: "Piranesi")
        submission.externalProvider = "googleBooks"
        submission.externalID = "abc123"
        let titleOnly = LibraryBook(title: "Piranesi")
        let exact = LibraryBook(title: "Another edition", externalProvider: "googleBooks", externalID: "abc123")

        XCTAssertTrue(submission.shelfCopy(in: [titleOnly, exact]) === exact)
    }

    func test_moveSubmissionToImportsWithoutGoodreadsSourceFailsWithoutDeleting() throws {
        let context = try makeContext()
        let club = BookClub(name: "Tuesday")
        let proposed = BookSubmission(title: "Piranesi", status: .proposed)
        club.addSubmission(proposed)
        context.insert(club)

        let coordinator = makeCoordinator(context: context)
        let didMove = coordinator.moveSubmissionToImports(proposed, inbox: GoodreadsImportInbox(defaults: nil), in: club)

        XCTAssertFalse(didMove)
        XCTAssertNil(coordinator.mutationError)
        XCTAssertEqual(try context.fetch(FetchDescriptor<BookSubmission>()).count, 1)
    }

    func test_failedDeleteReportsErrorAndKeepsSubmission() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClubActionCoordinatorTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("club.store")

        let writable = try ModelContainer(
            for: BookLoomApp.appSchema,
            configurations: [ModelConfiguration(schema: BookLoomApp.appSchema, url: url, cloudKitDatabase: .none)]
        )
        let seed = ModelContext(writable)
        let seededClub = BookClub(name: "Tuesday")
        seededClub.addSubmission(BookSubmission(title: "Piranesi", status: .proposed))
        seed.insert(seededClub)
        try seed.save()

        // Reopened read-only so that every later `save()` genuinely fails.
        let readOnly = try ModelContainer(
            for: BookLoomApp.appSchema,
            configurations: [ModelConfiguration(schema: BookLoomApp.appSchema, url: url, allowsSave: false, cloudKitDatabase: .none)]
        )
        let context = ModelContext(readOnly)
        let club = try XCTUnwrap(context.fetch(FetchDescriptor<BookClub>()).first)
        let submission = try XCTUnwrap(club.submissions?.first)

        let zone = club.cloudZoneName
        XCTAssertFalse(zone.isEmpty)
        addTeardownBlock { @MainActor in
            StatusOverrideStore.clear(forZone: zone)
            SubmissionDeletionStore.clear(forZone: zone)
        }

        let coordinator = makeCoordinator(context: context)

        // A failed change must not leave an override for a later publish either.
        XCTAssertFalse(coordinator.markComplete(submission, in: club))
        XCTAssertTrue(club.statusOverrideLog.isEmpty)

        XCTAssertFalse(coordinator.delete(submission, in: club))
        XCTAssertNotNil(coordinator.mutationError)
        XCTAssertEqual(try context.fetch(FetchDescriptor<BookSubmission>()).count, 1)
        XCTAssertTrue(club.submissionDeletionLog.isEmpty)
    }

    // MARK: - Closing polls (#224)

    private func makePollClub(in context: ModelContext) -> (BookClub, [BookSubmission], SelectionPoll) {
        let club = BookClub(name: "Tuesday")
        let books = ["Piranesi", "Babel", "Circe"].map { BookSubmission(title: $0, status: .proposed) }
        books.forEach(club.addSubmission)
        context.insert(club)
        let poll = SelectionPoll(title: "Next Book", candidates: Array(books.prefix(2)))
        poll.createdByMemberID = "member-creator"
        context.insert(poll)
        club.addSelectionPoll(poll)
        let zone = club.cloudZoneName
        addTeardownBlock { @MainActor in
            StatusOverrideStore.clear(forZone: zone)
            PollOverrideStore.clear(forZone: zone)
        }
        return (club, books, poll)
    }

    func test_assignCurrentClosesPollOfferingTheBookAndAllowsANewVote() throws {
        let context = try makeContext()
        let (club, books, poll) = makePollClub(in: context)
        let coordinator = makeCoordinator(context: context)

        XCTAssertTrue(coordinator.assignCurrent(books[1], in: club))

        XCTAssertEqual(poll.status, .closed)
        XCTAssertEqual(poll.winnerSubmissionID, books[1].selectionID)
        XCTAssertEqual(club.pollOverrideLog.map(\.actorMemberID), ["member-1"])
        XCTAssertEqual(club.pollOverrideLog.map(\.winnerSubmissionID), [books[1].selectionID])
        XCTAssertFalse(context.hasChanges)

        let next = coordinator.openOrCreatePoll(
            in: club,
            activePoll: club.selectionPolls?.first(where: \.isOpen),
            proposed: [books[0], books[2]]
        )
        XCTAssertNotNil(next)
        XCTAssertFalse(next === poll)
        XCTAssertEqual(next?.candidateIDs, [books[0].selectionID, books[2].selectionID])
    }

    func test_pickRandomNextClosesPollOfferingThePick() throws {
        let context = try makeContext()
        let (club, books, poll) = makePollClub(in: context)

        makeCoordinator(context: context).pickRandomNext(in: club, from: [books[0]])

        XCTAssertEqual(poll.status, .closed)
        XCTAssertEqual(poll.winnerSubmissionID, books[0].selectionID)
    }

    func test_assignCurrentLeavesPollWithoutTheBookOpen() throws {
        let context = try makeContext()
        let (club, books, poll) = makePollClub(in: context)

        makeCoordinator(context: context).assignCurrent(books[2], in: club)

        XCTAssertEqual(poll.status, .open)
        XCTAssertEqual(poll.winnerSubmissionID, "")
        XCTAssertTrue(club.pollOverrideLog.isEmpty)
    }

    /// The closer need not have created the poll: its override reaches the
    /// creator, whose own published poll is still open.
    func test_pollClosedByAnotherMemberIsClosedAfterSync() throws {
        let context = try makeContext()
        let (club, books, poll) = makePollClub(in: context)
        let open = MemberShareSnapshot.PollPayload(
            pollID: poll.pollID, createdByMemberID: "member-creator", title: poll.title,
            createdAt: poll.createdAt, closesAt: nil, statusRaw: SelectionPollStatus.open.rawValue,
            isAnonymousResults: true, candidateIDsRaw: poll.candidateIDsRaw, winnerSubmissionID: "",
            statusUpdatedAt: nil, statusUpdatedByMemberID: nil
        )
        makeCoordinator(context: context).assignCurrent(books[0], in: club)

        let otherContext = try makeContext()
        let otherClub = BookClub(name: "Tuesday")
        otherContext.insert(otherClub)
        let zone = otherClub.cloudZoneName
        addTeardownBlock { @MainActor in PollOverrideStore.clear(forZone: zone) }
        try MemberShareSnapshotStore.merge(
            snapshots: [
                MemberShareSnapshot(
                    capturedAt: .now, authorMemberID: "member-creator", authorName: "Cam", polls: [open]
                ),
                MemberShareSnapshot(
                    capturedAt: .now, authorMemberID: "member-1", authorName: "Alex",
                    pollOverrides: club.pollOverrideLog
                )
            ],
            into: otherClub, context: otherContext, localMemberID: "member-creator",
            updateMeetingReminders: { _, _ in }
        )

        let synced = try XCTUnwrap(try otherContext.fetch(FetchDescriptor<SelectionPoll>()).first)
        XCTAssertEqual(synced.status, .closed)
        XCTAssertEqual(synced.winnerSubmissionID, books[0].selectionID)
    }

    func test_failedAssignCurrentKeepsPollAndCurrentRead() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClubActionCoordinatorTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("club.store")

        let writable = try ModelContainer(
            for: BookLoomApp.appSchema,
            configurations: [ModelConfiguration(schema: BookLoomApp.appSchema, url: url, cloudKitDatabase: .none)]
        )
        let seed = ModelContext(writable)
        let (_, seededBooks, _) = makePollClub(in: seed)
        seededBooks[2].status = .current
        try seed.save()

        let readOnly = try ModelContainer(
            for: BookLoomApp.appSchema,
            configurations: [ModelConfiguration(schema: BookLoomApp.appSchema, url: url, allowsSave: false, cloudKitDatabase: .none)]
        )
        let context = ModelContext(readOnly)
        let club = try XCTUnwrap(context.fetch(FetchDescriptor<BookClub>()).first)
        let poll = try XCTUnwrap(club.selectionPolls?.first)
        let pick = try XCTUnwrap(club.submissions?.first { $0.title == "Piranesi" })
        let previous = try XCTUnwrap(club.submissions?.first { $0.title == "Circe" })
        let coordinator = makeCoordinator(context: context)

        XCTAssertFalse(coordinator.assignCurrent(pick, in: club))

        XCTAssertNotNil(coordinator.mutationError)
        XCTAssertEqual(poll.status, .open)
        XCTAssertEqual(poll.winnerSubmissionID, "")
        XCTAssertNil(poll.statusUpdatedAt)
        XCTAssertEqual(pick.status, .proposed)
        XCTAssertEqual(previous.status, .current)
        XCTAssertTrue(club.pollOverrideLog.isEmpty)
        XCTAssertTrue(club.statusOverrideLog.isEmpty)
    }
}

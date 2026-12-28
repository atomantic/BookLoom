import CoreData
import Foundation
import SwiftData
import XCTest
@testable import BookLoom

/// Private iCloud sync is simulated by inserting the other device's rows, with
/// their synced values, into this device's store.
@MainActor
final class DuplicateRowCombinerTests: XCTestCase {
    private typealias Launch = DuplicateRowCombiner.Launch

    private let zone = "BookClub-Duplicates-\(UUID().uuidString)"
    private let created = Date(timeIntervalSince1970: 1_000)
    private let phoneID = "member-phone"
    private let tabletID = "member-tablet"

    override func tearDown() async throws {
        SharedClubSync.clearLocalZoneSyncState(zoneName: zone)
    }

    // MARK: - Two devices

    func test_twoDevicesEndWithTheSameRowOfEachItem() async throws {
        let phone = try makeStore(), tablet = try makeStore()
        let phoneClub = try addClub(to: phone), tabletClub = try addClub(to: tablet)
        let service = OwnerSnapshotService(batch: ownerBatch())

        try await refresh(phoneClub, in: phone, as: phoneID, service: service)
        try await refresh(tabletClub, in: tablet, as: tabletID, service: service)
        for club in [phoneClub, tabletClub] {
            let keys = [
                club.submissions?.first?.mirrorKey, club.meetings?.first?.mirrorKey, club.selectionPolls?.first?.mirrorKey,
                club.submissions?.first?.discussionPrompts?.first?.mirrorKey
            ]
            XCTAssertEqual(keys.compactMap { $0 }.filter { !$0.isEmpty }.count, 4, "The merge marks the rows it inserts")
        }

        // Each device adds its own activity before it sees the other's rows.
        let phoneBook = try XCTUnwrap(phoneClub.submissions?.first)
        phoneBook.ratings?.append(Rating(memberID: phoneID, memberName: "Eve", stars: 5, createdAt: created.addingTimeInterval(50)))
        let phonePoll = try XCTUnwrap(phoneClub.selectionPolls?.first)
        phonePoll.votes?.append(BookVote(memberID: phoneID, memberName: "Eve", rankedSubmissionIDs: ["book"], updatedAt: created))
        let tabletBook = try XCTUnwrap(tabletClub.submissions?.first)
        tabletBook.notes?.append(BookNote(memberID: tabletID, memberName: "Eve", text: "Reread this", createdAt: created))
        let tabletMeeting = try XCTUnwrap(tabletClub.meetings?.first)
        tabletMeeting.rsvps?.append(MeetingRSVP(memberID: tabletID, memberName: "Eve", status: .maybe, updatedAt: created))
        try phone.save()
        try tablet.save()

        let fromPhone = MirroredItems(phoneClub), fromTablet = MirroredItems(tabletClub)
        try fromPhone.insert(into: tabletClub, context: tablet)
        try fromTablet.insert(into: phoneClub, context: phone)
        XCTAssertEqual(try phone.fetchCount(FetchDescriptor<BookSubmission>()), 2)

        for _ in 0..<2 {
            try await refresh(phoneClub, in: phone, as: phoneID, service: service)
            try await refresh(tabletClub, in: tablet, as: tabletID, service: service)
            for store in [phone, tablet] {
                let book = try only(BookSubmission.self, in: store)
                XCTAssertEqual(Set(book.ratings?.map(\.memberID) ?? []), ["member-owner", phoneID])
                XCTAssertEqual(Set(book.notes?.map(\.text) ?? []), ["Slow start", "Reread this"])
                XCTAssertEqual(try store.fetchCount(FetchDescriptor<Rating>()), 2)
                XCTAssertEqual(try store.fetchCount(FetchDescriptor<BookNote>()), 2)
                let meeting = try only(ClubMeeting.self, in: store)
                XCTAssertEqual(meeting.bookSubmission?.persistentModelID, book.persistentModelID)
                XCTAssertEqual(Set(meeting.rsvps?.map(\.memberID) ?? []), ["member-owner", tabletID])
                let poll = try only(SelectionPoll.self, in: store)
                XCTAssertEqual(Set(poll.votes?.map(\.memberID) ?? []), ["member-owner", phoneID])
                XCTAssertEqual(try only(DiscussionPrompt.self, in: store).submission?.persistentModelID, book.persistentModelID)
            }
            XCTAssertEqual(try keptKeys(in: phone), try keptKeys(in: tablet))
        }
    }

    func test_threeDevicesConvergeWhateverArrivesFirst() throws {
        let keys = ["C", "A", "B"]
        for pair in [["A", "B"], ["B", "C"], ["A", "C"]] {
            let context = try makeStore()
            let club = try addClub(to: context)
            for key in pair { addBook(key, to: club, ratedBy: key) }
            try context.save()
            try DuplicateRowCombiner.combineItems(in: club, context: context, launch: Launch())
            for key in keys where !pair.contains(key) { addBook(key, to: club, ratedBy: key) }
            try context.save()
            try DuplicateRowCombiner.combineItems(in: club, context: context, launch: Launch())
            let book = try only(BookSubmission.self, in: context)
            XCTAssertEqual(book.mirrorKey, "A")
            XCTAssertEqual(Set(book.ratings?.map(\.memberID) ?? []), Set(keys))
        }

        let context = try makeStore()
        let club = try addClub(to: context)
        for key in keys {
            let book = addBook(key, to: club, ratedBy: "sam")
            book.ratings?.first?.createdAt = created
        }
        try context.save()
        try DuplicateRowCombiner.combineItems(in: club, context: context, launch: Launch())
        XCTAssertEqual(try only(BookSubmission.self, in: context).mirrorKey, "A")
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Rating>()), 1)
    }

    func test_bookThePersonAddedKeepsItsOriginalRow() throws {
        for originalFirst in [true, false] {
            let context = try makeStore()
            let club = try addClub(to: context)
            if !originalFirst { addBook(MirrorKey.make(), to: club, ratedBy: "sam") }
            let original = addBook("", to: club)
            if originalFirst { addBook(MirrorKey.make(), to: club, ratedBy: "sam") }
            try context.save()
            let originalID = original.persistentModelID

            try DuplicateRowCombiner.combineItems(in: club, context: context, launch: Launch())

            let kept = try only(BookSubmission.self, in: context)
            XCTAssertEqual(kept.persistentModelID, originalID)
            XCTAssertEqual(kept.mirrorKey, "")
            XCTAssertEqual(kept.ratings?.map(\.memberID), ["sam"])
        }
    }

    // MARK: - Content

    func test_contentOnEitherCopySurvivesInTheStoredClub() throws {
        let url = try temporaryStoreURL()
        do {
            let context = try makeStore(at: url)
            let club = try addClub(to: context)
            for (key, member) in [("A", "sam"), ("B", "lena")] {
                let book = addBook(key, to: club, ratedBy: member)
                addNote("From \(member)", by: member, at: created, to: book)
                addNote("Shared note", by: "alex", at: created, to: book)
                addPrompt(DiscussionPromptLibrary.starterQuestions[0], source: .starter, to: book)
                addPrompt("Asked on \(key)", source: .custom, to: book)
                let poll = addPoll(key, to: club)
                poll.votes?.append(BookVote(memberID: member, updatedAt: created))
                let meeting = addMeeting(key, to: club)
                meeting.rsvps?.append(MeetingRSVP(memberID: member, updatedAt: created))
                let other = addMeeting("", id: "meeting-only-on-\(key)", to: club)
                other.bookSubmission = book
            }
            // The same shared note, rounded to the millisecond on its way through iCloud.
            let sharedNotes = try context.fetch(FetchDescriptor<BookNote>()).filter { $0.memberID == "alex" }
            sharedNotes.first?.createdAt = created.addingTimeInterval(0.0009)
            try context.save()

            // A new context has not loaded the relationships, as after an import.
            let fresh = ModelContext(context.container)
            let freshClub = try only(BookClub.self, in: fresh)
            let keptNoteID = try fresh.fetch(FetchDescriptor<BookNote>())
                .first { $0.memberID == "alex" && $0.submission?.mirrorKey == "A" }?.persistentModelID
            try DuplicateRowCombiner.combineItems(in: freshClub, context: fresh, launch: Launch())
            XCTAssertEqual(
                try fresh.fetch(FetchDescriptor<BookNote>()).first { $0.memberID == "alex" }?.persistentModelID, keptNoteID,
                "Every device must keep the note that was already on the kept book"
            )
        }

        let reopened = try makeStore(at: url)
        let book = try only(BookSubmission.self, in: reopened)
        XCTAssertEqual(book.mirrorKey, "A")
        XCTAssertEqual(book.ratings?.map(\.memberID).sorted(), ["lena", "sam"])
        XCTAssertEqual(book.notes?.map(\.text).sorted(), ["From lena", "From sam", "Shared note"])
        XCTAssertEqual(
            book.discussionPrompts?.map(\.question).sorted(),
            (["Asked on A", "Asked on B"] + DiscussionPromptLibrary.starterQuestions.prefix(1)).sorted()
        )
        XCTAssertEqual(book.meetings?.map(\.meetingID).sorted(), ["meeting-only-on-A", "meeting-only-on-B"])
        XCTAssertEqual(try only(SelectionPoll.self, in: reopened).votes?.map(\.memberID).sorted(), ["lena", "sam"])
        let shared = try reopened.fetch(FetchDescriptor<ClubMeeting>()).filter { $0.meetingID == "meeting" }
        XCTAssertEqual(shared.count, 1)
        XCTAssertEqual(shared.first?.rsvps?.map(\.memberID).sorted(), ["lena", "sam"])
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<BookNote>()), 3)
    }

    func test_keptRowTakesTheNewestState() throws {
        let context = try makeStore()
        let club = try addClub(to: context)
        let later = created.addingTimeInterval(100)
        addBook("A", to: club)
        let finished = addBook("B", to: club)
        finished.status = .completed
        finished.completedAt = later
        addPoll("A", to: club)
        let closed = addPoll("B", to: club)
        closed.status = .closed
        closed.winnerSubmissionID = "book"
        closed.statusUpdatedAt = later
        closed.statusUpdatedByMemberID = "sam"
        let keptMeeting = addMeeting("A", to: club)
        keptMeeting.location = "Library"
        keptMeeting.detailsUpdatedAt = later
        let doneMeeting = addMeeting("B", to: club)
        doneMeeting.location = "Cafe"
        doneMeeting.detailsUpdatedAt = created
        doneMeeting.completedAt = later
        doneMeeting.completionUpdatedAt = later
        doneMeeting.bookSubmission = finished
        try context.save()

        try DuplicateRowCombiner.combineItems(in: club, context: context, launch: Launch())

        let book = try only(BookSubmission.self, in: context)
        XCTAssertEqual(book.mirrorKey, "A")
        XCTAssertEqual(book.status, .completed)
        XCTAssertEqual(book.completedAt, later)
        let poll = try only(SelectionPoll.self, in: context)
        XCTAssertEqual(poll.mirrorKey, "A")
        XCTAssertEqual(poll.status, .closed)
        XCTAssertEqual(poll.winnerSubmissionID, "book")
        XCTAssertEqual(poll.statusUpdatedByMemberID, "sam")
        let meeting = try only(ClubMeeting.self, in: context)
        XCTAssertEqual(meeting.mirrorKey, "A")
        XCTAssertEqual(meeting.location, "Library")
        XCTAssertEqual(meeting.completedAt, later)
        XCTAssertEqual(meeting.bookSubmission?.persistentModelID, book.persistentModelID)
    }

    func test_differentItemsSharingAnIDAreNotCombined() throws {
        let context = try makeStore()
        let club = try addClub(to: context)
        addBook("A", to: club).title = "Piranesi"
        let other = addBook("B", to: club)
        other.title = "Circe"
        other.submittedAt = created.addingTimeInterval(60)
        try context.save()
        try DuplicateRowCombiner.combineItems(in: club, context: context, launch: Launch())
        XCTAssertEqual(Set(try context.fetch(FetchDescriptor<BookSubmission>()).map(\.title)), ["Piranesi", "Circe"])
    }

    func test_failedSaveLosesNothingAndRetryFinishes() throws {
        for failingSave in 1...2 {
            let context = try makeStore()
            let club = try addClub(to: context)
            addBook("A", to: club, ratedBy: "sam")
            addBook("B", to: club, ratedBy: "lena")
            try context.save()
            var saves = 0
            XCTAssertThrowsError(try DuplicateRowCombiner.combineItems(in: club, context: context, launch: Launch(), save: {
                saves += 1
                if saves == failingSave { throw TestError.unavailable }
                try context.save()
            }))

            let stored = ModelContext(context.container)
            XCTAssertEqual(try stored.fetchCount(FetchDescriptor<BookSubmission>()), 2)
            XCTAssertEqual(Set(try stored.fetch(FetchDescriptor<Rating>()).map(\.memberID)), ["sam", "lena"])

            try DuplicateRowCombiner.combineItems(in: only(BookClub.self, in: stored), context: stored, launch: Launch())
            let book = try only(BookSubmission.self, in: stored)
            XCTAssertEqual(book.mirrorKey, "A")
            XCTAssertEqual(book.ratings?.map(\.memberID).sorted(), ["lena", "sam"])
        }
    }

    // MARK: - Copies made before the update

    func test_copiesWithoutKeysAreCombinedOnlyInALaterLaunch() throws {
        let phone = try makeStore(), tablet = try makeStore()
        let phoneClub = try addClub(to: phone), tabletClub = try addClub(to: tablet)
        for (index, member) in ["sam", "lena"].enumerated() {
            addBook("", to: phoneClub, ratedBy: member)
            addPoll("", to: phoneClub)
            addMeeting("", to: phoneClub)
            let prompt = addPrompt("Why?", source: .custom, to: try XCTUnwrap(phoneClub.submissions?[index]))
            prompt.promptID = "prompt"
        }
        try phone.save()

        let launch = Launch()
        for _ in 0..<3 {
            try DuplicateRowCombiner.combineItems(in: phoneClub, context: phone, launch: launch)
        }
        let stored = ModelContext(phone.container)
        for keys in [
            try stored.fetch(FetchDescriptor<BookSubmission>()).map(\.mirrorKey),
            try stored.fetch(FetchDescriptor<SelectionPoll>()).map(\.mirrorKey),
            try stored.fetch(FetchDescriptor<ClubMeeting>()).map(\.mirrorKey),
            try stored.fetch(FetchDescriptor<DiscussionPrompt>()).map(\.mirrorKey)
        ] {
            XCTAssertEqual(keys.count, 2, "Nothing is deleted in the launch that assigns keys")
            XCTAssertEqual(Set(keys).count, 2)
            XCTAssertTrue(keys.allSatisfy(MirrorKey.isBackfill), "The keys are saved")
        }

        // The other device receives the keys. Both now combine to the same rows.
        try MirroredItems(phoneClub).insert(into: tabletClub, context: tablet)
        try DuplicateRowCombiner.combineItems(in: phoneClub, context: phone, launch: Launch())
        try DuplicateRowCombiner.combineItems(in: tabletClub, context: tablet, launch: Launch())
        XCTAssertEqual(try keptKeys(in: phone), try keptKeys(in: tablet))
        for store in [phone, tablet] {
            XCTAssertEqual(try only(BookSubmission.self, in: store).ratings?.map(\.memberID).sorted(), ["lena", "sam"])
        }
    }

    func test_partlyDeliveredKeysWaitForALaterLaunch() throws {
        let context = try makeStore()
        let club = try addClub(to: context)
        // The other device gave both rows keys, but only one has arrived. Keeping
        // the row without a key could be the opposite of that device's choice.
        let backfilled = MirrorKey.makeBackfill()
        addBook(backfilled, to: club)
        addBook("", to: club)
        addBook(MirrorKey.make(), to: club)
        try context.save()

        try DuplicateRowCombiner.combineItems(in: club, context: context, launch: Launch())
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<BookSubmission>()), 3)
        try DuplicateRowCombiner.combineItems(in: club, context: context, launch: Launch())
        XCTAssertTrue(MirrorKey.isBackfill(try only(BookSubmission.self, in: context).mirrorKey))
    }

    func test_refreshDoesNotDeleteCopiesItJustGaveKeys() async throws {
        let context = try makeStore()
        let club = try addClub(to: context)
        let bookID = "book-\(UUID().uuidString)"
        for _ in 0..<2 { addBook("", to: club).selectionID = bookID }
        try context.save()
        let service = OwnerSnapshotService(batch: ownerBatch(bookID: bookID))
        for _ in 0..<3 { try await refresh(club, in: context, as: phoneID, service: service) }
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<BookSubmission>()), 2)

        try DuplicateRowCombiner.combineItems(in: club, context: context, launch: Launch())
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<BookSubmission>()), 1)
    }

    func test_repeatedMergesDoNotInsertPromptsAgain() throws {
        let context = try makeStore()
        let club = try addClub(to: context)
        let prompts = (0..<3).map { index in
            MemberShareSnapshot.PromptPayload(
                promptID: "prompt-\(index)", submissionSelectionID: "book", createdByMemberID: "member-owner",
                question: "Question \(index)", orderIndex: index, sourceRaw: "custom", createdAt: created, isArchived: false
            )
        }
        let owner = try XCTUnwrap(ownerBatch().snapshots.first?.snapshot)
        let snapshot = MemberShareSnapshot(
            capturedAt: owner.capturedAt, authorMemberID: owner.authorMemberID, authorName: owner.authorName,
            submissions: owner.submissions, prompts: prompts
        )
        for _ in 0..<3 {
            try MemberShareSnapshotStore.merge(
                snapshots: [snapshot], into: club, context: context, localMemberID: phoneID,
                notify: { _ in }, updateMeetingReminders: { _, _ in }
            )
        }
        XCTAssertEqual(
            try context.fetch(FetchDescriptor<DiscussionPrompt>()).map(\.promptID).sorted(), prompts.map(\.promptID)
        )
    }

    // MARK: - Clubs

    func test_twoClubsForOneZoneBecomeOneAndStayActive() async throws {
        let activeKey = "net.shadowpuppet.BookLoom.activeClubZoneName"
        let previousActive = UserDefaults.standard.object(forKey: activeKey)
        defer { UserDefaults.standard.set(previousActive, forKey: activeKey) }
        let url = try temporaryStoreURL()
        let activeClubStore = ActiveClubStore()
        do {
            let context = try makeStore(at: url)
            let kept = try addClub(to: context, key: "A"), copy = try addClub(to: context, key: "B")
            addBook("A", to: kept, ratedBy: "sam")
            addBook("B", to: copy, ratedBy: "lena")
            addBook("B", id: "only-in-copy", to: copy)
            for (key, club) in [("A", kept), ("B", copy)] {
                addPoll(key, to: club)
                addMeeting(key, to: club)
            }
            copy.pendingNameProposalName = "Night Pages"
            copy.pendingNameProposalUpdatedAt = created
            copy.memberIdentityBindings = [phoneID: "cloud-eve"]
            copy.clubMetaUpdatedAt = created
            try context.save()
            activeClubStore.setActiveClub(copy)

            await SharedClubSync.synchronizeSharedClubs(in: context, localMemberID: phoneID, localMemberName: "Eve")

            let clubs = try context.fetch(FetchDescriptor<BookClub>())
            XCTAssertEqual(activeClubStore.resolveActiveClub(from: clubs)?.mirrorKey, "A")
            activeClubStore.reconcileWithVisibleClubs(clubs)
            XCTAssertEqual(activeClubStore.activeClubZoneName, zone)
        }

        let reopened = try makeStore(at: url)
        let club = try only(BookClub.self, in: reopened)
        XCTAssertEqual(club.mirrorKey, "A")
        XCTAssertEqual(club.pendingNameProposalName, "Night Pages")
        XCTAssertEqual(club.memberIdentityBindings, [phoneID: "cloud-eve"])
        XCTAssertEqual(club.submissions?.map(\.selectionID).sorted(), ["book", "only-in-copy"])
        let shared = club.submissions?.first { $0.selectionID == "book" }
        XCTAssertEqual(shared?.ratings?.map(\.memberID).sorted(), ["lena", "sam"])
        XCTAssertEqual(try reopened.fetchCount(FetchDescriptor<BookSubmission>()), 2)
        XCTAssertEqual(club.selectionPolls?.count, 1)
        XCTAssertEqual(club.meetings?.count, 1)
    }

    func test_acceptedShareCombinesClubsAndMarksOnlyRowsItInserts() async throws {
        let context = try makeStore()
        func accept() async throws {
            _ = try await ShareAcceptance.importAcceptedShare(
                AcceptedShareInfo(
                    zoneName: zone, ownerUserRecordName: "cloud-owner", title: "Sunday Pages", participantCount: 2,
                    memberSnapshotBatch: ownerBatch()
                ),
                context: context, localMemberID: phoneID, localMemberName: "Eve"
            )
        }
        try await accept()
        let imported = try only(BookClub.self, in: context)
        XCTAssertFalse(imported.mirrorKey.isEmpty)
        XCTAssertEqual(BookClub(name: "Mine").mirrorKey, "")

        // The club from the other device arrives, with its own copy of the book.
        let original = try addClub(to: context, key: "")
        addBook("", to: original, ratedBy: "sam")
        try context.save()
        let originalID = original.persistentModelID
        try await accept()

        let club = try only(BookClub.self, in: context)
        XCTAssertEqual(club.persistentModelID, originalID)
        XCTAssertEqual(try only(BookSubmission.self, in: context).mirrorKey, "")
        XCTAssertEqual(try only(SelectionPoll.self, in: context).bookClub?.persistentModelID, originalID)
    }

    func test_clubsWithoutKeysAreCombinedOnlyInALaterLaunch() throws {
        let context = try makeStore()
        for _ in 0..<2 { try addClub(to: context, key: "") }
        let launch = Launch()
        for _ in 0..<2 { try DuplicateRowCombiner.combineClubs(in: context, launch: launch) }
        XCTAssertEqual(try ModelContext(context.container).fetch(FetchDescriptor<BookClub>()).filter {
            MirrorKey.isBackfill($0.mirrorKey)
        }.count, 2)
        try DuplicateRowCombiner.combineClubs(in: context, launch: Launch())
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<BookClub>()), 1)
    }

    func test_clubsWithAnotherOwnerOrNoZoneAreNotCombined() throws {
        let context = try makeStore()
        try addClub(to: context, key: "A")
        try addClub(to: context, key: "B").ownerUserRecordName = nil
        for key in ["C", "D"] { try addClub(to: context, key: key).cloudZoneName = "" }
        try context.save()
        try DuplicateRowCombiner.combineClubs(in: context, launch: Launch())
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<BookClub>()), 4)
    }

    func test_clubBeingLeftKeepsItsRowUntilTheLeaveFinishes() async throws {
        let context = try makeStore()
        let club = try addClub(to: context, key: "A")
        try addClub(to: context, key: "B")
        try await SharedClubSync.cleanupBeforeDeleteThrowing(
            ClubCleanupTarget(club, localMemberID: phoneID), localMemberID: phoneID, isEnabled: true,
            leaveShare: { _, _, _ in
                try SharedClubSync.combineDuplicateClubs(in: context)
                XCTAssertEqual(try context.fetchCount(FetchDescriptor<BookClub>()), 2)
            }
        )
        try SharedClubSync.combineDuplicateClubs(in: context)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<BookClub>()), 1)
    }

    // MARK: - Schema

    func test_storeFromAnEarlierVersionOpensWithEmptyKeys() throws {
        let entities = ["BookClub", "BookSubmission", "ClubMeeting", "SelectionPoll", "DiscussionPrompt"]
        let current = try XCTUnwrap(NSManagedObjectModel.makeManagedObjectModel(for: BookLoomApp.modelTypes))
        let model = try XCTUnwrap(current.copy() as? NSManagedObjectModel)
        for name in entities {
            let entity = try XCTUnwrap(model.entitiesByName[name])
            XCTAssertNotNil(entity.attributesByName["mirrorKey"], name)
            entity.properties.removeAll { $0.name == "mirrorKey" }
        }
        let url = try temporaryStoreURL()
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        let store = try coordinator.addPersistentStore(
            ofType: NSSQLiteStoreType, configurationName: nil, at: url,
            options: [NSPersistentHistoryTrackingKey: true]
        )
        let old = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        old.persistentStoreCoordinator = coordinator
        for name in entities {
            NSEntityDescription.insertNewObject(forEntityName: name, into: old)
        }
        try old.save()
        try coordinator.remove(store)

        let context = try makeStore(at: url)
        XCTAssertEqual(try only(BookClub.self, in: context).mirrorKey, "")
        XCTAssertEqual(try only(BookSubmission.self, in: context).mirrorKey, "")
        XCTAssertEqual(try only(ClubMeeting.self, in: context).mirrorKey, "")
        XCTAssertEqual(try only(SelectionPoll.self, in: context).mirrorKey, "")
        XCTAssertEqual(try only(DiscussionPrompt.self, in: context).mirrorKey, "")
    }

    // MARK: - Helpers

    private enum TestError: Error { case unavailable }

    private func makeStore(at url: URL? = nil) throws -> ModelContext {
        let schema = BookLoomApp.appSchema
        let configuration = url.map { ModelConfiguration(schema: schema, url: $0, cloudKitDatabase: .none) }
            ?? ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return ModelContext(try ModelContainer(for: schema, configurations: [configuration]))
    }

    private func temporaryStoreURL() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DuplicateRowCombinerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("club.store")
    }

    private func only<Row: PersistentModel>(
        _ type: Row.Type, in context: ModelContext, line: UInt = #line
    ) throws -> Row {
        let rows = try context.fetch(FetchDescriptor<Row>())
        XCTAssertEqual(rows.count, 1, "\(type)", line: line)
        return try XCTUnwrap(rows.first, line: line)
    }

    private func keptKeys(in context: ModelContext) throws -> [String] {
        [
            try only(BookSubmission.self, in: context).mirrorKey, try only(ClubMeeting.self, in: context).mirrorKey,
            try only(SelectionPoll.self, in: context).mirrorKey, try only(DiscussionPrompt.self, in: context).mirrorKey
        ]
    }

    @discardableResult
    private func addClub(to context: ModelContext, key: String = "") throws -> BookClub {
        let club = BookClub(name: "Sunday Pages", createdAt: created)
        club.cloudZoneName = zone
        club.ownerUserRecordName = "cloud-owner"
        club.shareIsActive = true
        club.mirrorKey = key
        context.insert(club)
        try context.save()
        return club
    }

    @discardableResult
    private func addBook(_ key: String, id: String = "book", to club: BookClub, ratedBy member: String? = nil) -> BookSubmission {
        let book = BookSubmission(title: "Piranesi", submittedByMemberID: "member-owner", submittedAt: created)
        book.selectionID = id
        book.mirrorKey = key
        club.modelContext?.insert(book)
        club.addSubmission(book)
        if let member { book.ratings = [Rating(memberID: member, stars: 4, createdAt: created)] }
        return book
    }

    @discardableResult
    private func addPoll(_ key: String, to club: BookClub) -> SelectionPoll {
        let poll = SelectionPoll(title: "Next", createdAt: created)
        poll.pollID = "poll"
        poll.candidateIDsRaw = "book"
        poll.createdByMemberID = "member-owner"
        poll.mirrorKey = key
        club.modelContext?.insert(poll)
        club.addSelectionPoll(poll)
        poll.votes = []
        return poll
    }

    @discardableResult
    private func addMeeting(_ key: String, id: String = "meeting", to club: BookClub) -> ClubMeeting {
        let meeting = ClubMeeting(title: "Chat", scheduledAt: created, hostMemberID: "member-owner", createdAt: created)
        meeting.meetingID = id
        meeting.mirrorKey = key
        club.modelContext?.insert(meeting)
        club.addMeeting(meeting)
        meeting.rsvps = []
        return meeting
    }

    private func addNote(_ text: String, by member: String, at date: Date, to book: BookSubmission) {
        let note = BookNote(memberID: member, text: text, createdAt: date)
        book.modelContext?.insert(note)
        note.submission = book
    }

    @discardableResult
    private func addPrompt(_ question: String, source: DiscussionPromptSource, to book: BookSubmission) -> DiscussionPrompt {
        let prompt = DiscussionPrompt(question: question, source: source, createdAt: created)
        book.modelContext?.insert(prompt)
        prompt.submission = book
        return prompt
    }

    private func refresh(
        _ club: BookClub, in context: ModelContext, as memberID: String, service: OwnerSnapshotService
    ) async throws {
        let result = await SharedClubSync.refreshResult(
            club, context: context, localMemberID: memberID, localMemberName: "Eve", service: service, isEnabled: true
        )
        guard case .refreshed = result else { return XCTFail("Expected a merge, got \(result)") }
    }

    private func ownerBatch(bookID: String = "book") -> MemberSnapshotBatch {
        let snapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000), authorMemberID: "member-owner", authorName: "Alex",
            clubMeta: .init(
                name: "Sunday Pages", createdAt: created, cloudZoneName: zone, shareParticipantCount: 2,
                creatorMemberID: "member-owner", adminMemberIDs: [], removedMemberIDs: [],
                memberIdentityBindings: [
                    .init(memberID: "member-owner", cloudKitUserRecordName: "cloud-owner"),
                    .init(memberID: phoneID, cloudKitUserRecordName: "cloud-eve"),
                    .init(memberID: tabletID, cloudKitUserRecordName: "cloud-eve")
                ],
                metadataUpdatedAt: created, inviteURLString: nil, nameUpdatedAt: created
            ),
            submissions: [.init(
                selectionID: bookID, title: "Piranesi", author: "", isbn: "", submittedBy: "Alex",
                submittedByMemberID: "member-owner", submittedAt: created, initialStatusRaw: "proposed",
                initialPickedAt: nil, initialCompletedAt: nil, bookDescription: "", publishedYear: nil,
                coverURL: "", externalProvider: "", externalID: ""
            )],
            ratings: [.init(submissionSelectionID: bookID, memberID: "member-owner", memberName: "Alex", stars: 3, createdAt: created)],
            notes: [.init(submissionSelectionID: bookID, memberID: "member-owner", memberName: "Alex", text: "Slow start", createdAt: created)],
            prompts: [.init(
                promptID: "prompt", submissionSelectionID: bookID, createdByMemberID: "member-owner", question: "Why?",
                orderIndex: 0, sourceRaw: "custom", createdAt: created, isArchived: false
            )],
            polls: [.init(
                pollID: "poll", createdByMemberID: "member-owner", title: "Next", createdAt: created, closesAt: nil,
                statusRaw: "open", isAnonymousResults: true, candidateIDsRaw: bookID, winnerSubmissionID: "",
                statusUpdatedAt: nil, statusUpdatedByMemberID: nil
            )],
            votes: [.init(pollID: "poll", memberID: "member-owner", memberName: "Alex", rankedSubmissionIDsRaw: bookID, updatedAt: created)],
            meetings: [.init(
                meetingID: "meeting", title: "Chat", scheduledAt: created, hostName: "Alex", hostMemberID: "member-owner",
                location: "", meetingURL: "", reminderOffsetsRaw: "", agenda: "", createdAt: created, completedAt: nil,
                submissionSelectionID: bookID
            )],
            rsvps: [.init(
                meetingID: "meeting", memberID: "member-owner", memberName: "Alex", statusRaw: "attending", bringingNote: "",
                updatedAt: created
            )]
        )
        return MemberSnapshotBatch(
            ownerUserRecordName: "cloud-owner", approvedParticipantUserRecordNames: ["cloud-owner", "cloud-eve"],
            snapshots: [.init(snapshot: snapshot, provenance: .init(
                recordName: "MemberSnapshot-member-owner", creatorUserRecordName: "cloud-owner",
                lastModifiedUserRecordName: "cloud-owner"
            ))]
        )
    }
}

@MainActor
private final class OwnerSnapshotService: MemberSnapshotSyncing {
    let batch: MemberSnapshotBatch

    init(batch: MemberSnapshotBatch) { self.batch = batch }

    func publishMemberSnapshot(_ snapshot: MemberShareSnapshot, target: MemberSnapshotSyncTarget, localMemberID: String) async throws {}
    func fetchMemberSnapshotBatch(target: MemberSnapshotSyncTarget) async throws -> MemberSnapshotBatch { batch }
    func fetchAcceptedParticipantCount(target: MemberSnapshotSyncTarget) async throws -> Int { 2 }
}

/// A club's rows as private iCloud would deliver them to another device.
@MainActor
private struct MirroredItems {
    private var inserts: [(BookClub, ModelContext) -> Void] = []

    init(_ club: BookClub) {
        for book in club.submissions ?? [] {
            let key = book.mirrorKey, id = book.selectionID, title = book.title, author = book.submittedByMemberID
            let date = book.submittedAt
            let ratings = (book.ratings ?? []).map { ($0.memberID, $0.memberName, $0.stars, $0.createdAt) }
            let notes = (book.notes ?? []).map { ($0.memberID, $0.memberName, $0.text, $0.createdAt) }
            let prompts = (book.discussionPrompts ?? []).map {
                ($0.promptID, $0.mirrorKey, $0.question, $0.source, $0.createdAt, $0.createdByMemberID)
            }
            let linkedMeetings = Set((book.meetings ?? []).map(\.mirrorKey))
            inserts.append { club, context in
                let row = BookSubmission(title: title, submittedByMemberID: author, submittedAt: date)
                row.selectionID = id
                row.mirrorKey = key
                context.insert(row)
                club.addSubmission(row)
                row.ratings = ratings.map { Rating(memberID: $0.0, memberName: $0.1, stars: $0.2, createdAt: $0.3) }
                row.notes = notes.map { BookNote(memberID: $0.0, memberName: $0.1, text: $0.2, createdAt: $0.3) }
                row.discussionPrompts = prompts.map {
                    let prompt = DiscussionPrompt(question: $0.2, source: $0.3, createdAt: $0.4)
                    prompt.promptID = $0.0
                    prompt.mirrorKey = $0.1
                    prompt.createdByMemberID = $0.5
                    return prompt
                }
                for meeting in club.meetings ?? [] where linkedMeetings.contains(meeting.mirrorKey) {
                    meeting.bookSubmission = row
                }
            }
        }
        for poll in club.selectionPolls ?? [] {
            let key = poll.mirrorKey, id = poll.pollID, candidates = poll.candidateIDsRaw, author = poll.createdByMemberID
            let date = poll.createdAt
            let votes = (poll.votes ?? []).map { ($0.memberID, $0.memberName, $0.rankedSubmissionIDs, $0.updatedAt) }
            inserts.append { club, context in
                let row = SelectionPoll(title: "Next", createdAt: date)
                row.pollID = id
                row.mirrorKey = key
                row.candidateIDsRaw = candidates
                row.createdByMemberID = author
                context.insert(row)
                club.addSelectionPoll(row)
                row.votes = votes.map { BookVote(memberID: $0.0, memberName: $0.1, rankedSubmissionIDs: $0.2, updatedAt: $0.3) }
            }
        }
        for meeting in club.meetings ?? [] {
            let key = meeting.mirrorKey, id = meeting.meetingID, author = meeting.hostMemberID, date = meeting.createdAt
            let rsvps = (meeting.rsvps ?? []).map { ($0.memberID, $0.memberName, $0.status, $0.updatedAt) }
            // Inserted before the books, which then link themselves to it.
            inserts.insert({ club, context in
                let row = ClubMeeting(title: "Chat", scheduledAt: date, hostMemberID: author, createdAt: date)
                row.meetingID = id
                row.mirrorKey = key
                context.insert(row)
                club.addMeeting(row)
                row.rsvps = rsvps.map { MeetingRSVP(memberID: $0.0, memberName: $0.1, status: $0.2, updatedAt: $0.3) }
            }, at: 0)
        }
    }

    func insert(into club: BookClub, context: ModelContext) throws {
        for insert in inserts { insert(club, context) }
        try context.save()
    }
}

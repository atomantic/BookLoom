import SwiftData
import XCTest
@testable import BookLoom

/// Creating a meeting, poll or prompt, and keeping it through the next sync.
@MainActor
final class ClubItemCreationTests: XCTestCase {
    private struct SaveFailed: Error {}

    private let zone = "item-creation-\(UUID().uuidString)"
    private var containers: [ModelContainer] = []

    override func tearDown() async throws {
        ZoneOverrideStores.clearAll(forZone: zone)
        containers = []
        try await super.tearDown()
    }

    private func makeDevice() throws -> (ModelContext, BookClub, BookSubmission) {
        let container = try ModelContainer(
            for: BookClub.self, BookSubmission.self, Rating.self, BookNote.self, ClubMeeting.self,
            MeetingRSVP.self, SelectionPoll.self, BookVote.self, DiscussionPrompt.self, LibraryBook.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        )
        containers.append(container)
        let context = ModelContext(container)
        let club = BookClub(name: "Tuesday")
        club.cloudZoneName = zone
        club.memberIdentityBindings = ["maya": "maya", "lena": "lena"]
        context.insert(club)
        let book = BookSubmission(title: "Piranesi", submittedByMemberID: "maya")
        context.insert(book)
        club.addSubmission(book)
        try context.save()
        return (context, club, book)
    }

    private func snapshot(_ club: BookClub, _ context: ModelContext, author: String) -> MemberShareSnapshot {
        MemberShareSnapshotStore.snapshot(
            from: club, context: context, authorMemberID: author, authorName: author, includeClubMeta: false
        )
    }

    private func counts(_ context: ModelContext) throws -> [Int] {
        [
            try context.fetchCount(FetchDescriptor<ClubMeeting>()),
            try context.fetchCount(FetchDescriptor<SelectionPoll>()),
            try context.fetchCount(FetchDescriptor<DiscussionPrompt>()),
            try context.fetchCount(FetchDescriptor<MeetingRSVP>()),
        ]
    }

    func test_createdItemsArePublishedAndSurviveASync() throws {
        let (context, club, book) = try makeDevice()
        var published: [MemberShareSnapshot] = []
        let publish: ClubItemCreation.Publish = { club, context, memberID, _ in
            published.append(self.snapshot(club, context, author: memberID))
        }

        let meeting = try ClubItemCreation.scheduleMeeting(
            MeetingFormDraft(), currentSubmission: nil, in: club, context: context,
            actorMemberID: "maya", actorMemberName: "Maya", publish: publish, scheduleReminders: { _, _ in }
        )
        let poll = try ClubItemCreation.startPoll(
            candidates: [book], in: club, context: context,
            actorMemberID: "maya", actorMemberName: "Maya", publish: publish
        )
        try ClubItemCreation.addPrompt(
            "Who is the Other?", to: book, context: context,
            actorMemberID: "maya", actorMemberName: "Maya", publish: publish
        )

        XCTAssertEqual(published.count, 3)
        let record = try XCTUnwrap(published.last)
        XCTAssertEqual(record.meetings.map(\.meetingID), [meeting.meetingID])
        XCTAssertEqual(record.polls.map(\.pollID), [poll.pollID])
        XCTAssertEqual(record.prompts.map(\.question), ["Who is the Other?"])

        let (otherContext, otherClub, _) = try makeDevice()
        try MemberShareSnapshotStore.merge(
            snapshots: [record, snapshot(otherClub, otherContext, author: "lena")],
            localSnapshot: snapshot(club, context, author: "maya"), into: club,
            context: context, localMemberID: "maya",
            notify: { _ in }, updateMeetingReminders: { _, _ in }
        )
        XCTAssertEqual(try counts(context), [1, 1, 1, 1])
    }

    func test_newMeetingHasTheCreatorAttendingTheBookAndATypedOrDefaultHost() throws {
        let (context, club, book) = try makeDevice()
        var draft = MeetingFormDraft()

        for (typed, expected) in [("  ", "Maya"), (" Lena ", "Lena")] {
            draft.hostName.value = typed
            let meeting = try ClubItemCreation.scheduleMeeting(
                draft, currentSubmission: book, in: club, context: context,
                actorMemberID: "maya", actorMemberName: "Maya",
                publish: { _, _, _, _ in }, scheduleReminders: { _, _ in }
            )

            XCTAssertEqual(meeting.hostName, expected)
            XCTAssertEqual(meeting.hostMemberID, "maya")
            XCTAssertEqual(meeting.bookSubmission?.selectionID, book.selectionID)
            XCTAssertEqual(meeting.rsvps?.map(\.memberID), ["maya"])
            XCTAssertEqual(meeting.rsvps?.map(\.status), [.attending])
        }
        XCTAssertEqual(book.discussionPrompts?.count, DiscussionPromptLibrary.starterQuestions.count)
    }

    func test_remindersAreScheduledOnceAfterTheSave() throws {
        let (context, club, _) = try makeDevice()
        var events: [String] = []

        try ClubItemCreation.scheduleMeeting(
            MeetingFormDraft(), currentSubmission: nil, in: club, context: context,
            actorMemberID: "maya", actorMemberName: "Maya",
            save: {
                try context.save()
                events.append("save")
            },
            publish: { _, _, _, _ in },
            scheduleReminders: { _, zoneName in events.append("remind \(zoneName)") }
        )

        XCTAssertEqual(events, ["save", "remind \(zone)"])
    }

    /// Each kind gets its own club, then retries as a member would.
    private func assertFailedSaveLeavesNothing(
        _ create: (ModelContext, BookClub, BookSubmission, (() throws -> Void)?, ClubItemCreation.Publish) throws -> Void,
        line: UInt = #line
    ) throws {
        let (context, club, book) = try makeDevice()

        XCTAssertThrowsError(try create(context, club, book, { throw SaveFailed() }, { _, _, _, _ in
            XCTFail("Published a failed save", line: line)
        }), line: line)

        XCTAssertEqual(try counts(context), [0, 0, 0, 0], line: line)
        XCTAssertEqual(club.meetings?.count ?? 0, 0, line: line)
        XCTAssertEqual(club.selectionPolls?.count ?? 0, 0, line: line)
        let record = snapshot(club, context, author: "maya")
        XCTAssertTrue(record.meetings.isEmpty, line: line)
        XCTAssertTrue(record.polls.isEmpty, line: line)
        XCTAssertTrue(record.prompts.isEmpty, line: line)

        try create(context, club, book, nil, { _, _, _, _ in })
        XCTAssertFalse(context.hasChanges, line: line)
    }

    func test_aFailedMeetingSaveLeavesNothingPublishedOrScheduled() throws {
        var reminders = 0
        try assertFailedSaveLeavesNothing { context, club, book, save, publish in
            try ClubItemCreation.scheduleMeeting(
                MeetingFormDraft(), currentSubmission: book, in: club, context: context,
                actorMemberID: "maya", actorMemberName: "Maya", save: save, publish: publish,
                scheduleReminders: { _, _ in reminders += 1 }
            )
        }
        XCTAssertEqual(reminders, 1, "only the retry schedules")
    }

    func test_aFailedPollSaveLeavesNothingPublished() throws {
        try assertFailedSaveLeavesNothing { context, club, book, save, publish in
            try ClubItemCreation.startPoll(
                candidates: [book], in: club, context: context,
                actorMemberID: "maya", actorMemberName: "Maya", save: save, publish: publish
            )
        }
    }

    func test_aFailedPromptSaveLeavesNothingPublished() throws {
        try assertFailedSaveLeavesNothing { context, club, book, save, publish in
            try ClubItemCreation.addPrompt(
                "Who is the Other?", to: book, context: context,
                actorMemberID: "maya", actorMemberName: "Maya", save: save, publish: publish
            )
        }
    }
}

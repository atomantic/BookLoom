import Combine
import SwiftData
import XCTest
@testable import BookLoom

@MainActor
final class ClubModelAttachmentTests: XCTestCase {
    private func makeContext() throws -> ModelContext {
        let container = try ModelContainer(
            for: BookClub.self, BookSubmission.self, Rating.self, BookNote.self, ClubMeeting.self,
            MeetingRSVP.self, SelectionPoll.self, BookVote.self, DiscussionPrompt.self, LibraryBook.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        return ModelContext(container)
    }

    func testExternalDeletionRefusesChildAndOverrideWrites() throws {
        let context = try makeContext()
        let club = BookClub(name: "Tuesday")
        club.cloudZoneName = "attachment-tests-\(UUID())"
        let zone = club.cloudZoneName
        defer {
            SubmissionDetailsOverrideStore.clear(forZone: zone)
            PollOverrideStore.clear(forZone: zone)
            MeetingOverrideStore.clear(forZone: zone)
        }

        let submission = BookSubmission(title: "Piranesi")
        let poll = SelectionPoll(title: "Next book", candidates: [submission])
        let meeting = ClubMeeting(title: "Discussion")
        context.insert(club)
        club.addSubmission(submission)
        club.addSelectionPoll(poll)
        club.addMeeting(meeting)
        try context.save()

        XCTAssertTrue(submission.isAttachedToContext)
        XCTAssertTrue(poll.isAttachedToContext)
        XCTAssertTrue(meeting.isAttachedToContext)

        var removalObservedOnSave = false
        let observer = NotificationCenter.default.publisher(for: ModelContext.didSave, object: context)
            .sink { _ in
                removalObservedOnSave = !submission.isAttachedToContext
                    && !poll.isAttachedToContext && !meeting.isAttachedToContext
            }

        context.delete(submission)
        context.delete(poll)
        context.delete(meeting)
        XCTAssertFalse(submission.isAttachedToContext)
        XCTAssertFalse(poll.isAttachedToContext)
        XCTAssertFalse(meeting.isAttachedToContext)
        try context.save()

        XCTAssertTrue(removalObservedOnSave)
        withExtendedLifetime(observer) {}
        XCTAssertNil(submission.modelContext)
        XCTAssertNil(poll.modelContext)
        XCTAssertNil(meeting.modelContext)

        var removalCount = 0
        let onRemoval = { removalCount += 1 }
        let memberID = "reader"
        let memberName = "Reader"
        if submission.requireAttachment(onRemoval: onRemoval) {
            let note = BookNote(memberID: memberID, memberName: memberName, text: "A note")
            note.submission = submission
            context.insert(note)
            BookSubmissionDetailsEditor.recordDetailsOverride(submission, in: club, actorMemberID: memberID)
            XCTFail("The submission accepted writes after deletion")
        }
        if poll.requireAttachment(onRemoval: onRemoval) {
            poll.replaceVote(memberID: memberID, memberName: memberName, rankedSubmissionIDs: ["candidate"])
            SelectionPollCoordinator.recordPollOverride(poll, in: club, actorMemberID: memberID)
            XCTFail("The poll accepted writes after deletion")
        }
        if meeting.requireAttachment(onRemoval: onRemoval) {
            meeting.upsertRSVP(memberID: memberID, memberName: memberName, status: .attending)
            ClubMeetingEditor.recordCompletionOverride(meeting, in: club, actorMemberID: memberID)
            XCTFail("The meeting accepted writes after deletion")
        }

        XCTAssertEqual(removalCount, 3)
        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<BookNote>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<BookVote>()), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<MeetingRSVP>()), 0)
        XCTAssertTrue(SubmissionDetailsOverrideStore.entries(forZone: zone).isEmpty)
        XCTAssertTrue(PollOverrideStore.entries(forZone: zone).isEmpty)
        XCTAssertTrue(MeetingOverrideStore.entries(forZone: zone).isEmpty)
    }

    func testDiscussionSessionKeepsQuestionsAfterPromptDeletion() throws {
        let context = try makeContext()
        let submission = BookSubmission(title: "Piranesi")
        context.insert(submission)
        DiscussionPromptLibrary.ensureStarterPrompts(for: submission, context: context)
        try context.save()
        let session = DiscussionSession(submission: submission)
        let prompt = try XCTUnwrap(submission.activeDiscussionPrompts.first)
        let question = prompt.question

        context.delete(prompt)
        try context.save()

        XCTAssertNil(prompt.modelContext)
        XCTAssertEqual(session.title, "Piranesi")
        XCTAssertEqual(session.questions.first, question)
    }
}

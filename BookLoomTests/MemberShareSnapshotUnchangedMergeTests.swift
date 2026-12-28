import Foundation
import SwiftData
import XCTest
@testable import BookLoom

/// A merge that brings nothing new must not mark rows as changed: every marked row
/// redraws views and is uploaded again.
@MainActor
final class MemberShareSnapshotUnchangedMergeTests: XCTestCase {
    private let localMemberID = "member-eve"
    private let remoteMemberID = "member-alex"
    private let createdAt = Date(timeIntervalSince1970: 8_000)
    private let editedAt = Date(timeIntervalSince1970: 9_000)

    func test_mergingSameSnapshotsAgainChangesNothing() throws {
        let (context, club) = try makeClub()
        let remote = snapshot()
        try merge(remote, into: club, context: context)

        var saves = 0
        try merge(remote, into: club, context: context, save: { saves += 1 })

        XCTAssertEqual(changedModels(in: context), [])
        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(saves, 1, "An injected save is still called")
        XCTAssertEqual(club.name, "Proposed Name")
        XCTAssertEqual(try books(in: context).map(\.title), ["Edited Title", "Second", "Third"])
        XCTAssertEqual(try books(in: context).map(\.status), [.proposed, .current, .completed])
    }

    func test_changingOneRatingMarksOnlyThatRating() throws {
        let (context, club) = try makeClub()
        try merge(snapshot(), into: club, context: context)

        try merge(snapshot(stars: 2), into: club, context: context, save: {})

        let rating = try XCTUnwrap(context.fetch(FetchDescriptor<Rating>()).first)
        XCTAssertEqual(rating.stars, 2)
        XCTAssertEqual(changedModels(in: context), [rating.persistentModelID])
    }

    func test_mergeWithRealChangesSaves() throws {
        let (context, club) = try makeClub()
        try merge(snapshot(), into: club, context: context)

        try merge(snapshot(stars: 2), into: club, context: context)

        XCTAssertFalse(context.hasChanges)
        let stored = ModelContext(context.container)
        XCTAssertEqual(try stored.fetch(FetchDescriptor<Rating>()).map(\.stars), [2])
    }

    // MARK: - Fixtures

    private func changedModels(in context: ModelContext) -> [PersistentIdentifier] {
        (context.changedModelsArray + context.insertedModelsArray + context.deletedModelsArray)
            .map(\.persistentModelID)
    }

    private func books(in context: ModelContext) throws -> [BookSubmission] {
        try context.fetch(FetchDescriptor<BookSubmission>(sortBy: [SortDescriptor(\.selectionID)]))
    }

    private func makeClub() throws -> (ModelContext, BookClub) {
        let schema = BookLoomApp.appSchema
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        )
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let club = BookClub(name: "Sunday Pages")
        club.cloudZoneName = "BookClub-UnchangedMerge-\(UUID().uuidString)"
        club.ownerUserRecordName = "cloud-alex"
        club.shareIsActive = true
        club.memberIdentityBindings = [localMemberID: "cloud-eve", remoteMemberID: "cloud-alex"]
        context.insert(club)
        try context.save()
        return (context, club)
    }

    private func merge(
        _ remote: MemberShareSnapshot, into club: BookClub, context: ModelContext, save: (() throws -> Void)? = nil
    ) throws {
        try MemberShareSnapshotStore.merge(
            snapshots: [remote],
            localSnapshot: MemberShareSnapshotStore.snapshot(
                from: club, context: context, authorMemberID: localMemberID, authorName: "Eve", includeClubMeta: false
            ),
            into: club, context: context, localMemberID: localMemberID, save: save,
            notify: { _ in }, updateMeetingReminders: { _, _ in }
        )
    }

    /// Covers each place where a later step replaces an earlier value: an edited book,
    /// two competing picks, a pending admin rename, and poll and meeting overrides.
    private func snapshot(stars: Int = 4) -> MemberShareSnapshot {
        let books = [("sel-1", "First"), ("sel-2", "Second"), ("sel-3", "Third")]
        return MemberShareSnapshot(
            capturedAt: editedAt, authorMemberID: remoteMemberID, authorName: "Alex",
            clubMeta: .init(
                name: "Sunday Pages", createdAt: createdAt, cloudZoneName: "zone", shareParticipantCount: 2,
                creatorMemberID: remoteMemberID, adminMemberIDs: [], removedMemberIDs: [], inviteURLString: nil,
                nameUpdatedAt: createdAt
            ),
            nameProposal: .init(
                name: "Proposed Name", updatedAt: editedAt, proposerMemberID: remoteMemberID,
                baseNameUpdatedAt: createdAt
            ),
            submissions: books.map { id, title in
                .init(
                    selectionID: id, title: title, author: "Author", isbn: "", submittedBy: "Alex",
                    submittedByMemberID: remoteMemberID, submittedAt: createdAt,
                    initialStatusRaw: BookSubmissionStatus.proposed.rawValue, initialPickedAt: nil,
                    initialCompletedAt: nil, bookDescription: "", publishedYear: 2001, coverURL: "",
                    externalProvider: "", externalID: ""
                )
            },
            statusOverrides: [
                .init(submissionSelectionID: "sel-1", statusRaw: "current", pickedAt: createdAt,
                      completedAt: nil, occurredAt: createdAt),
                .init(submissionSelectionID: "sel-2", statusRaw: "current", pickedAt: editedAt,
                      completedAt: nil, occurredAt: editedAt),
                .init(submissionSelectionID: "sel-3", statusRaw: "completed", pickedAt: nil,
                      completedAt: editedAt, occurredAt: editedAt)
            ],
            detailsOverrides: [
                .init(
                    submissionSelectionID: "sel-1", title: "Edited Title", author: "Edited Author", isbn: "1",
                    bookDescription: "Edited", publishedYear: nil, coverURL: "", externalProvider: "",
                    externalID: "", updatedAt: editedAt, actorMemberID: remoteMemberID
                )
            ],
            ratings: [
                .init(submissionSelectionID: "sel-1", memberID: remoteMemberID, memberName: "Alex",
                      stars: stars, createdAt: createdAt)
            ],
            notes: [
                .init(submissionSelectionID: "sel-1", memberID: remoteMemberID, memberName: "Alex",
                      text: "Note", createdAt: createdAt)
            ],
            prompts: [
                .init(
                    promptID: "prompt-1", submissionSelectionID: "sel-1", createdByMemberID: remoteMemberID,
                    question: "Why?", orderIndex: 1, sourceRaw: DiscussionPromptSource.custom.rawValue,
                    createdAt: createdAt, isArchived: false
                )
            ],
            polls: [
                .init(
                    pollID: "poll-1", createdByMemberID: remoteMemberID, title: "Vote", createdAt: createdAt,
                    closesAt: nil, statusRaw: SelectionPollStatus.open.rawValue, isAnonymousResults: true,
                    candidateIDsRaw: "sel-1,sel-2", winnerSubmissionID: ""
                )
            ],
            pollOverrides: [
                .init(pollID: "poll-1", statusRaw: SelectionPollStatus.closed.rawValue,
                      winnerSubmissionID: "sel-2", updatedAt: editedAt, actorMemberID: remoteMemberID)
            ],
            votes: [
                .init(pollID: "poll-1", memberID: remoteMemberID, memberName: "Alex",
                      rankedSubmissionIDsRaw: "sel-2", updatedAt: createdAt)
            ],
            meetings: [
                .init(
                    meetingID: "meeting-1", title: "Meet", scheduledAt: createdAt, hostName: "Alex",
                    hostMemberID: remoteMemberID, location: "Cafe", meetingURL: "",
                    reminderOffsetsRaw: "1440,60", agenda: "", createdAt: createdAt, completedAt: nil,
                    submissionSelectionID: "sel-1"
                )
            ],
            meetingOverrides: [
                .init(
                    meetingID: "meeting-1", title: "Moved", scheduledAt: editedAt, hostName: "Alex",
                    location: "Library", meetingURL: "", reminderOffsetsRaw: "60", agenda: "Plan",
                    completedAt: editedAt, updatedAt: editedAt, actorMemberID: remoteMemberID
                )
            ],
            rsvps: [
                .init(meetingID: "meeting-1", memberID: remoteMemberID, memberName: "Alex",
                      statusRaw: MeetingRSVPStatus.maybe.rawValue, bringingNote: "Tea", updatedAt: createdAt)
            ]
        )
    }
}

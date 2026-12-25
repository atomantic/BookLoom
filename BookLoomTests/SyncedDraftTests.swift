import XCTest
@testable import BookLoom

final class SyncedDraftTests: XCTestCase {
    func test_untouchedDraftFollowsLateAndInPlaceUpdates() {
        var name = SyncedDraft("")
        name.load("Old Name")
        name.load("New Name")
        XCTAssertEqual(name.value, "New Name")
    }

    func test_editedDraftSurvivesStoredUpdates() {
        var name = SyncedDraft("")
        name.load("Old Name")
        name.value = "My Rename"
        name.load("Remote Name")
        name.load("Another Remote Name")
        XCTAssertEqual(name.value, "My Rename")
    }

    func test_draftFollowsUpdatesAgainAfterSaving() {
        var note = SyncedDraft("")
        note.value = " cake "
        note.reset("cake")
        XCTAssertEqual(note.value, "cake")
        note.load("pie")
        XCTAssertEqual(note.value, "pie")
    }

    func test_ballotSyncedAfterFirstLoadFillsPickersAndTracksChangesAndRemoval() {
        let books = [BookSubmission(title: "A"), BookSubmission(title: "B")]
        let ids = books.map(\.selectionID)
        let poll = SelectionPoll(title: "Vote", candidates: books)
        var draft = SyncedDraft(PollBallot())
        func sync() {
            draft.load(PollBallot(poll: poll, memberID: "me", memberName: "Alex", candidates: books))
        }

        sync()
        XCTAssertEqual(draft.value, PollBallot())

        let vote = poll.replaceVote(memberID: "me", memberName: "Alex", rankedSubmissionIDs: ids)
        sync()
        XCTAssertEqual(draft.value.rankedIDs, [ids[0], ids[1], ""])

        vote.rankedSubmissionIDs = [ids[1]]
        sync()
        XCTAssertEqual(draft.value.rankedIDs, [ids[1], "", ""])

        poll.votes = []
        sync()
        XCTAssertEqual(draft.value, PollBallot())
    }

    func test_ballotSkipsBooksThePickersCannotShow() {
        let removed = BookSubmission(title: "Removed")
        let unsynced = BookSubmission(title: "Unsynced")
        let kept = BookSubmission(title: "Kept")
        let poll = SelectionPoll(title: "Vote", candidates: [removed, unsynced, kept])
        poll.replaceVote(
            memberID: "me",
            memberName: "Alex",
            rankedSubmissionIDs: [removed, unsynced, kept].map(\.selectionID)
        )
        poll.candidateIDs = [unsynced, kept].map(\.selectionID)

        let ballot = PollBallot(poll: poll, memberID: "me", memberName: "Alex", candidates: [removed, kept])

        XCTAssertEqual(ballot.rankedIDs, [kept.selectionID, "", ""])
    }
}

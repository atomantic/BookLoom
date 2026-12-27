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

    func test_submissionDetailsLoadFromModelAndFollowSyncWhenUntouched() {
        let submission = BookSubmission(title: "Dune", author: "Frank Herbert", isbn: "9780441172719")
        var draft = SyncedDraft(SubmissionDetailsDraft())
        draft.load(
            SubmissionDetailsDraft(submission: submission),
            preservingEditsIn: SubmissionDetailsDraft.editableFields
        )

        XCTAssertEqual(draft.value.title, "Dune")
        XCTAssertEqual(draft.value.author, "Frank Herbert")
        XCTAssertEqual(draft.value.isbn, "9780441172719")

        submission.title = "Dune Messiah"
        submission.isbn = "9780593098233"
        draft.load(
            SubmissionDetailsDraft(submission: submission),
            preservingEditsIn: SubmissionDetailsDraft.editableFields
        )

        XCTAssertEqual(draft.value.title, "Dune Messiah")
        XCTAssertEqual(draft.value.isbn, "9780593098233")
    }

    func test_submissionDetailsKeepLocalEditsAcrossExternalChanges() {
        let submission = BookSubmission(title: "Dune", author: "Frank Herbert", isbn: "9780441172719")
        var draft = SyncedDraft(SubmissionDetailsDraft(submission: submission))
        draft.value.title = ""
        draft.value.author = "Local author"
        draft.value.isbn = "Local ISBN"

        XCTAssertEqual(submission.title, "Dune")
        XCTAssertEqual(submission.author, "Frank Herbert")
        XCTAssertEqual(submission.isbn, "9780441172719")

        submission.title = "Dune Messiah"
        submission.author = "Synced author"
        submission.isbn = "9780593098233"
        draft.load(
            SubmissionDetailsDraft(submission: submission),
            preservingEditsIn: SubmissionDetailsDraft.editableFields
        )

        XCTAssertEqual(draft.value.title, "")
        XCTAssertEqual(draft.value.author, "Local author")
        XCTAssertEqual(draft.value.isbn, "Local ISBN")
    }

    func test_submissionDetailsMergeTitleEditWithSyncedAuthorAndISBN() {
        let submission = BookSubmission(title: "Dune")
        var draft = SyncedDraft(SubmissionDetailsDraft(submission: submission))
        draft.value.title = " Dune Messiah "

        submission.author = "Frank Herbert"
        submission.isbn = "9780593098233"
        draft.load(
            SubmissionDetailsDraft(submission: submission),
            preservingEditsIn: SubmissionDetailsDraft.editableFields
        )

        XCTAssertTrue(draft.value.hasValidTitle)
        draft.value.apply(to: submission)

        XCTAssertEqual(submission.title, "Dune Messiah")
        XCTAssertEqual(submission.author, "Frank Herbert")
        XCTAssertEqual(submission.isbn, "9780593098233")
    }

    func test_submissionDetailsResetToSavedValuesAndResumeSyncing() {
        let submission = BookSubmission(title: "Dune")
        var draft = SyncedDraft(SubmissionDetailsDraft(submission: submission))
        draft.value.title = " Dune Messiah "
        draft.value.author = " Frank Herbert "
        draft.value.isbn = " 9780593098233 "

        submission.title = "Dune Messiah"
        submission.author = "Frank Herbert"
        submission.isbn = "9780593098233"
        draft.reset(SubmissionDetailsDraft(submission: submission))

        XCTAssertEqual(draft.value.title, "Dune Messiah")
        XCTAssertEqual(draft.value.author, "Frank Herbert")
        XCTAssertEqual(draft.value.isbn, "9780593098233")

        submission.title = "Children of Dune"
        draft.load(
            SubmissionDetailsDraft(submission: submission),
            preservingEditsIn: SubmissionDetailsDraft.editableFields
        )

        XCTAssertEqual(draft.value.title, "Children of Dune")
    }

    func test_ballotSyncedAfterFirstLoadFillsPickersAndTracksChangesAndRemoval() {
        let books = [BookSubmission(title: "A"), BookSubmission(title: "B")]
        let ids = books.map(\.selectionID)
        let poll = SelectionPoll(title: "Vote", candidates: books)
        var draft = SyncedDraft(PollBallot())
        func sync() {
            draft.load(PollBallot(poll: poll, memberID: "me", memberName: "Alex"))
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

    func test_ballotKeepsCandidateRanksAndSkipsBooksNoLongerOnThePoll() {
        let ids = ["removed", "not-yet-synced", "kept"]
        let poll = SelectionPoll()
        poll.candidateIDs = ids
        poll.replaceVote(memberID: "me", memberName: "Alex", rankedSubmissionIDs: ids)
        poll.candidateIDs = ["not-yet-synced", "kept"]

        let ballot = PollBallot(poll: poll, memberID: "me", memberName: "Alex")

        XCTAssertEqual(ballot.rankedIDs, ["not-yet-synced", "kept", ""])
    }
}

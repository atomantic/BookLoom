import SwiftData
import XCTest
@testable import BookLoom

@MainActor
final class RatingMutationTests: XCTestCase {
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
        identity.memberID = "member-rater"
        identity.name = "Rae"
        return ClubActionCoordinator(context: context, memberIdentity: identity)
    }

    func test_setRatingCreatesUpdatesAndDeletesRating() throws {
        let context = try makeContext()
        let club = BookClub(name: "Tuesday")
        let submission = BookSubmission(title: "Piranesi", submittedByMemberID: "member-rater")
        club.addSubmission(submission)
        context.insert(club)
        XCTAssertEqual(submission.ratings?.count ?? 0, 0)
        try context.save()
        let coordinator = makeCoordinator(context: context)

        XCTAssertTrue(coordinator.setRating(5, for: submission))
        try context.save()
        let created = try XCTUnwrap(submission.ratings?.first)
        XCTAssertEqual(submission.ratings?.count, 1, "Setting the inverse relationship must not duplicate the rating")
        XCTAssertEqual(created.stars, 5)
        XCTAssertEqual(RatingSummary(ratings: submission.ratings ?? []).displayValue, "5.0")

        XCTAssertTrue(coordinator.setRating(3, for: submission))
        try context.save()
        XCTAssertEqual(submission.ratings?.count, 1)
        XCTAssertEqual(submission.ratings?.first?.stars, 3)

        XCTAssertFalse(coordinator.setRating(3, for: submission))
        XCTAssertFalse(context.hasChanges, "Setting the existing value should not schedule a save")

        XCTAssertTrue(coordinator.setRating(0, for: submission))
        try context.save()
        XCTAssertEqual(submission.ratings?.count ?? 0, 0)
        XCTAssertTrue(try context.fetch(FetchDescriptor<Rating>()).isEmpty)
        XCTAssertEqual(RatingSummary(ratings: submission.ratings ?? []).displayValue, "No ratings")
    }

    func test_updatingLegacyRatingNormalizesAuthorAndPublishesNewerTimestamp() throws {
        let context = try makeContext()
        let club = BookClub(name: "Tuesday")
        club.shareIsActive = true
        club.cloudZoneName = "BookClub-LegacyRating-\(UUID().uuidString)"
        let submission = BookSubmission(title: "Piranesi", submittedByMemberID: "member-rater")
        submission.selectionID = "legacy-rating-book"
        club.addSubmission(submission)
        context.insert(club)

        let oldDate = Date(timeIntervalSince1970: 2_000)
        let legacyRating = Rating(memberID: "", memberName: "Rae", stars: 2, createdAt: oldDate)
        legacyRating.submission = submission
        context.insert(legacyRating)
        try context.save()

        let coordinator = makeCoordinator(context: context)
        XCTAssertTrue(coordinator.setRating(5, for: submission))
        XCTAssertEqual(legacyRating.memberID, "member-rater")
        XCTAssertEqual(legacyRating.memberName, "Rae")
        XCTAssertEqual(legacyRating.stars, 5)
        XCTAssertGreaterThan(legacyRating.createdAt, oldDate)
        try context.save()

        let snapshot = MemberShareSnapshotStore.snapshot(
            from: club, context: context, authorMemberID: "member-rater", authorName: "Rae",
            includeClubMeta: false
        )
        XCTAssertEqual(snapshot.ratings.count, 1)
        XCTAssertEqual(snapshot.ratings.first?.memberID, "member-rater")
        XCTAssertEqual(snapshot.ratings.first?.stars, 5)
        XCTAssertEqual(snapshot.ratings.first?.createdAt, legacyRating.createdAt)
    }

    func test_clearingRatingRemovesItFromPeerSnapshotMerge() throws {
        let sourceContext = try makeContext()
        let sourceClub = BookClub(name: "Tuesday")
        sourceClub.cloudZoneName = "BookClub-Rating-\(UUID().uuidString)"
        sourceClub.shareIsActive = true
        let sourceSubmission = BookSubmission(title: "Piranesi", submittedByMemberID: "member-rater")
        sourceSubmission.selectionID = "rating-submission"
        sourceClub.addSubmission(sourceSubmission)
        sourceContext.insert(sourceClub)
        try sourceContext.save()

        let coordinator = makeCoordinator(context: sourceContext)
        XCTAssertTrue(coordinator.setRating(4, for: sourceSubmission))
        try sourceContext.save()
        let ratedSnapshot = MemberShareSnapshotStore.snapshot(
            from: sourceClub,
            context: sourceContext,
            authorMemberID: "member-rater",
            authorName: "Rae",
            includeClubMeta: false,
            capturedAt: Date(timeIntervalSince1970: 2_000)
        )

        let peerContext = try makeContext()
        let peerClub = BookClub(name: "Tuesday")
        peerClub.cloudZoneName = sourceClub.cloudZoneName
        peerClub.shareIsActive = true
        peerContext.insert(peerClub)
        try MemberShareSnapshotStore.merge(
            snapshots: [ratedSnapshot],
            into: peerClub,
            context: peerContext,
            localMemberID: "member-peer",
            now: Date(timeIntervalSince1970: 2_100)
        )
        let peerSubmission = try XCTUnwrap(peerClub.submissions?.first)
        XCTAssertEqual(peerSubmission.ratings?.map(\.stars), [4])

        XCTAssertTrue(coordinator.setRating(0, for: sourceSubmission))
        try sourceContext.save()
        let clearedSnapshot = MemberShareSnapshotStore.snapshot(
            from: sourceClub,
            context: sourceContext,
            authorMemberID: "member-rater",
            authorName: "Rae",
            includeClubMeta: false,
            capturedAt: Date(timeIntervalSince1970: 2_200)
        )
        XCTAssertTrue(clearedSnapshot.ratings.isEmpty)

        try MemberShareSnapshotStore.merge(
            snapshots: [clearedSnapshot],
            into: peerClub,
            context: peerContext,
            localMemberID: "member-peer",
            now: Date(timeIntervalSince1970: 2_300)
        )
        XCTAssertTrue(peerSubmission.ratings?.isEmpty == true)
        XCTAssertEqual(RatingSummary(ratings: peerSubmission.ratings ?? []).displayValue, "No ratings")
    }

    func test_invalidRatingNeverCreatesZeroStarRow() throws {
        let context = try makeContext()
        let club = BookClub(name: "Tuesday")
        let submission = BookSubmission(title: "Piranesi")
        club.addSubmission(submission)
        context.insert(club)
        try context.save()
        let coordinator = makeCoordinator(context: context)

        XCTAssertFalse(coordinator.setRating(0, for: submission))
        XCTAssertFalse(coordinator.setRating(6, for: submission))

        XCTAssertFalse(context.hasChanges, "Clearing a nonexistent rating should leave persistence untouched")
        XCTAssertEqual(submission.ratings?.count ?? 0, 0)
        XCTAssertTrue(try context.fetch(FetchDescriptor<Rating>()).isEmpty)
    }
}

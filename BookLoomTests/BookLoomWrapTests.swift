import CloudKit
import SwiftData
import XCTest
@testable import BookLoom

@MainActor
final class BookLoomWrapTests: XCTestCase {
    private let utc = TimeZone(secondsFromGMT: 0)!
    private let january = Date(timeIntervalSince1970: 1_767_225_600) // 2026-01-01 UTC

    private func chapters(for club: BookClub) throws -> [WrapChapter] {
        let history = BookLoomWrap.history(for: club, asOf: january.addingTimeInterval(1), timeZone: utc)
        return WrapChapter.chapters(for: try XCTUnwrap(history.first))
    }

    func testEmptyYearHasNoChapters() throws {
        XCTAssertEqual(try chapters(for: BookClub(name: "New club")), [])
    }

    func testRatingOrPollAloneAddsOnlyGathering() throws {
        let ratings = BookClub(name: "Ratings")
        let olderBook = BookSubmission(submittedAt: january.addingTimeInterval(-1))
        olderBook.ratings = [Rating(stars: 5, createdAt: january)]
        ratings.addSubmission(olderBook)
        XCTAssertEqual(try chapters(for: ratings), [.cover, .gathering, .summary])

        let polls = BookClub(name: "Polls")
        polls.addSelectionPoll(SelectionPoll(createdAt: january))
        XCTAssertEqual(try chapters(for: polls), [.cover, .gathering, .summary])
    }

    func testReadingYearAddsChaptersInOrderAsActivityArrives() throws {
        let club = BookClub(name: "Readers")
        let book = BookSubmission(title: "Winter", submittedAt: january, status: .completed)
        book.completedAt = january
        club.addSubmission(book)
        XCTAssertEqual(try chapters(for: club), [.cover, .additions, .reading, .summary])

        club.addMeeting(ClubMeeting(scheduledAt: january))
        XCTAssertEqual(try chapters(for: club), [.cover, .additions, .reading, .gathering, .summary])

        book.ratings = [Rating(stars: 5, createdAt: january)]
        XCTAssertEqual(try chapters(for: club), [.cover, .additions, .reading, .gathering, .favorite, .summary])
    }

    func testAccessibleReadingLabelsUseMonthNamesAndSingularCounts() throws {
        let club = BookClub(name: "Winter")
        let book = BookSubmission(submittedAt: january, status: .completed)
        book.completedAt = january
        club.addSubmission(book)
        let wrap = try XCTUnwrap(BookLoomWrap.history(for: club, asOf: january, timeZone: utc).first)
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_US")
        XCTAssertEqual(wrap.readingLabel(for: 0, calendar: calendar), "January, 1 book read")
        XCTAssertEqual(wrap.readingLabel(for: 1, calendar: calendar), "February, 0 books read")
    }

    func testDifferentYearsForSubmissionCompletionAndMeeting() throws {
        let club = BookClub(name: "Winter club")
        let december = january.addingTimeInterval(-1)
        let later = january.addingTimeInterval(500)
        let book = BookSubmission(title: "Winter", submittedAt: december, status: .completed)
        book.completedAt = january
        club.addSubmission(book)
        club.addSubmission(BookSubmission(submittedAt: january, status: .skipped))
        club.addSubmission(BookSubmission(submittedAt: january, status: .completed)) // Undated
        let future = BookSubmission(submittedAt: later, status: .completed)
        future.completedAt = later
        club.addSubmission(future)
        let meeting = ClubMeeting(scheduledAt: december)
        meeting.completedAt = january
        club.addMeeting(meeting)
        club.addMeeting(ClubMeeting(scheduledAt: january))
        club.addMeeting(ClubMeeting(scheduledAt: later))
        club.addSelectionPoll(SelectionPoll(createdAt: january))
        let history = BookLoomWrap.history(for: club, asOf: january.addingTimeInterval(1), timeZone: utc)
        XCTAssertEqual(history.map(\.year), [2026, 2025])
        XCTAssertEqual(history.map(\.added), [2, 1])
        XCTAssertEqual(history.map(\.read), [1, 0])
        XCTAssertEqual(history.map(\.meetings), [1, 1])
        XCTAssertEqual(history.map(\.polls), [1, 0])
        XCTAssertEqual(history.first?.monthlyReads.first, 1)

        let west = try XCTUnwrap(TimeZone(secondsFromGMT: -8 * 3600))
        let local = BookLoomWrap.history(for: club, asOf: january.addingTimeInterval(1), timeZone: west)
        XCTAssertEqual(local.map(\.year), [2025])
        XCTAssertEqual(local.first?.monthlyReads.last, 1)
    }

    func testRatingTieBreaksPrivacyAndEmptyClub() throws {
        let club = BookClub(name: "Weekend")
        let now = january.addingTimeInterval(1)
        let empty = try XCTUnwrap(BookLoomWrap.history(for: club, asOf: now, timeZone: utc).first)
        XCTAssertFalse(empty.hasActivity)
        for (title, votes) in [("Zeta", 2), ("Alpha", 1), ("Beta", 2)] {
            let book = BookSubmission(title: title, submittedBy: "Private", submittedAt: january, status: .completed)
            book.completedAt = january
            book.ratings = (0..<votes).map { _ in Rating(memberName: "Private", stars: 4, createdAt: january) }
                + [Rating(stars: 99, createdAt: january), Rating(stars: 1, createdAt: january.addingTimeInterval(-1))]
            book.notes = [BookNote(text: "Private note")]
            club.addSubmission(book)
        }
        club.addMeeting(ClubMeeting(scheduledAt: january, hostName: "Private", location: "Private address"))
        let wrap = try XCTUnwrap(BookLoomWrap.history(for: club, asOf: now, timeZone: utc).first)
        XCTAssertEqual(wrap.favorite?.title, "Beta")
        XCTAssertEqual(wrap.favorite?.average, 4)
        XCTAssertEqual(wrap.ratings, 5)
        XCTAssertTrue(wrap.shareText.contains("3 books read"))
        XCTAssertTrue(wrap.shareText.contains("1 meeting · 5 ratings"))
        XCTAssertFalse(wrap.shareText.contains("Private"))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(wrap), as: UTF8.self).contains("Private"))
    }

    func testSendRetryAndReceiveOwnerEdition() async throws {
        let container = try ModelContainer(for: BookClub.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let owner = BookClub(name: "Book lovers")
        context.insert(owner)
        let book = BookSubmission(title: "Arrival", submittedByMemberID: "owner", submittedAt: january)
        owner.addSubmission(book)
        context.insert(book)
        try context.save()
        let wrap = try XCTUnwrap(BookLoomWrap.history(for: owner, asOf: january, timeZone: utc).first)
        let service = WrapService()
        func send(_ club: BookClub) async throws -> SharedClubSync.WrapDelivery {
            try await SharedClubSync.sendWrap(wrap, to: club, context: context, localMemberID: "owner",
                                              localMemberName: "Owner", service: service, isEnabled: true)
        }
        let localOnly = try await send(owner)
        XCTAssertEqual(localOnly, .unavailable)
        owner.shareIsActive = true
        service.offline = true
        let queued = try await send(owner)
        XCTAssertEqual(queued, .queued)
        let original = try XCTUnwrap(owner.publishedWrap)
        service.offline = false
        let result = try await send(owner)
        XCTAssertEqual(result, .published)
        let sent = try XCTUnwrap(service.sent)
        let encoded = try JSONEncoder().encode(sent)
        let snapshot = try JSONDecoder().decode(MemberShareSnapshot.self, from: encoded)
        XCTAssertEqual(snapshot.clubMeta?.publishedWrapData, owner.publishedWrapData)
        let member = BookClub(name: "Book lovers")
        member.ownerUserRecordName = "owner-record"
        member.shareIsActive = true
        member.cloudZoneName = owner.cloudZoneName
        context.insert(member)
        try context.save()
        let denied = try await send(member)
        XCTAssertEqual(denied, .unavailable)
        XCTAssertNil(member.publishedWrap)
        var alerts: [BookLoomNotificationEvent] = []
        func merge() throws {
            try MemberShareSnapshotStore.merge(
                snapshots: [snapshot], into: member, context: context, localMemberID: "reader",
                notify: { alerts += $0 }
            )
        }
        member.lastSharedSnapshotAt = january
        try merge()
        XCTAssertEqual(member.publishedWrap, original)
        try merge()
        XCTAssertEqual(alerts.filter { $0.kind == .wrap }.count, 1)
        alerts = []
        member.publishedWrapData = nil
        member.lastSharedSnapshotAt = nil
        try merge()
        XCTAssertTrue(alerts.isEmpty, "First import must stay quiet")
        XCTAssertEqual(member.publishedWrap?.wrap, wrap)
        let outgoing = MemberShareSnapshotStore.snapshot(from: member, context: context,
            authorMemberID: "reader", authorName: "Reader", includeClubMeta: false)
        XCTAssertNil(outgoing.clubMeta)
    }
}

@MainActor
private final class WrapService: MemberSnapshotSyncing {
    var offline = false
    var sent: MemberShareSnapshot?

    func publishMemberSnapshot(_ snapshot: MemberShareSnapshot, target: MemberSnapshotSyncTarget, localMemberID: String) async throws {
        if offline { throw CKError(.networkUnavailable) }
        sent = snapshot
    }

    func fetchMemberSnapshotBatch(target: MemberSnapshotSyncTarget) async throws -> MemberSnapshotBatch {
        throw CKError(.unknownItem)
    }

    func fetchAcceptedParticipantCount(target: MemberSnapshotSyncTarget) async throws -> Int { 2 }
}

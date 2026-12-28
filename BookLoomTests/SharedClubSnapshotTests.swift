import CloudKit
import Foundation
import SwiftData
import UserNotifications
import XCTest
@testable import BookLoom

@MainActor
final class SharedClubSnapshotTests: XCTestCase {
    private var savedOverrides: [String: Any] = [:]

    override func setUp() async throws {
        try await super.setUp()
        let defaults = UserDefaults.standard
        savedOverrides = overrideValues(in: defaults)
        for key in savedOverrides.keys {
            defaults.removeObject(forKey: key)
        }
    }

    override func tearDown() async throws {
        let defaults = UserDefaults.standard
        for key in overrideValues(in: defaults).keys {
            defaults.removeObject(forKey: key)
        }
        for (key, value) in savedOverrides {
            defaults.set(value, forKey: key)
        }
        try await super.tearDown()
    }

    private func overrideValues(in defaults: UserDefaults) -> [String: Any] {
        let prefixes = ZoneOverrideStores.allPrefixes
        return defaults.dictionaryRepresentation().filter { key, _ in
            prefixes.contains(where: key.hasPrefix)
        }
    }

    // MARK: - Snapshot fetch and revocation by record creator

    func test_fetchIgnoresMalformedSnapshotsFromNonParticipants() async throws {
        let creators = [
            "owner": "cloud-owner",
            "sam": "cloud-sam",
            "mine": CKCurrentUserDefaultName,
            "removed": "cloud-removed"
        ]
        let query = StubSnapshotQuery(
            first: MemberSnapshotQueryPage(records: [record("removed"), record("owner")], hasMore: true),
            next: MemberSnapshotQueryPage(records: [record("sam"), record("mine")], hasMore: false)
        )

        let snapshots = try await CloudKitSharingService.fetchProvenancedMemberSnapshots(
            zoneID: .default,
            query: query,
            ownerUserRecordName: "cloud-owner",
            currentUserRecordName: "cloud-me",
            approvedParticipantUserRecordNames: ["cloud-sam", "cloud-me"],
            creatorUserRecordName: { creators[$0.recordID.recordName] },
            decode: { record in
                let name = record.recordID.recordName
                if name == "removed" { throw SharingError.malformedMemberSnapshot(name) }
                return MemberShareSnapshot(authorMemberID: name, authorName: "Reader")
            }
        )

        XCTAssertEqual(snapshots.map(\.provenance.recordName), ["owner", "sam", "mine"])
    }

    func test_fetchFailsClosedOnMalformedSnapshotFromActiveOrUnknownCreator() async {
        // The last case is a record whose creator metadata is missing.
        for creator in ["cloud-owner", "cloud-sam", CKCurrentUserDefaultName, nil] {
            do {
                _ = try await CloudKitSharingService.fetchProvenancedMemberSnapshots(
                    zoneID: .default,
                    query: StubSnapshotQuery(
                        first: MemberSnapshotQueryPage(records: [record("bad")], hasMore: false)
                    ),
                    ownerUserRecordName: "cloud-owner",
                    currentUserRecordName: "cloud-me",
                    approvedParticipantUserRecordNames: ["cloud-sam", "cloud-me"],
                    creatorUserRecordName: { _ in creator },
                    decode: { throw SharingError.malformedMemberSnapshot($0.recordID.recordName) }
                )
                XCTFail("Expected a malformed snapshot to abort the fetch for \(creator ?? "no creator")")
            } catch {
                guard case SharingError.malformedMemberSnapshot("bad") = error else {
                    return XCTFail("Unexpected error: \(error)")
                }
            }
        }
    }

    func test_revocationSelectsEveryRecordCreatedByRemovedUserAcrossPages() async throws {
        let creators = [
            "bound": "cloud-sam",
            "extra": "cloud-sam",
            "owner": CKCurrentUserDefaultName,
            "other": "cloud-alex"
        ]
        let query = StubSnapshotQuery(
            first: MemberSnapshotQueryPage(records: [record("bound"), record("owner")], hasMore: true),
            next: MemberSnapshotQueryPage(records: [record("other"), record("extra")], hasMore: false)
        )

        let recordIDs = try await CloudKitSharingService.memberSnapshotRecordIDs(
            createdBy: "cloud-sam",
            currentUserRecordName: "cloud-owner",
            zoneID: .default,
            query: query,
            creatorUserRecordName: { creators[$0.recordID.recordName] }
        )
        XCTAssertEqual(recordIDs.map(\.recordName), ["bound", "extra"])

        let ownerRecordIDs = try await CloudKitSharingService.memberSnapshotRecordIDs(
            createdBy: CKCurrentUserDefaultName,
            currentUserRecordName: "cloud-owner",
            zoneID: .default,
            query: query,
            creatorUserRecordName: { creators[$0.recordID.recordName] }
        )
        XCTAssertEqual(ownerRecordIDs, [], "The owner's records are never swept")
    }

    func test_revocationQueryPropagatesFailuresButAcceptsConfirmedRemoval() async throws {
        let firstPage = MemberSnapshotQueryPage(records: [record("extra")], hasMore: true)
        let failingQueries = [
            StubSnapshotQuery(first: firstPage, firstError: CKError(.networkUnavailable)),
            StubSnapshotQuery(first: firstPage, nextError: CKError(.networkUnavailable)),
            StubSnapshotQuery(
                first: MemberSnapshotQueryPage(
                    records: [.failure(CKError(.serviceUnavailable))],
                    hasMore: false
                )
            )
        ]
        for query in failingQueries {
            do {
                _ = try await CloudKitSharingService.memberSnapshotRecordIDs(
                    createdBy: "cloud-sam",
                    currentUserRecordName: "cloud-owner",
                    zoneID: .default,
                    query: query,
                    creatorUserRecordName: { _ in "cloud-sam" }
                )
                XCTFail("Expected an incomplete query to throw")
            } catch {
                XCTAssertTrue(error is CKError)
            }
        }

        let removedZone = try await CloudKitSharingService.memberSnapshotRecordIDs(
            createdBy: "cloud-sam",
            currentUserRecordName: "cloud-owner",
            zoneID: .default,
            query: StubSnapshotQuery(first: firstPage, firstError: CKError(.zoneNotFound))
        )
        XCTAssertEqual(removedZone, [])
    }

    private func record(_ name: String) -> Result<CKRecord, Error> {
        .success(CKRecord(
            recordType: CloudKitSharingService.memberSnapshotRecordType,
            recordID: CKRecord.ID(recordName: name)
        ))
    }

    func test_perAuthorSnapshotCapturesOnlyOwnContributions() throws {
        let context = try makeContext()
        let owner = BookClub(name: "Sunday Pages", createdAt: Date(timeIntervalSince1970: 1_000))
        owner.cloudZoneName = "BookClub-Test"
        owner.shareIsActive = true
        owner.shareParticipantCount = 3
        context.insert(owner)

        let alexSubmission = BookSubmission(
            title: "Piranesi",
            author: "Susanna Clarke",
            isbn: "9781635575637",
            bookDescription: "A labyrinthine novel.",
            publishedYear: 2020,
            coverURL: "https://example.com/piranesi.jpg",
            externalProvider: "Open Library",
            externalID: "OL20893680W",
            submittedBy: "Alex",
            submittedByMemberID: "member-alex",
            submittedAt: Date(timeIntervalSince1970: 1_100),
            status: .current
        )
        alexSubmission.selectionID = "selection-piranesi"
        owner.addSubmission(alexSubmission)
        context.insert(alexSubmission)

        let samSubmission = BookSubmission(
            title: "Annihilation",
            author: "Jeff VanderMeer",
            submittedBy: "Sam",
            submittedByMemberID: "member-sam",
            submittedAt: Date(timeIntervalSince1970: 1_200),
            status: .proposed
        )
        samSubmission.selectionID = "selection-annihilation"
        owner.addSubmission(samSubmission)
        context.insert(samSubmission)

        // Sam rates Alex's book and writes a note.
        let samRating = Rating(memberID: "member-sam", memberName: "Sam", stars: 5)
        samRating.submission = alexSubmission
        context.insert(samRating)
        alexSubmission.ratings = [samRating]

        let alexNote = BookNote(memberID: "member-alex", memberName: "Alex", text: "Great pick.")
        alexNote.submission = alexSubmission
        context.insert(alexNote)
        alexSubmission.notes = [alexNote]

        try context.save()

        let alexSlice = MemberShareSnapshotStore.snapshot(
            from: owner,
            context: context,
            authorMemberID: "member-alex",
            authorName: "Alex",
            includeClubMeta: true,
            capturedAt: Date(timeIntervalSince1970: 3_000)
        )

        XCTAssertEqual(alexSlice.submissions.map(\.selectionID), ["selection-piranesi"])
        XCTAssertEqual(alexSlice.ratings.count, 0, "Alex did not rate, so no ratings in his slice")
        XCTAssertEqual(alexSlice.notes.first?.submissionSelectionID, "selection-piranesi")
        XCTAssertNotNil(alexSlice.clubMeta, "Owner publishes canonical club meta")

        let samSlice = MemberShareSnapshotStore.snapshot(
            from: owner,
            context: context,
            authorMemberID: "member-sam",
            authorName: "Sam",
            includeClubMeta: false,
            capturedAt: Date(timeIntervalSince1970: 3_000)
        )
        XCTAssertEqual(samSlice.submissions.map(\.selectionID), ["selection-annihilation"])
        XCTAssertEqual(samSlice.ratings.first?.submissionSelectionID, "selection-piranesi")
        XCTAssertEqual(samSlice.ratings.first?.stars, 5)
        XCTAssertNil(samSlice.clubMeta, "Non-owner participants don't carry canonical club meta")
    }

    func test_mergeOfTwoMemberSnapshotsBuildsUnifiedClub() throws {
        let context = try makeContext()
        let joined = BookClub(name: "Sunday Pages")
        joined.cloudZoneName = "BookClub-Test"
        joined.ownerUserRecordName = "owner-record"
        joined.shareIsActive = true
        context.insert(joined)
        try context.save()

        let alexSubmission = MemberShareSnapshot.SubmissionPayload(
            selectionID: "sel-piranesi",
            title: "Piranesi",
            author: "Susanna Clarke",
            isbn: "9781635575637",
            submittedBy: "Alex",
            submittedByMemberID: "member-alex",
            submittedAt: Date(timeIntervalSince1970: 1_100),
            initialStatusRaw: BookSubmissionStatus.current.rawValue,
            initialPickedAt: Date(timeIntervalSince1970: 1_500),
            initialCompletedAt: nil,
            bookDescription: "Labyrinthine novel.",
            publishedYear: 2020,
            coverURL: "https://example.com/piranesi.jpg",
            externalProvider: "Open Library",
            externalID: "OL1"
        )
        let samSubmission = MemberShareSnapshot.SubmissionPayload(
            selectionID: "sel-annihilation",
            title: "Annihilation",
            author: "Jeff VanderMeer",
            isbn: "",
            submittedBy: "Sam",
            submittedByMemberID: "member-sam",
            submittedAt: Date(timeIntervalSince1970: 1_200),
            initialStatusRaw: BookSubmissionStatus.proposed.rawValue,
            initialPickedAt: nil,
            initialCompletedAt: nil,
            bookDescription: "",
            publishedYear: 2014,
            coverURL: "",
            externalProvider: "",
            externalID: ""
        )

        let ownerSlice = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            clubMeta: MemberShareSnapshot.ClubMeta(
                name: "Sunday Pages",
                createdAt: Date(timeIntervalSince1970: 1_000),
                cloudZoneName: "BookClub-Test",
                shareParticipantCount: 2,
                creatorMemberID: nil,
                adminMemberIDs: nil,
                removedMemberIDs: nil,
                inviteURLString: nil,
                nameUpdatedAt: nil
            ),
            submissions: [alexSubmission],
            ratings: [],
            notes: [
                MemberShareSnapshot.NotePayload(
                    submissionSelectionID: "sel-piranesi",
                    memberID: "member-alex",
                    memberName: "Alex",
                    text: "Set up for great discussion.",
                    createdAt: Date(timeIntervalSince1970: 1_700)
                )
            ]
        )

        let samSlice = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_500),
            authorMemberID: "member-sam",
            authorName: "Sam",
            submissions: [samSubmission],
            ratings: [
                MemberShareSnapshot.RatingPayload(
                    submissionSelectionID: "sel-piranesi",
                    memberID: "member-sam",
                    memberName: "Sam",
                    stars: 5,
                    createdAt: Date(timeIntervalSince1970: 1_800)
                )
            ]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [ownerSlice, samSlice],
            into: joined,
            context: context,
            localMemberID: "member-eve" // a neutral local user
        )

        let allSubmissions = (try context.fetch(FetchDescriptor<BookSubmission>()))
            .filter { $0.bookClub?.persistentModelID == joined.persistentModelID }
            .sorted(by: { $0.submittedAt < $1.submittedAt })

        XCTAssertEqual(allSubmissions.map(\.selectionID).sorted(), ["sel-annihilation", "sel-piranesi"])
        let piranesi = allSubmissions.first { $0.selectionID == "sel-piranesi" }!
        XCTAssertEqual(piranesi.status, .current)
        XCTAssertEqual(piranesi.ratings?.count, 1)
        XCTAssertEqual(piranesi.ratings?.first?.stars, 5)
        XCTAssertEqual(piranesi.notes?.first?.text, "Set up for great discussion.")

        let annihilation = allSubmissions.first { $0.selectionID == "sel-annihilation" }!
        XCTAssertEqual(annihilation.status, .proposed)
    }

    func test_mergeKeepsNewestSupportedRatingWhenSnapshotsContainSameMemberRating() throws {
        let context = try makeContext()
        let club = BookClub(name: "Sunday Pages")
        club.cloudZoneName = "BookClub-Test"
        club.shareIsActive = true
        context.insert(club)

        let submission = MemberShareSnapshot.SubmissionPayload(
            selectionID: "sel-piranesi",
            title: "Piranesi",
            author: "Susanna Clarke",
            isbn: "",
            submittedBy: "Alex",
            submittedByMemberID: "member-alex",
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
        let olderRating = MemberShareSnapshot.RatingPayload(
            submissionSelectionID: "sel-piranesi",
            memberID: "member-sam",
            memberName: "Sam",
            stars: 2,
            createdAt: Date(timeIntervalSince1970: 2_000)
        )
        let newerRating = MemberShareSnapshot.RatingPayload(
            submissionSelectionID: "sel-piranesi",
            memberID: "member-sam",
            memberName: "Sam",
            stars: 5,
            createdAt: Date(timeIntervalSince1970: 3_000)
        )
        let unsupportedRating = MemberShareSnapshot.RatingPayload(
            submissionSelectionID: "sel-piranesi",
            memberID: "member-sam",
            memberName: "Sam",
            stars: 6,
            createdAt: Date(timeIntervalSince1970: 3_500)
        )
        let newerSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 4_000),
            authorMemberID: "member-sam",
            authorName: "Sam",
            submissions: [submission],
            ratings: [newerRating, unsupportedRating]
        )
        let olderSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-sam",
            authorName: "Sam",
            submissions: [submission],
            ratings: [olderRating]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [newerSnapshot, olderSnapshot],
            into: club,
            context: context,
            localMemberID: "member-eve"
        )

        let persisted = try context.fetch(FetchDescriptor<Rating>())
        XCTAssertEqual(persisted.count, 1)
        XCTAssertEqual(persisted.first?.stars, 5)
        XCTAssertEqual(persisted.first?.createdAt, newerRating.createdAt)
    }

    func test_equalTimestampContributionsConvergeAcrossSnapshotOrder() throws {
        let tiedAt = Date(timeIntervalSince1970: 7_000)
        let owner = MemberShareSnapshot(
            authorMemberID: "member-alex", authorName: "Alex",
            submissions: [ownerSubmissionPayload(selectionID: "book")],
            polls: [.init(
                pollID: "poll", createdByMemberID: "member-alex", title: "Next",
                createdAt: tiedAt, closesAt: nil, statusRaw: SelectionPollStatus.open.rawValue,
                isAnonymousResults: false, candidateIDsRaw: "book", winnerSubmissionID: ""
            )],
            meetings: [emptyMeetingPayload(meetingID: "meeting")]
        )
        let lower = MemberShareSnapshot(
            authorMemberID: "member-sam", authorName: "Sam",
            ratings: [.init(submissionSelectionID: "book", memberID: "member-sam", memberName: "Sam", stars: 3, createdAt: tiedAt)],
            votes: [.init(pollID: "poll", memberID: "member-sam", memberName: "Sam", rankedSubmissionIDsRaw: "book-a", updatedAt: tiedAt)],
            rsvps: [.init(meetingID: "meeting", memberID: "member-sam", memberName: "Sam", statusRaw: "attending", bringingNote: "Apples", updatedAt: tiedAt)]
        )
        let higher = MemberShareSnapshot(
            authorMemberID: "member-sam", authorName: "Sam",
            ratings: [.init(submissionSelectionID: "book", memberID: "member-sam", memberName: "Sam", stars: 5, createdAt: tiedAt)],
            votes: [.init(pollID: "poll", memberID: "member-sam", memberName: "Sam", rankedSubmissionIDsRaw: "book-b", updatedAt: tiedAt)],
            rsvps: [.init(meetingID: "meeting", memberID: "member-sam", memberName: "Sam", statusRaw: "attending", bringingNote: "Zucchini", updatedAt: tiedAt)]
        )

        func merge(_ snapshots: [MemberShareSnapshot], zone: String) throws -> (Int, String, String) {
            let context = try makeContext()
            let club = try makeJoinedClub(zone: zone, in: context)
            try MemberShareSnapshotStore.merge(
                snapshots: snapshots, into: club, context: context, localMemberID: "member-eve",
                notify: { _ in }, updateMeetingReminders: { _, _ in }
            )
            let rating = try XCTUnwrap(context.fetch(FetchDescriptor<Rating>()).first)
            let vote = try XCTUnwrap(context.fetch(FetchDescriptor<BookVote>()).first)
            let rsvp = try XCTUnwrap(context.fetch(FetchDescriptor<MeetingRSVP>()).first)
            return (rating.stars, vote.rankedSubmissionIDsRaw, rsvp.bringingNote)
        }

        let forward = try merge([owner, lower, higher], zone: "BookClub-TiedForward")
        let reversed = try merge([owner, higher, lower], zone: "BookClub-TiedReverse")
        XCTAssertEqual(forward.0, 5)
        XCTAssertEqual(forward.1, "book-b")
        XCTAssertEqual(forward.2, "Zucchini")
        XCTAssertEqual(reversed.0, forward.0)
        XCTAssertEqual(reversed.1, forward.1)
        XCTAssertEqual(reversed.2, forward.2)
    }

    func test_statusOverridesFromAnotherMemberWinByOccurredAt() throws {
        let context = try makeContext()
        let joined = BookClub(name: "Sunday Pages")
        joined.cloudZoneName = "BookClub-Test"
        joined.ownerUserRecordName = "owner-record"
        joined.shareIsActive = true
        context.insert(joined)
        try context.save()

        let basePayload = MemberShareSnapshot.SubmissionPayload(
            selectionID: "sel-x",
            title: "Book X",
            author: "X",
            isbn: "",
            submittedBy: "Alex",
            submittedByMemberID: "member-alex",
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

        let alex = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            clubMeta: MemberShareSnapshot.ClubMeta(
                name: "Sunday Pages",
                createdAt: Date(timeIntervalSince1970: 1_000),
                cloudZoneName: "BookClub-Test",
                shareParticipantCount: 2,
                creatorMemberID: nil,
                adminMemberIDs: nil,
                removedMemberIDs: nil,
                inviteURLString: nil,
                nameUpdatedAt: nil
            ),
            submissions: [basePayload]
        )

        // Sam picks the book as current at t=2_500.
        let sam = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_500),
            authorMemberID: "member-sam",
            authorName: "Sam",
            statusOverrides: [
                MemberShareSnapshot.StatusOverride(
                    submissionSelectionID: "sel-x",
                    statusRaw: BookSubmissionStatus.current.rawValue,
                    pickedAt: Date(timeIntervalSince1970: 2_500),
                    completedAt: nil,
                    occurredAt: Date(timeIntervalSince1970: 2_500)
                )
            ]
        )

        let key = BookLoomNotificationPreferences.selectionKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.set(true, forKey: key)

        func merge(_ snapshots: [MemberShareSnapshot]) throws -> [BookLoomNotificationEvent] {
            var alerts: [BookLoomNotificationEvent] = []
            try MemberShareSnapshotStore.merge(
                snapshots: snapshots,
                into: joined,
                context: context,
                localMemberID: "member-eve",
                notify: { alerts += $0 }
            )
            return alerts
        }

        // Hold the existing row across the update. Looking up its previous status
        // after the in-place change would incorrectly suppress the pick alert.
        XCTAssertTrue(try merge([alex]).isEmpty)
        let submission = try XCTUnwrap(context.fetch(FetchDescriptor<BookSubmission>()).first)
        XCTAssertEqual(submission.status, .proposed)

        let alerts = try merge([alex, sam])
        XCTAssertEqual(submission.status, .current)
        XCTAssertEqual(submission.pickedAt, Date(timeIntervalSince1970: 2_500))
        XCTAssertEqual(alerts.map(\.kind), [.selection])
        XCTAssertTrue(try XCTUnwrap(alerts.first).body.contains(basePayload.title))
        XCTAssertTrue(try merge([alex, sam]).isEmpty, "Replaying the pick must stay quiet")
    }

    func test_concurrentPicksConvergeAndCompletingWinnerDoesNotRestoreLoser() throws {
        let pickedAt = Date(timeIntervalSince1970: 1_000) // Also the payloads' submittedAt.
        let completedAt = pickedAt.addingTimeInterval(60)
        let proposalA = ownerSubmissionPayload(selectionID: "book-a", title: "Concurrent pick")
        let proposalB = ownerSubmissionPayload(selectionID: "book-b", title: "Winning pick")
        let previouslyRead = ownerSubmissionPayload(selectionID: "book-z", title: "Previously read")
        let alex = MemberShareSnapshot(
            capturedAt: pickedAt,
            authorMemberID: "member-alex",
            authorName: "Alex",
            submissions: [proposalA, proposalB, previouslyRead]
        )
        let sam = MemberShareSnapshot(
            capturedAt: pickedAt,
            authorMemberID: "member-sam",
            authorName: "Sam",
            statusOverrides: [.init(
                submissionSelectionID: proposalA.selectionID,
                statusRaw: BookSubmissionStatus.current.rawValue,
                pickedAt: pickedAt,
                completedAt: nil,
                occurredAt: pickedAt
            )]
        )

        let key = BookLoomNotificationPreferences.selectionKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.set(true, forKey: key)

        // Exercise both snapshot orders and the legacy fallback for a missing pick date.
        for useFallbackDate in [false, true] {
            let context = try makeContext()
            let club = try makeJoinedClub(zone: "BookClub-CurrentPicks-\(UUID().uuidString)", in: context)
            let riley = MemberShareSnapshot(
                capturedAt: pickedAt,
                authorMemberID: "member-riley",
                authorName: "Riley",
                statusOverrides: [
                    .init(
                        submissionSelectionID: proposalB.selectionID,
                        statusRaw: BookSubmissionStatus.current.rawValue,
                        pickedAt: useFallbackDate ? nil : pickedAt,
                        completedAt: nil,
                        occurredAt: pickedAt
                    ),
                    .init(
                        submissionSelectionID: previouslyRead.selectionID,
                        statusRaw: BookSubmissionStatus.completed.rawValue,
                        pickedAt: nil,
                        completedAt: completedAt,
                        occurredAt: completedAt
                    )
                ]
            )
            var events: [BookLoomNotificationEvent] = []
            func merge(_ snapshots: [MemberShareSnapshot]) throws {
                try MemberShareSnapshotStore.merge(
                    snapshots: snapshots, into: club, context: context, localMemberID: "member-eve",
                    now: completedAt, notify: { events += $0 }
                )
            }
            try merge([alex])
            let pickedSnapshots = useFallbackDate ? [alex, riley, sam] : [alex, sam, riley]
            try merge(pickedSnapshots)

            let winner = try XCTUnwrap(club.sections.current)
            let loser = try XCTUnwrap(club.allSubmissions.first { $0.selectionID == proposalA.selectionID })
            XCTAssertEqual(winner.selectionID, proposalB.selectionID)
            XCTAssertEqual(club.allSubmissions.filter { $0.status == .current }.count, 1)
            XCTAssertEqual(loser.status, .proposed)
            XCTAssertNil(loser.pickedAt)
            XCTAssertNil(loser.completedAt)
            XCTAssertEqual(events.filter { $0.kind == .selection }.map(\.body), ["Winning pick is now currently reading."])

            BookSubmissionStatusEditor.markComplete(winner, in: club, actorMemberID: "member-eve", now: completedAt)
            let eve = MemberShareSnapshotStore.snapshot(
                from: club, context: context, authorMemberID: "member-eve", authorName: "Eve",
                includeClubMeta: false, capturedAt: completedAt
            )
            events.removeAll()
            try merge(pickedSnapshots + [eve])

            XCTAssertEqual(winner.status, .completed)
            XCTAssertEqual(winner.pickedAt, pickedAt)
            XCTAssertEqual(winner.completedAt, completedAt)
            XCTAssertEqual(loser.status, .proposed)
            XCTAssertNil(club.sections.current)
            XCTAssertFalse(events.contains { $0.kind == .selection })
        }
    }

    func test_localAuthoredItemsSurviveMergeWithoutRemoteEcho() throws {
        let context = try makeContext()
        let club = BookClub(name: "Sunday Pages")
        club.cloudZoneName = "BookClub-Test"
        club.shareIsActive = true
        context.insert(club)

        let localPick = BookSubmission(
            title: "Local Draft",
            submittedBy: "Eve",
            submittedByMemberID: "member-eve",
            submittedAt: Date(timeIntervalSince1970: 5_000),
            status: .proposed
        )
        localPick.selectionID = "sel-local"
        club.addSubmission(localPick)
        context.insert(localPick)
        try context.save()

        // Merge in a snapshot that doesn't include the local item — Eve hasn't
        // pushed yet. The local item must stick around.
        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 6_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            clubMeta: MemberShareSnapshot.ClubMeta(
                name: "Sunday Pages",
                createdAt: Date(timeIntervalSince1970: 1_000),
                cloudZoneName: "BookClub-Test",
                shareParticipantCount: 2,
                creatorMemberID: nil,
                adminMemberIDs: nil,
                removedMemberIDs: nil,
                inviteURLString: nil,
                nameUpdatedAt: nil
            ),
            submissions: []
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [owner],
            into: club,
            context: context,
            localMemberID: "member-eve"
        )

        let surviving = (try context.fetch(FetchDescriptor<BookSubmission>()))
            .filter { $0.bookClub?.persistentModelID == club.persistentModelID }
        XCTAssertEqual(surviving.map(\.selectionID), ["sel-local"])
    }

    func test_removedMembersHaveTheirSnapshotIgnoredAndRowsCleaned() throws {
        let context = try makeContext()
        let club = BookClub(name: "Sunday Pages")
        club.cloudZoneName = "BookClub-Test"
        club.ownerUserRecordName = "owner-record"
        club.shareIsActive = true
        club.knownMemberRoster = [
            "member-alex": "Alex",
            "member-kim": "Kim",
            "member-kim-tablet": "Kim"
        ]
        club.memberIdentityBindings = [
            "member-alex": "cloud-alex",
            "member-kim": "cloud-kim",
            "member-kim-tablet": "cloud-kim"
        ]
        context.insert(club)
        try context.save()

        let kickedSubmission = MemberShareSnapshot.SubmissionPayload(
            selectionID: "sel-kicked",
            title: "Vanishing",
            author: "Kim",
            isbn: "",
            submittedBy: "Kim",
            submittedByMemberID: "member-kim",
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

        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            clubMeta: MemberShareSnapshot.ClubMeta(
                name: "Sunday Pages",
                createdAt: Date(timeIntervalSince1970: 1_000),
                cloudZoneName: "BookClub-Test",
                shareParticipantCount: 2,
                creatorMemberID: "member-alex",
                adminMemberIDs: [],
                removedMemberIDs: ["member-kim"],
                inviteURLString: nil,
                nameUpdatedAt: nil
            ),
            submissions: []
        )

        // The kicked member's snapshot is still in CloudKit (their record may
        // not have been deleted yet, or they re-published from another device).
        let kicked = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_500),
            authorMemberID: "member-kim",
            authorName: "Kim",
            submissions: [kickedSubmission]
        )
        let kickedTablet = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_600),
            authorMemberID: "member-kim-tablet",
            authorName: "Kim",
            submissions: [kickedSubmission]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [owner, kicked, kickedTablet],
            into: club,
            context: context,
            localMemberID: "member-eve"
        )

        let surviving = (try context.fetch(FetchDescriptor<BookSubmission>()))
            .filter { $0.bookClub?.persistentModelID == club.persistentModelID }
        XCTAssertTrue(surviving.isEmpty, "Removed member's submissions must not appear after merge")
        XCTAssertEqual(club.removedMemberIDs, ["member-kim"], "Owner-published removal list propagates locally")
        XCTAssertNil(club.knownMemberRoster["member-kim"], "Removed members must disappear from the roster and member count")
        XCTAssertNil(club.knownMemberRoster["member-kim-tablet"], "A removed person's other device IDs must also disappear")
    }

    func test_ownerAuthorizedReinviteClearsTombstoneWithoutRestoringAdmin() throws {
        let context = try makeContext()
        let club = BookClub(name: "Sunday Pages")
        club.cloudZoneName = "BookClub-Test"
        club.shareIsActive = true
        club.creatorMemberID = "member-alex"
        club.adminMemberIDs = ["member-kim"]
        club.memberIdentityBindings = [
            "member-alex": "cloud-alex",
            "member-kim": "cloud-kim"
        ]
        context.insert(club)
        try context.save()

        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            clubMeta: .init(
                name: "Sunday Pages",
                createdAt: Date(timeIntervalSince1970: 1_000),
                cloudZoneName: "BookClub-Test",
                shareParticipantCount: 2,
                creatorMemberID: "member-alex",
                adminMemberIDs: [],
                removedMemberIDs: ["member-kim"],
                memberIdentityBindings: [
                    .init(memberID: "member-alex", cloudKitUserRecordName: "cloud-alex"),
                    .init(memberID: "member-kim", cloudKitUserRecordName: "cloud-kim")
                ],
                inviteURLString: nil,
                nameUpdatedAt: nil
            )
        )
        let returning = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 6_000),
            authorMemberID: "member-kim",
            authorName: "Kim",
            submissions: [
                .init(
                    selectionID: "sel-returning",
                    title: "The Return",
                    author: "Kim",
                    isbn: "",
                    submittedBy: "Kim",
                    submittedByMemberID: "member-kim",
                    submittedAt: Date(timeIntervalSince1970: 5_500),
                    initialStatusRaw: BookSubmissionStatus.proposed.rawValue,
                    initialPickedAt: nil,
                    initialCompletedAt: nil,
                    bookDescription: "",
                    publishedYear: nil,
                    coverURL: "",
                    externalProvider: "",
                    externalID: ""
                )
            ]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [owner, returning],
            into: club,
            context: context,
            localMemberID: "member-alex",
            reactivatedMemberIDs: ["member-kim"]
        )

        XCTAssertTrue(club.removedMemberIDs.isEmpty)
        XCTAssertFalse(club.isAdmin(memberID: "member-kim"), "Rejoining never restores the prior admin role")
        XCTAssertEqual(club.knownMemberRoster["member-kim"], "Kim")
        let submissions = try context.fetch(FetchDescriptor<BookSubmission>())
        XCTAssertEqual(submissions.map(\.selectionID), ["sel-returning"])
    }

    func test_participantMergeCannotClearOwnerRemovalTombstone() throws {
        let context = try makeContext()
        let club = BookClub(name: "Sunday Pages")
        club.ownerUserRecordName = "cloud-owner"
        club.shareIsActive = true
        club.removedMemberIDs = ["member-kim"]
        context.insert(club)
        try context.save()

        try MemberShareSnapshotStore.merge(
            snapshots: [],
            into: club,
            context: context,
            localMemberID: "member-sam",
            reactivatedMemberIDs: ["member-kim"]
        )

        XCTAssertEqual(club.removedMemberIDs, ["member-kim"])
    }

    func test_ownerMergePrunesRetiredAdminIDsAndIgnoresTheirNameProposal() throws {
        let context = try makeContext()
        let club = BookClub(name: "Sunday Pages")
        club.cloudZoneName = "BookClub-RetiredAdmin"
        club.shareIsActive = true
        club.creatorMemberID = "member-alex"
        club.adminMemberIDs = ["member-departed", "member-lena"]
        context.insert(club)
        try context.save()

        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            clubMeta: .init(
                name: "Sunday Pages",
                createdAt: Date(timeIntervalSince1970: 1_000),
                cloudZoneName: "BookClub-RetiredAdmin",
                shareParticipantCount: 2,
                creatorMemberID: "member-alex",
                adminMemberIDs: ["member-departed", "member-lena"],
                removedMemberIDs: [],
                inviteURLString: nil,
                nameUpdatedAt: Date(timeIntervalSince1970: 1_000)
            )
        )
        let departedProposal = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 6_000),
            authorMemberID: "member-departed",
            authorName: "Departed",
            nameProposal: .init(
                name: "Hijacked Name",
                updatedAt: Date(timeIntervalSince1970: 5_500),
                proposerMemberID: "member-departed"
            )
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [owner, departedProposal],
            into: club,
            context: context,
            localMemberID: "member-alex",
            retiredAdminMemberIDs: ["member-departed"]
        )

        XCTAssertEqual(club.adminMemberIDs, ["member-lena"])
        XCTAssertFalse(club.isAdmin(memberID: "member-departed"))
        XCTAssertEqual(club.name, "Sunday Pages", "A retired admin's rename proposal must not be adopted")
    }

    func test_participantMergeCannotPruneOwnerAdminList() throws {
        let context = try makeContext()
        let club = BookClub(name: "Sunday Pages")
        club.ownerUserRecordName = "cloud-owner"
        club.shareIsActive = true
        club.adminMemberIDs = ["member-lena"]
        context.insert(club)
        try context.save()

        try MemberShareSnapshotStore.merge(
            snapshots: [],
            into: club,
            context: context,
            localMemberID: "member-sam",
            retiredAdminMemberIDs: ["member-lena"]
        )

        XCTAssertEqual(club.adminMemberIDs, ["member-lena"])
    }

    func test_adminNameProposalAdoptedWhenNewerThanOwnerMeta() throws {
        let context = try makeContext()
        let club = BookClub(name: "Sunday Pages")
        club.cloudZoneName = "BookClub-Test"
        club.ownerUserRecordName = "owner-record"
        club.shareIsActive = true
        context.insert(club)
        try context.save()

        // Owner's published meta carries the original name with no recorded
        // rename timestamp.
        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            clubMeta: MemberShareSnapshot.ClubMeta(
                name: "Sunday Pages",
                createdAt: Date(timeIntervalSince1970: 1_000),
                cloudZoneName: "BookClub-Test",
                shareParticipantCount: 2,
                creatorMemberID: "member-alex",
                adminMemberIDs: ["member-lena"],
                removedMemberIDs: [],
                inviteURLString: nil,
                nameUpdatedAt: nil
            )
        )

        // Admin Lena pushes a rename through her own snapshot's nameProposal.
        let adminRename = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 6_000),
            authorMemberID: "member-lena",
            authorName: "Lena",
            nameProposal: MemberShareSnapshot.NameProposal(
                name: "Sunday Mornings",
                updatedAt: Date(timeIntervalSince1970: 5_500),
                proposerMemberID: "member-lena"
            )
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [owner, adminRename],
            into: club,
            context: context,
            localMemberID: "member-eve"
        )

        XCTAssertEqual(club.name, "Sunday Mornings", "Admin's later rename proposal should override owner's stale name")
        XCTAssertEqual(club.nameUpdatedAt, Date(timeIntervalSince1970: 5_500))
    }

    func test_futureAdminNameProposalNeverOverridesLaterOwnerRename() throws {
        let context = try makeContext()
        let club = makeClubWithAdminLena()
        context.insert(club)

        for future in [Date.now.addingTimeInterval(10 * 365 * 86_400), .distantFuture] {
            try MemberShareSnapshotStore.merge(
                snapshots: [lenaProposal("Hijacked", at: future)],
                into: club,
                context: context,
                localMemberID: "member-alex"
            )
            XCTAssertEqual(club.name, "Sunday Pages")
            XCTAssertLessThanOrEqual(club.nameUpdatedAt, Date.now)
            XCTAssertLessThanOrEqual(club.clubMetaUpdatedAt, Date.now)
        }

        XCTAssertTrue(try ClubAdminService.rename(
            club,
            to: "Owner's Choice",
            context: context,
            localMemberID: "member-alex",
            localMemberName: "Alex"
        ))
        let renamedAt = club.nameUpdatedAt

        for offset in [1.0, 3_600, 86_400] {
            try MemberShareSnapshotStore.merge(
                snapshots: [lenaProposal("Hijacked", at: .distantFuture)],
                into: club,
                context: context,
                localMemberID: "member-alex",
                now: renamedAt.addingTimeInterval(offset)
            )
            XCTAssertEqual(club.name, "Owner's Choice")
            XCTAssertEqual(club.nameUpdatedAt, renamedAt)
        }
    }

    func test_futureAdminNameProposalDoesNotMaskValidProposal() throws {
        let context = try makeContext()
        let club = makeClubWithAdminLena()
        club.clubMetaUpdatedAt = Date(timeIntervalSince1970: 9_000)
        context.insert(club)

        try MemberShareSnapshotStore.merge(
            snapshots: [
                lenaProposal("Hijacked", at: .distantFuture),
                lenaProposal("Sunday Mornings", at: Date(timeIntervalSince1970: 5_500))
            ],
            into: club,
            context: context,
            localMemberID: "member-alex",
            now: Date(timeIntervalSince1970: 6_000)
        )

        XCTAssertEqual(club.name, "Sunday Mornings")
        XCTAssertEqual(club.nameUpdatedAt, Date(timeIntervalSince1970: 5_500))
        XCTAssertGreaterThan(
            club.clubMetaUpdatedAt,
            Date(timeIntervalSince1970: 9_000),
            "Applying a proposal on an owner device never moves the metadata clock backward"
        )
    }

    private func makeClubWithAdminLena() -> BookClub {
        let club = BookClub(name: "Sunday Pages")
        club.cloudZoneName = "BookClub-Test"
        club.creatorMemberID = "member-alex"
        club.setAdmin(true, memberID: "member-lena")
        club.shareIsActive = true
        return club
    }

    private func lenaProposal(_ name: String, at date: Date, baseNameUpdatedAt: Date? = nil) -> MemberShareSnapshot {
        MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-lena",
            authorName: "Lena",
            nameProposal: MemberShareSnapshot.NameProposal(
                name: name,
                updatedAt: date,
                proposerMemberID: "member-lena",
                baseNameUpdatedAt: baseNameUpdatedAt
            )
        )
    }

    func test_versionedProposalFromEarlierVersionNeverReplacesOwnerRenameEvenAfterProposalDate() throws {
        let context = try makeContext()
        let club = makeClubWithAdminLena()
        let initialVersion = Date(timeIntervalSince1970: 5_000)
        club.nameUpdatedAt = initialVersion
        context.insert(club)

        // Admin's clock is running a day ahead when proposing against initialVersion.
        let futureProposalDate = Date.now.addingTimeInterval(86_400)
        let staleProposal = lenaProposal("Stale Admin Name", at: futureProposalDate, baseNameUpdatedAt: initialVersion)

        // Owner renames the club today, advancing the name version.
        XCTAssertTrue(try ClubAdminService.rename(
            club,
            to: "Owner's Choice",
            context: context,
            localMemberID: "member-alex",
            localMemberName: "Alex"
        ))
        let ownerVersion = club.nameUpdatedAt
        XCTAssertNotEqual(ownerVersion, initialVersion)

        // Even after the merge clock passes the proposal's date, the stale base never wins.
        try MemberShareSnapshotStore.merge(
            snapshots: [staleProposal],
            into: club,
            context: context,
            localMemberID: "member-alex",
            now: futureProposalDate.addingTimeInterval(3_600)
        )

        XCTAssertEqual(club.name, "Owner's Choice")
        XCTAssertEqual(club.nameUpdatedAt, ownerVersion)
    }

    func test_versionedProposalAppliedWhenClubHasFarFutureNameUpdatedAt() throws {
        let context = try makeContext()
        let farFuture = Date.now.addingTimeInterval(10 * 365 * 86_400)

        let ownerClub = makeClubWithAdminLena()
        ownerClub.nameUpdatedAt = farFuture
        ownerClub.clubMetaUpdatedAt = Date(timeIntervalSince1970: 9_000)
        context.insert(ownerClub)

        // Admin device has synced the owner's far-future nameUpdatedAt, then renames.
        let adminClub = makeClubWithAdminLena()
        adminClub.ownerUserRecordName = "cloud-alex"
        adminClub.nameUpdatedAt = farFuture
        adminClub.ownerPublishedNameUpdatedAt = farFuture
        context.insert(adminClub)
        try context.save()

        XCTAssertTrue(try ClubAdminService.rename(
            adminClub,
            to: "Admin Fixed Name",
            context: context,
            localMemberID: "member-lena",
            localMemberName: "Lena"
        ))
        XCTAssertEqual(adminClub.pendingNameProposalBaseUpdatedAt, farFuture)

        let adminSnapshot = MemberShareSnapshotStore.snapshot(
            from: adminClub,
            context: context,
            authorMemberID: "member-lena",
            authorName: "Lena",
            includeClubMeta: false
        )
        XCTAssertEqual(adminSnapshot.nameProposal?.baseNameUpdatedAt, farFuture)

        let mergeNow = Date.now
        try MemberShareSnapshotStore.merge(
            snapshots: [adminSnapshot],
            into: ownerClub,
            context: context,
            localMemberID: "member-alex",
            now: mergeNow
        )

        XCTAssertEqual(ownerClub.name, "Admin Fixed Name")
        XCTAssertGreaterThan(ownerClub.nameUpdatedAt, farFuture)
        XCTAssertGreaterThan(ownerClub.clubMetaUpdatedAt, Date(timeIntervalSince1970: 9_000))
    }

    func test_appliedVersionedProposalIsNotReappliedOnLaterMerges() throws {
        let context = try makeContext()
        let club = makeClubWithAdminLena()
        let baseVersion = Date(timeIntervalSince1970: 5_000)
        club.nameUpdatedAt = baseVersion
        context.insert(club)

        let proposal = lenaProposal("Sunday Mornings", at: Date(timeIntervalSince1970: 5_500), baseNameUpdatedAt: baseVersion)
        let firstMergeNow = Date(timeIntervalSince1970: 6_000)

        try MemberShareSnapshotStore.merge(
            snapshots: [proposal],
            into: club,
            context: context,
            localMemberID: "member-alex",
            now: firstMergeNow
        )

        XCTAssertEqual(club.name, "Sunday Mornings")
        let adoptedNameVersion = club.nameUpdatedAt
        let adoptedMetaVersion = club.clubMetaUpdatedAt
        XCTAssertGreaterThan(adoptedNameVersion, baseVersion)

        // Re-merging the exact same proposal at a later clock must be a no-op.
        try MemberShareSnapshotStore.merge(
            snapshots: [proposal],
            into: club,
            context: context,
            localMemberID: "member-alex",
            now: firstMergeNow.addingTimeInterval(120)
        )

        XCTAssertEqual(club.name, "Sunday Mornings")
        XCTAssertEqual(club.nameUpdatedAt, adoptedNameVersion)
        XCTAssertEqual(club.clubMetaUpdatedAt, adoptedMetaVersion)
    }

    func test_competingVersionedProposalsChooseByUpdatedAtThenProposerID() throws {
        let context = try makeContext()
        let baseVersion = Date(timeIntervalSince1970: 5_000)

        func makeAdminSnapshot(memberID: String, name: String, updatedAt: Date) -> MemberShareSnapshot {
            MemberShareSnapshot(
                capturedAt: Date(timeIntervalSince1970: 6_000),
                authorMemberID: memberID,
                authorName: memberID,
                nameProposal: MemberShareSnapshot.NameProposal(
                    name: name,
                    updatedAt: updatedAt,
                    proposerMemberID: memberID,
                    baseNameUpdatedAt: baseVersion
                )
            )
        }

        // Different updatedAt: newer updatedAt wins regardless of snapshot order.
        let earlier = makeAdminSnapshot(memberID: "member-zoe", name: "Earlier Name", updatedAt: Date(timeIntervalSince1970: 5_100))
        let later = makeAdminSnapshot(memberID: "member-bob", name: "Later Name", updatedAt: Date(timeIntervalSince1970: 5_200))
        for order in [[earlier, later], [later, earlier]] {
            let club = makeClubWithAdminLena()
            club.setAdmin(true, memberID: "member-bob")
            club.setAdmin(true, memberID: "member-zoe")
            club.nameUpdatedAt = baseVersion
            context.insert(club)

            try MemberShareSnapshotStore.merge(
                snapshots: order,
                into: club,
                context: context,
                localMemberID: "member-alex",
                now: Date(timeIntervalSince1970: 6_000)
            )
            XCTAssertEqual(club.name, "Later Name")
        }

        // Tied updatedAt: lexicographically greater proposerMemberID wins stably.
        let tiedAt = Date(timeIntervalSince1970: 5_300)
        let bob = makeAdminSnapshot(memberID: "member-bob", name: "Bob's Club", updatedAt: tiedAt)
        let lena = makeAdminSnapshot(memberID: "member-lena", name: "Lena's Club", updatedAt: tiedAt)
        for order in [[bob, lena], [lena, bob]] {
            let club = makeClubWithAdminLena()
            club.setAdmin(true, memberID: "member-bob")
            club.nameUpdatedAt = baseVersion
            context.insert(club)

            try MemberShareSnapshotStore.merge(
                snapshots: order,
                into: club,
                context: context,
                localMemberID: "member-alex",
                now: Date(timeIntervalSince1970: 6_000)
            )
            XCTAssertEqual(club.name, "Lena's Club")
        }
    }

    func test_adminMultipleRenamesPreserveBaseAndClearAfterOwnerPublishesNewVersion() throws {
        let context = try makeContext()
        let baseVersion = Date(timeIntervalSince1970: 5_000)
        let adminClub = makeClubWithAdminLena()
        adminClub.ownerUserRecordName = "cloud-alex"
        adminClub.nameUpdatedAt = baseVersion
        adminClub.ownerPublishedNameUpdatedAt = baseVersion
        context.insert(adminClub)
        try context.save()

        XCTAssertTrue(try ClubAdminService.rename(
            adminClub,
            to: "First Draft",
            context: context,
            localMemberID: "member-lena",
            localMemberName: "Lena"
        ))
        XCTAssertEqual(adminClub.pendingNameProposalBaseUpdatedAt, baseVersion)

        XCTAssertTrue(try ClubAdminService.rename(
            adminClub,
            to: "Second Draft",
            context: context,
            localMemberID: "member-lena",
            localMemberName: "Lena"
        ))
        XCTAssertEqual(adminClub.pendingNameProposalBaseUpdatedAt, baseVersion, "A second rename before owner adoption keeps the original owner base version")

        let pendingSnapshot = MemberShareSnapshotStore.snapshot(
            from: adminClub,
            context: context,
            authorMemberID: "member-lena",
            authorName: "Lena",
            includeClubMeta: false
        )
        XCTAssertEqual(pendingSnapshot.nameProposal?.name, "Second Draft")
        XCTAssertEqual(pendingSnapshot.nameProposal?.baseNameUpdatedAt, baseVersion)

        // Once the owner publishes a new name version, the admin's pending base clears.
        let ownerAdopted = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 7_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            clubMeta: MemberShareSnapshot.ClubMeta(
                name: "Second Draft",
                createdAt: Date(timeIntervalSince1970: 1_000),
                cloudZoneName: "BookClub-Test",
                shareParticipantCount: 2,
                creatorMemberID: "member-alex",
                adminMemberIDs: ["member-lena"],
                removedMemberIDs: [],
                inviteURLString: nil,
                nameUpdatedAt: Date(timeIntervalSince1970: 6_500)
            )
        )
        try MemberShareSnapshotStore.merge(
            snapshots: [ownerAdopted],
            localSnapshot: pendingSnapshot,
            into: adminClub,
            context: context,
            localMemberID: "member-lena",
            now: Date(timeIntervalSince1970: 7_000)
        )

        XCTAssertNil(adminClub.pendingNameProposalBaseUpdatedAt)
        XCTAssertNil(adminClub.pendingNameProposalName)
        XCTAssertNil(adminClub.pendingNameProposalUpdatedAt)
        XCTAssertEqual(adminClub.nameUpdatedAt, Date(timeIntervalSince1970: 6_500))
        let postAdoptionSnapshot = MemberShareSnapshotStore.snapshot(
            from: adminClub,
            context: context,
            authorMemberID: "member-lena",
            authorName: "Lena",
            includeClubMeta: false
        )
        XCTAssertNil(postAdoptionSnapshot.nameProposal)
    }

    func test_remoteMergeAtSameVersionPreservesUnpublishedLocalAdminDraft() throws {
        let context = try makeContext()
        let baseVersion = Date(timeIntervalSince1970: 5_000)
        let adminClub = makeClubWithAdminLena()
        adminClub.ownerUserRecordName = "cloud-alex"
        adminClub.nameUpdatedAt = baseVersion
        adminClub.ownerPublishedNameUpdatedAt = baseVersion
        context.insert(adminClub)
        try context.save()

        XCTAssertTrue(try ClubAdminService.rename(
            adminClub,
            to: "Lena's Unpublished Draft",
            context: context,
            localMemberID: "member-lena",
            localMemberName: "Lena"
        ))

        // Owner snapshot still carries the old name at the same version, and
        // localSnapshot is nil (e.g. remote-only refresh before publish).
        let staleOwner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_100),
            authorMemberID: "member-alex",
            authorName: "Alex",
            clubMeta: MemberShareSnapshot.ClubMeta(
                name: "Sunday Pages",
                createdAt: Date(timeIntervalSince1970: 1_000),
                cloudZoneName: "BookClub-Test",
                shareParticipantCount: 2,
                creatorMemberID: "member-alex",
                adminMemberIDs: ["member-lena"],
                removedMemberIDs: [],
                inviteURLString: nil,
                nameUpdatedAt: baseVersion
            )
        )
        try MemberShareSnapshotStore.merge(
            snapshots: [staleOwner],
            into: adminClub,
            context: context,
            localMemberID: "member-lena",
            now: Date.now.addingTimeInterval(10)
        )

        XCTAssertEqual(adminClub.name, "Lena's Unpublished Draft")
        let outgoing = MemberShareSnapshotStore.snapshot(
            from: adminClub,
            context: context,
            authorMemberID: "member-lena",
            authorName: "Lena",
            includeClubMeta: false
        )
        XCTAssertEqual(outgoing.nameProposal?.name, "Lena's Unpublished Draft")
        XCTAssertEqual(outgoing.nameProposal?.baseNameUpdatedAt, baseVersion)
    }

    func test_nonOwnerRenameAfterLegacyProposalUsesOwnerPublishedVersionAsBase() throws {
        let context = try makeContext()
        let ownerVersion = Date(timeIntervalSince1970: 5_000)
        let adminClub = makeClubWithAdminLena()
        adminClub.ownerUserRecordName = "cloud-alex"
        adminClub.setAdmin(true, memberID: "member-bob")
        context.insert(adminClub)
        try context.save()

        let ownerSnap = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_100),
            authorMemberID: "member-alex",
            authorName: "Alex",
            clubMeta: MemberShareSnapshot.ClubMeta(
                name: "Sunday Pages",
                createdAt: Date(timeIntervalSince1970: 1_000),
                cloudZoneName: "BookClub-Test",
                shareParticipantCount: 3,
                creatorMemberID: "member-alex",
                adminMemberIDs: ["member-lena", "member-bob"],
                removedMemberIDs: [],
                inviteURLString: nil,
                nameUpdatedAt: ownerVersion
            )
        )
        let legacyBob = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_600),
            authorMemberID: "member-bob",
            authorName: "Bob",
            nameProposal: MemberShareSnapshot.NameProposal(
                name: "Legacy Bob Name",
                updatedAt: Date(timeIntervalSince1970: 5_500),
                proposerMemberID: "member-bob"
            )
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [ownerSnap, legacyBob],
            into: adminClub,
            context: context,
            localMemberID: "member-lena",
            now: Date(timeIntervalSince1970: 6_000)
        )
        XCTAssertEqual(adminClub.name, "Legacy Bob Name")
        XCTAssertEqual(adminClub.nameUpdatedAt, Date(timeIntervalSince1970: 5_500))
        XCTAssertEqual(adminClub.ownerPublishedNameUpdatedAt, ownerVersion)

        // Lena now renames; her base must be ownerVersion, not Bob's legacy timestamp.
        XCTAssertTrue(try ClubAdminService.rename(
            adminClub,
            to: "Lena's New Name",
            context: context,
            localMemberID: "member-lena",
            localMemberName: "Lena"
        ))
        XCTAssertEqual(adminClub.pendingNameProposalBaseUpdatedAt, ownerVersion)
    }

    func test_futureSkewedVersionedProposalDoesNotOutrankNormalClockCompetingProposal() throws {
        let context = try makeContext()
        let baseVersion = Date(timeIntervalSince1970: 5_000)
        let mergeNow = Date(timeIntervalSince1970: 6_000)

        let normalProposal = MemberShareSnapshot(
            capturedAt: mergeNow,
            authorMemberID: "member-bob",
            authorName: "Bob",
            nameProposal: MemberShareSnapshot.NameProposal(
                name: "Normal Clock Name",
                updatedAt: Date(timeIntervalSince1970: 5_900),
                proposerMemberID: "member-bob",
                baseNameUpdatedAt: baseVersion
            )
        )
        let futureSkewedProposal = MemberShareSnapshot(
            capturedAt: mergeNow,
            authorMemberID: "member-lena",
            authorName: "Lena",
            nameProposal: MemberShareSnapshot.NameProposal(
                name: "Future Skewed Name",
                updatedAt: mergeNow.addingTimeInterval(86_400),
                proposerMemberID: "member-lena",
                baseNameUpdatedAt: baseVersion
            )
        )

        for order in [[normalProposal, futureSkewedProposal], [futureSkewedProposal, normalProposal]] {
            let club = makeClubWithAdminLena()
            club.setAdmin(true, memberID: "member-bob")
            club.nameUpdatedAt = baseVersion
            context.insert(club)

            try MemberShareSnapshotStore.merge(
                snapshots: order,
                into: club,
                context: context,
                localMemberID: "member-alex",
                now: mergeNow
            )
            XCTAssertEqual(club.name, "Normal Clock Name")
        }
    }

    func test_adminSecondDraftRebasesWhenOwnerAdoptsEarlierDraftFromSameAdmin() throws {
        let context = try makeContext()
        let baseVersion = Date(timeIntervalSince1970: 5_000)

        let ownerClub = makeClubWithAdminLena()
        ownerClub.nameUpdatedAt = baseVersion
        ownerClub.ownerPublishedNameUpdatedAt = baseVersion
        context.insert(ownerClub)

        let adminClub = makeClubWithAdminLena()
        adminClub.ownerUserRecordName = "cloud-alex"
        adminClub.nameUpdatedAt = baseVersion
        adminClub.ownerPublishedNameUpdatedAt = baseVersion
        context.insert(adminClub)
        try context.save()

        // Admin submits first draft and publishes it.
        XCTAssertTrue(try ClubAdminService.rename(
            adminClub,
            to: "First Draft",
            context: context,
            localMemberID: "member-lena",
            localMemberName: "Lena"
        ))
        let firstDraftSnapshot = MemberShareSnapshotStore.snapshot(
            from: adminClub,
            context: context,
            authorMemberID: "member-lena",
            authorName: "Lena",
            includeClubMeta: false
        )

        // Owner adopts the first draft and publishes ClubMeta with adoption receipt.
        try MemberShareSnapshotStore.merge(
            snapshots: [firstDraftSnapshot],
            into: ownerClub,
            context: context,
            localMemberID: "member-alex",
            now: Date(timeIntervalSince1970: 6_000)
        )
        let ownerVersion2 = ownerClub.nameUpdatedAt
        let ownerSnapshot = MemberShareSnapshotStore.snapshot(
            from: ownerClub,
            context: context,
            authorMemberID: "member-alex",
            authorName: "Alex",
            includeClubMeta: true
        )
        XCTAssertEqual(ownerSnapshot.clubMeta?.adoptedNameProposal?.proposerMemberID, "member-lena")

        // Before receiving owner's acknowledgement, admin edits a second time.
        XCTAssertTrue(try ClubAdminService.rename(
            adminClub,
            to: "Second Draft",
            context: context,
            localMemberID: "member-lena",
            localMemberName: "Lena"
        ))

        // Admin receives owner's adoption of the first draft -> second draft rebases to ownerVersion2.
        try MemberShareSnapshotStore.merge(
            snapshots: [ownerSnapshot],
            into: adminClub,
            context: context,
            localMemberID: "member-lena",
            now: Date.now.addingTimeInterval(10)
        )
        XCTAssertEqual(adminClub.name, "Second Draft")
        XCTAssertEqual(adminClub.pendingNameProposalName, "Second Draft")
        XCTAssertEqual(adminClub.pendingNameProposalBaseUpdatedAt, ownerVersion2)

        // Admin publishes the rebased second draft and owner adopts it.
        let secondDraftSnapshot = MemberShareSnapshotStore.snapshot(
            from: adminClub,
            context: context,
            authorMemberID: "member-lena",
            authorName: "Lena",
            includeClubMeta: false
        )
        XCTAssertEqual(secondDraftSnapshot.nameProposal?.baseNameUpdatedAt, ownerVersion2)
        try MemberShareSnapshotStore.merge(
            snapshots: [secondDraftSnapshot],
            into: ownerClub,
            context: context,
            localMemberID: "member-alex",
            now: Date.now.addingTimeInterval(20)
        )
        XCTAssertEqual(ownerClub.name, "Second Draft")
    }

    func test_adminRenameBeforeFirstPostUpgradeOwnerSyncDefersBaseUntilMetadataArrives() throws {
        let context = try makeContext()
        let adminClub = makeClubWithAdminLena()
        adminClub.ownerUserRecordName = "cloud-alex"
        // Simulate pre-upgrade state where a legacy proposal timestamp is in nameUpdatedAt
        // and ownerPublishedNameUpdatedAt has not yet been populated.
        adminClub.nameUpdatedAt = Date(timeIntervalSince1970: 5_500)
        adminClub.ownerPublishedNameUpdatedAt = nil
        context.insert(adminClub)
        try context.save()

        XCTAssertTrue(try ClubAdminService.rename(
            adminClub,
            to: "Deferred Draft",
            context: context,
            localMemberID: "member-lena",
            localMemberName: "Lena"
        ))
        XCTAssertNil(adminClub.pendingNameProposalBaseUpdatedAt, "Must not stamp an unverified legacy timestamp as base")
        let beforeOwnerSync = MemberShareSnapshotStore.snapshot(
            from: adminClub,
            context: context,
            authorMemberID: "member-lena",
            authorName: "Lena",
            includeClubMeta: false
        )
        XCTAssertNil(beforeOwnerSync.nameProposal, "Withhold draft until owner version is known")

        // Owner metadata arrives with true version 5_000: because the pre-upgrade
        // edit was made without a verified owner version, preserve the draft
        // without auto-publishing until the admin confirms against the synced name.
        let ownerVersion = Date(timeIntervalSince1970: 5_000)
        let ownerSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_600),
            authorMemberID: "member-alex",
            authorName: "Alex",
            clubMeta: MemberShareSnapshot.ClubMeta(
                name: "Sunday Pages",
                createdAt: Date(timeIntervalSince1970: 1_000),
                cloudZoneName: "BookClub-Test",
                shareParticipantCount: 2,
                creatorMemberID: "member-alex",
                adminMemberIDs: ["member-lena"],
                removedMemberIDs: [],
                inviteURLString: nil,
                nameUpdatedAt: ownerVersion
            )
        )
        try MemberShareSnapshotStore.merge(
            snapshots: [ownerSnapshot],
            into: adminClub,
            context: context,
            localMemberID: "member-lena",
            now: Date.now.addingTimeInterval(10)
        )
        XCTAssertEqual(adminClub.ownerPublishedNameUpdatedAt, ownerVersion)
        XCTAssertEqual(adminClub.name, "Sunday Pages")
        XCTAssertEqual(adminClub.pendingNameProposalName, "Deferred Draft")
        XCTAssertNil(adminClub.pendingNameProposalBaseUpdatedAt)

        let unconfirmedSnapshot = MemberShareSnapshotStore.snapshot(
            from: adminClub,
            context: context,
            authorMemberID: "member-lena",
            authorName: "Lena",
            includeClubMeta: false
        )
        XCTAssertNil(unconfirmedSnapshot.nameProposal, "Unverified draft must not auto-publish before confirmation")

        // Confirming the rename now binds it to the verified ownerVersion.
        XCTAssertTrue(try ClubAdminService.rename(
            adminClub,
            to: "Deferred Draft",
            context: context,
            localMemberID: "member-lena",
            localMemberName: "Lena"
        ))
        XCTAssertEqual(adminClub.pendingNameProposalBaseUpdatedAt, ownerVersion)
        let confirmedSnapshot = MemberShareSnapshotStore.snapshot(
            from: adminClub,
            context: context,
            authorMemberID: "member-lena",
            authorName: "Lena",
            includeClubMeta: false
        )
        XCTAssertEqual(confirmedSnapshot.nameProposal?.name, "Deferred Draft")
        XCTAssertEqual(confirmedSnapshot.nameProposal?.baseNameUpdatedAt, ownerVersion)
    }

    func test_delayedOlderOwnerSnapshotDoesNotRollBackOwnerVersionOrClearNewerDraft() throws {
        let context = try makeContext()
        let v1 = Date(timeIntervalSince1970: 5_000)
        let v2 = Date(timeIntervalSince1970: 6_000)

        let adminClub = makeClubWithAdminLena()
        adminClub.ownerUserRecordName = "cloud-alex"
        adminClub.name = "Version 2 Name"
        adminClub.nameUpdatedAt = v2
        adminClub.ownerPublishedNameUpdatedAt = v2
        context.insert(adminClub)
        try context.save()

        XCTAssertTrue(try ClubAdminService.rename(
            adminClub,
            to: "Lena V2 Draft",
            context: context,
            localMemberID: "member-lena",
            localMemberName: "Lena"
        ))
        XCTAssertEqual(adminClub.pendingNameProposalBaseUpdatedAt, v2)

        // A delayed owner snapshot carrying older name version V1 arrives.
        let delayedV1Owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 6_500),
            authorMemberID: "member-alex",
            authorName: "Alex",
            clubMeta: MemberShareSnapshot.ClubMeta(
                name: "Version 1 Name",
                createdAt: Date(timeIntervalSince1970: 1_000),
                cloudZoneName: "BookClub-Test",
                shareParticipantCount: 2,
                creatorMemberID: "member-alex",
                adminMemberIDs: ["member-lena"],
                removedMemberIDs: [],
                inviteURLString: nil,
                nameUpdatedAt: v1
            )
        )
        try MemberShareSnapshotStore.merge(
            snapshots: [delayedV1Owner],
            into: adminClub,
            context: context,
            localMemberID: "member-lena",
            now: Date.now.addingTimeInterval(10)
        )

        XCTAssertEqual(adminClub.ownerPublishedNameUpdatedAt, v2)
        XCTAssertEqual(adminClub.pendingNameProposalName, "Lena V2 Draft")
        XCTAssertEqual(adminClub.pendingNameProposalBaseUpdatedAt, v2)
        XCTAssertEqual(adminClub.name, "Lena V2 Draft")
    }

    func test_adoptionReceiptFromDifferentBaseVersionDoesNotRebaseStaleDraft() throws {
        let context = try makeContext()
        let v1 = Date(timeIntervalSince1970: 5_000)
        let v2 = Date(timeIntervalSince1970: 6_000)
        let v3 = Date(timeIntervalSince1970: 7_000)

        let adminClub = makeClubWithAdminLena()
        adminClub.ownerUserRecordName = "cloud-alex"
        adminClub.nameUpdatedAt = v1
        adminClub.ownerPublishedNameUpdatedAt = v1
        context.insert(adminClub)
        try context.save()

        XCTAssertTrue(try ClubAdminService.rename(
            adminClub,
            to: "Stale V1 Draft",
            context: context,
            localMemberID: "member-lena",
            localMemberName: "Lena"
        ))
        XCTAssertEqual(adminClub.pendingNameProposalBaseUpdatedAt, v1)

        // Owner moved to V2 directly, then adopted Lena's other device's V2-based
        // proposal at V3 with an earlier updatedAt than this device's stale V1 draft.
        let ownerV3 = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 7_100),
            authorMemberID: "member-alex",
            authorName: "Alex",
            clubMeta: MemberShareSnapshot.ClubMeta(
                name: "V3 Adopted Name",
                createdAt: Date(timeIntervalSince1970: 1_000),
                cloudZoneName: "BookClub-Test",
                shareParticipantCount: 2,
                creatorMemberID: "member-alex",
                adminMemberIDs: ["member-lena"],
                removedMemberIDs: [],
                inviteURLString: nil,
                nameUpdatedAt: v3,
                adoptedNameProposal: MemberShareSnapshot.AdoptedNameProposal(
                    proposerMemberID: "member-lena",
                    updatedAt: Date(timeIntervalSince1970: 6_500),
                    baseNameUpdatedAt: v2
                )
            )
        )
        try MemberShareSnapshotStore.merge(
            snapshots: [ownerV3],
            into: adminClub,
            context: context,
            localMemberID: "member-lena",
            now: Date.now.addingTimeInterval(10)
        )

        XCTAssertNil(adminClub.pendingNameProposalName, "Stale V1 draft must not rebase onto V3 when receipt was based on V2")
        XCTAssertNil(adminClub.pendingNameProposalBaseUpdatedAt)
        XCTAssertEqual(adminClub.name, "V3 Adopted Name")
    }

    func test_preUpgradeAdminRenameMigratesToPendingDraftOnFirstRefreshBeforePublish() throws {
        let context = try makeContext()
        let ownerVersion = Date(timeIntervalSince1970: 5_000)

        let adminClub = makeClubWithAdminLena()
        adminClub.ownerUserRecordName = "cloud-alex"
        adminClub.name = "Pre-Upgrade Local Edit"
        adminClub.nameUpdatedAt = Date(timeIntervalSince1970: 5_500)
        adminClub.ownerPublishedNameUpdatedAt = nil
        context.insert(adminClub)
        try context.save()

        // First post-upgrade refresh arrives before any publish.
        let ownerSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_600),
            authorMemberID: "member-alex",
            authorName: "Alex",
            clubMeta: MemberShareSnapshot.ClubMeta(
                name: "Sunday Pages",
                createdAt: Date(timeIntervalSince1970: 1_000),
                cloudZoneName: "BookClub-Test",
                shareParticipantCount: 2,
                creatorMemberID: "member-alex",
                adminMemberIDs: ["member-lena"],
                removedMemberIDs: [],
                inviteURLString: nil,
                nameUpdatedAt: ownerVersion
            )
        )
        try MemberShareSnapshotStore.merge(
            snapshots: [ownerSnapshot],
            into: adminClub,
            context: context,
            localMemberID: "member-lena",
            now: Date(timeIntervalSince1970: 6_000)
        )

        XCTAssertEqual(adminClub.ownerPublishedNameUpdatedAt, ownerVersion)
        XCTAssertEqual(adminClub.name, "Sunday Pages")
        XCTAssertEqual(adminClub.pendingNameProposalName, "Pre-Upgrade Local Edit")
        XCTAssertEqual(adminClub.pendingNameProposalUpdatedAt, Date(timeIntervalSince1970: 5_500))
        XCTAssertNil(adminClub.pendingNameProposalBaseUpdatedAt)
    }

    func test_spoofedProposerIDInNonAdminSnapshotIsIgnoredInMerge() throws {
        let context = try makeContext()
        let baseVersion = Date(timeIntervalSince1970: 5_000)
        let club = makeClubWithAdminLena()
        club.nameUpdatedAt = baseVersion
        club.ownerPublishedNameUpdatedAt = baseVersion
        context.insert(club)

        // Non-admin Bob authors a snapshot carrying a proposal that claims Lena's member ID.
        let spoofed = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_500),
            authorMemberID: "member-bob",
            authorName: "Bob",
            nameProposal: MemberShareSnapshot.NameProposal(
                name: "Spoofed Name",
                updatedAt: Date(timeIntervalSince1970: 5_400),
                proposerMemberID: "member-lena",
                baseNameUpdatedAt: baseVersion
            )
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [spoofed],
            into: club,
            context: context,
            localMemberID: "member-alex",
            now: Date(timeIntervalSince1970: 6_000)
        )

        XCTAssertEqual(club.name, "Sunday Pages")
        XCTAssertEqual(club.nameUpdatedAt, baseVersion)
    }

    func test_mixedVersionOwnerUpdateWithoutReceiptPreservesNewerAdminDraftForConfirmation() throws {
        let context = try makeContext()
        let v1 = Date(timeIntervalSince1970: 5_000)
        let v2 = Date(timeIntervalSince1970: 6_000)

        let adminClub = makeClubWithAdminLena()
        adminClub.ownerUserRecordName = "cloud-alex"
        adminClub.nameUpdatedAt = v1
        adminClub.ownerPublishedNameUpdatedAt = v1
        context.insert(adminClub)
        try context.save()

        // Admin saves first draft, then quickly edits a second draft.
        XCTAssertTrue(try ClubAdminService.rename(
            adminClub,
            to: "First Draft",
            context: context,
            localMemberID: "member-lena",
            localMemberName: "Lena"
        ))
        XCTAssertTrue(try ClubAdminService.rename(
            adminClub,
            to: "Second Draft",
            context: context,
            localMemberID: "member-lena",
            localMemberName: "Lena"
        ))

        // An older owner client adopts "First Draft" and publishes v2 without an adoption receipt.
        let legacyOwnerV2 = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 6_100),
            authorMemberID: "member-alex",
            authorName: "Alex",
            clubMeta: MemberShareSnapshot.ClubMeta(
                name: "First Draft",
                createdAt: Date(timeIntervalSince1970: 1_000),
                cloudZoneName: "BookClub-Test",
                shareParticipantCount: 2,
                creatorMemberID: "member-alex",
                adminMemberIDs: ["member-lena"],
                removedMemberIDs: [],
                inviteURLString: nil,
                nameUpdatedAt: v2,
                adoptedNameProposal: nil
            )
        )
        try MemberShareSnapshotStore.merge(
            snapshots: [legacyOwnerV2],
            into: adminClub,
            context: context,
            localMemberID: "member-lena",
            now: Date.now.addingTimeInterval(10)
        )

        XCTAssertEqual(adminClub.name, "First Draft")
        XCTAssertEqual(adminClub.ownerPublishedNameUpdatedAt, v2)
        XCTAssertEqual(adminClub.pendingNameProposalName, "Second Draft", "Second draft is preserved for confirmation")
        XCTAssertNil(adminClub.pendingNameProposalBaseUpdatedAt, "Base is cleared so it does not auto-publish without confirmation")
    }

    func test_ownerIgnoresDelayedClubMetaMissingNameUpdatedAt() throws {
        let context = try makeContext()
        let ownerClub = makeClubWithAdminLena()
        context.insert(ownerClub)
        try context.save()

        XCTAssertTrue(try ClubAdminService.rename(
            ownerClub,
            to: "Owner New Name",
            context: context,
            localMemberID: "member-alex",
            localMemberName: "Alex"
        ))
        let ownerVersion = ownerClub.nameUpdatedAt

        // A delayed legacy owner snapshot arrives with a newer metadataUpdatedAt
        // but nil nameUpdatedAt (treated as .distantPast). It must not overwrite
        // the owner's newer name.
        let delayedLegacyOwner = MemberShareSnapshot(
            capturedAt: Date.now.addingTimeInterval(60),
            authorMemberID: "member-alex-old",
            authorName: "Alex",
            clubMeta: MemberShareSnapshot.ClubMeta(
                name: "Old Name",
                createdAt: Date(timeIntervalSince1970: 1_000),
                cloudZoneName: "BookClub-Test",
                shareParticipantCount: 2,
                creatorMemberID: "member-alex",
                adminMemberIDs: ["member-lena"],
                removedMemberIDs: [],
                metadataUpdatedAt: Date.now.addingTimeInterval(60),
                inviteURLString: nil,
                nameUpdatedAt: nil
            )
        )
        try MemberShareSnapshotStore.merge(
            snapshots: [delayedLegacyOwner],
            into: ownerClub,
            context: context,
            localMemberID: "member-alex",
            now: Date.now.addingTimeInterval(60)
        )

        XCTAssertEqual(ownerClub.name, "Owner New Name")
        XCTAssertEqual(ownerClub.nameUpdatedAt, ownerVersion)
    }

    func test_ownerNameSelectedByNameVersionIndependentlyOfMetadataClock() throws {
        let context = try makeContext()
        let v2 = Date(timeIntervalSince1970: 5_000)
        let v3 = Date(timeIntervalSince1970: 6_000)
        let club = makeClubWithAdminLena()
        club.ownerUserRecordName = "cloud-alex"
        club.name = "Version 2 Name"
        club.nameUpdatedAt = v2
        club.ownerPublishedNameUpdatedAt = v2
        context.insert(club)
        try context.save()

        // Snapshot A has newer metadataUpdatedAt but older nameUpdatedAt (v2).
        let newerMetaOlderName = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 7_000),
            authorMemberID: "member-alex-mac",
            authorName: "Alex",
            clubMeta: MemberShareSnapshot.ClubMeta(
                name: "Version 2 Name",
                createdAt: Date(timeIntervalSince1970: 1_000),
                cloudZoneName: "BookClub-Test",
                shareParticipantCount: 3,
                creatorMemberID: "member-alex",
                adminMemberIDs: ["member-lena"],
                removedMemberIDs: [],
                metadataUpdatedAt: Date(timeIntervalSince1970: 7_000),
                inviteURLString: nil,
                nameUpdatedAt: v2
            )
        )
        // Snapshot B has older metadataUpdatedAt but newer nameUpdatedAt (v3).
        let olderMetaNewerName = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 6_500),
            authorMemberID: "member-alex-phone",
            authorName: "Alex",
            clubMeta: MemberShareSnapshot.ClubMeta(
                name: "Version 3 Name",
                createdAt: Date(timeIntervalSince1970: 1_000),
                cloudZoneName: "BookClub-Test",
                shareParticipantCount: 2,
                creatorMemberID: "member-alex",
                adminMemberIDs: ["member-lena"],
                removedMemberIDs: [],
                metadataUpdatedAt: Date(timeIntervalSince1970: 6_500),
                inviteURLString: nil,
                nameUpdatedAt: v3
            )
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [newerMetaOlderName, olderMetaNewerName],
            into: club,
            context: context,
            localMemberID: "member-lena",
            now: Date(timeIntervalSince1970: 7_100)
        )

        XCTAssertEqual(club.name, "Version 3 Name")
        XCTAssertEqual(club.ownerPublishedNameUpdatedAt, v3)
        XCTAssertEqual(club.shareParticipantCount, 3, "Non-name ClubMeta fields still come from the latest metadataUpdatedAt snapshot")
    }

    func test_preUpgradeAdminRenameStillEmitsLegacyProposalBeforeFirstPostUpgradeMerge() throws {
        let context = try makeContext()
        let adminClub = makeClubWithAdminLena()
        adminClub.ownerUserRecordName = "cloud-alex"
        adminClub.name = "Pre-Upgrade Rename"
        adminClub.nameUpdatedAt = Date(timeIntervalSince1970: 5_500)
        adminClub.ownerPublishedNameUpdatedAt = nil
        context.insert(adminClub)
        try context.save()

        let snapshot = MemberShareSnapshotStore.snapshot(
            from: adminClub,
            context: context,
            authorMemberID: "member-lena",
            authorName: "Lena",
            includeClubMeta: false
        )
        XCTAssertEqual(snapshot.nameProposal?.name, "Pre-Upgrade Rename")
        XCTAssertEqual(snapshot.nameProposal?.updatedAt, Date(timeIntervalSince1970: 5_500))
        XCTAssertNil(snapshot.nameProposal?.baseNameUpdatedAt)
    }

    func test_nonAdminNameProposalIsIgnored() throws {
        let context = try makeContext()
        let club = BookClub(name: "Sunday Pages")
        club.cloudZoneName = "BookClub-Test"
        club.ownerUserRecordName = "owner-record"
        club.shareIsActive = true
        context.insert(club)
        try context.save()

        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            clubMeta: MemberShareSnapshot.ClubMeta(
                name: "Sunday Pages",
                createdAt: Date(timeIntervalSince1970: 1_000),
                cloudZoneName: "BookClub-Test",
                shareParticipantCount: 2,
                creatorMemberID: "member-alex",
                adminMemberIDs: [],
                removedMemberIDs: [],
                inviteURLString: nil,
                nameUpdatedAt: nil
            )
        )

        // Sam is a regular member, not in adminMemberIDs.
        let sneaky = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 6_000),
            authorMemberID: "member-sam",
            authorName: "Sam",
            nameProposal: MemberShareSnapshot.NameProposal(
                name: "Sam's Pages",
                updatedAt: Date(timeIntervalSince1970: 5_999),
                proposerMemberID: "member-sam"
            )
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [owner, sneaky],
            into: club,
            context: context,
            localMemberID: "member-eve"
        )

        XCTAssertEqual(club.name, "Sunday Pages", "Non-admin members should not be able to rename via nameProposal")
    }

    func test_legacyInviteURLIsNotPropagatedThroughClubMeta() throws {
        let context = try makeContext()
        let club = BookClub(name: "Sunday Pages")
        club.cloudZoneName = "BookClub-Test"
        club.ownerUserRecordName = "owner-record"
        club.shareIsActive = true
        context.insert(club)
        try context.save()

        let inviteURL = "https://www.icloud.com/share/0Aabcdef"
        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            clubMeta: MemberShareSnapshot.ClubMeta(
                name: "Sunday Pages",
                createdAt: Date(timeIntervalSince1970: 1_000),
                cloudZoneName: "BookClub-Test",
                shareParticipantCount: 2,
                creatorMemberID: "member-alex",
                adminMemberIDs: ["member-lena"],
                removedMemberIDs: [],
                inviteURLString: inviteURL,
                nameUpdatedAt: nil
            )
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [owner],
            into: club,
            context: context,
            localMemberID: "member-lena"
        )

        XCTAssertTrue(club.inviteURLString.isEmpty, "Reusable legacy invite URLs must not propagate to member devices")
    }

    func test_coverDataCleanupRemovesPersistedImageBytes() throws {
        let context = try makeContext()
        let club = BookClub(name: "Local Cache Only")
        let submission = BookSubmission(title: "Cached Cover", coverURL: "https://example.com/cover.jpg")
        submission.coverData = Data([9, 8, 7])

        context.insert(club)
        context.insert(submission)
        club.addSubmission(submission)
        try context.save()

        XCTAssertTrue(CoverDataCleanup.clearPersistedCoverData(in: club))
        try context.save()

        XCTAssertNil(submission.coverData)
    }

    func test_snapshotBackfillsLegacyIDsBeforeExport() throws {
        let context = try makeContext()
        let club = BookClub(name: "Club")
        let submission = BookSubmission(title: "Legacy", submittedByMemberID: "alex")
        let prompt = DiscussionPrompt(question: "Why?")
        prompt.createdByMemberID = "alex"
        let meeting = ClubMeeting(title: "Discussion", hostMemberID: "alex")
        let poll = SelectionPoll(title: "Pick", candidates: [submission])
        poll.createdByMemberID = "alex"
        submission.selectionID = ""
        prompt.promptID = ""
        meeting.meetingID = ""
        poll.pollID = ""
        context.insert(club)
        context.insert(submission)
        context.insert(prompt)
        context.insert(meeting)
        context.insert(poll)
        submission.bookClub = club
        prompt.submission = submission
        meeting.bookClub = club
        poll.bookClub = club
        try context.save()

        let slice = MemberShareSnapshotStore.snapshot(
            from: club, context: context, authorMemberID: "alex", authorName: "Alex", includeClubMeta: true
        )

        let ids = [submission.selectionID, prompt.promptID, meeting.meetingID, poll.pollID]
        XCTAssertFalse(ids.contains(""))
        XCTAssertEqual(Set(ids).count, 4)
        XCTAssertEqual(slice.submissions.map(\.selectionID), [submission.selectionID])
        XCTAssertEqual(slice.prompts.map(\.promptID), [prompt.promptID])
        XCTAssertEqual(slice.prompts.map(\.submissionSelectionID), [submission.selectionID])
        XCTAssertEqual(slice.meetings.map(\.meetingID), [meeting.meetingID])
        XCTAssertEqual(slice.polls.map(\.pollID), [poll.pollID])
    }

    func test_perAuthorSnapshotIncludesPersistedClubChildrenViaContext() throws {
        let context = try makeContext()
        let club = BookClub(name: "Sunday Pages")
        let submission = BookSubmission(
            title: "Accelerando",
            author: "Charles Stross",
            submittedBy: "Alex",
            submittedByMemberID: "member-alex"
        )
        let meeting = ClubMeeting(title: "Accelerando Discussion", hostMemberID: "member-alex")
        let poll = SelectionPoll(title: "Next Pick", candidates: [submission])
        poll.createdByMemberID = "member-alex"

        context.insert(club)
        context.insert(submission)
        context.insert(meeting)
        context.insert(poll)
        submission.bookClub = club
        meeting.bookClub = club
        poll.bookClub = club
        try context.save()

        let slice = MemberShareSnapshotStore.snapshot(
            from: club,
            context: context,
            authorMemberID: "member-alex",
            authorName: "Alex",
            includeClubMeta: true
        )

        XCTAssertEqual(slice.submissions.map(\.title), ["Accelerando"])
        XCTAssertEqual(slice.meetings.map(\.title), ["Accelerando Discussion"])
        XCTAssertEqual(slice.polls.map(\.title), ["Next Pick"])
    }

    func test_mergeAppliesLatestSubmissionDetailsOverride() throws {
        let context = try makeContext()
        let club = BookClub(name: "Sunday Pages")
        club.cloudZoneName = "BookClub-DetailsOverride"
        club.ownerUserRecordName = "owner-record"
        club.shareIsActive = true
        context.insert(club)
        try context.save()

        let ownerSubmission = MemberShareSnapshot.SubmissionPayload(
            selectionID: "selection-piranesi",
            title: "Piranesi",
            author: "Susanna Clarke",
            isbn: "9781635575637",
            submittedBy: "Alex",
            submittedByMemberID: "member-alex",
            submittedAt: Date(timeIntervalSince1970: 1_100),
            initialStatusRaw: BookSubmissionStatus.proposed.rawValue,
            initialPickedAt: nil,
            initialCompletedAt: nil,
            bookDescription: "Original description.",
            publishedYear: 2020,
            coverURL: "https://example.com/old.jpg",
            externalProvider: "Open Library",
            externalID: "OL1"
        )
        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            submissions: [ownerSubmission]
        )
        let lena = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_100),
            authorMemberID: "member-lena",
            authorName: "Lena",
            detailsOverrides: [
                MemberShareSnapshot.SubmissionDetailsOverride(
                    submissionSelectionID: "selection-piranesi",
                    title: "Piranesi: Deluxe Edition",
                    author: "Susanna Clarke",
                    isbn: "9781635575637",
                    bookDescription: "Updated description.",
                    publishedYear: 2021,
                    coverURL: "https://example.com/new.jpg",
                    externalProvider: "Google Books",
                    externalID: "gb-1",
                    updatedAt: Date(timeIntervalSince1970: 2_050),
                    actorMemberID: "member-lena"
                )
            ]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [owner, lena],
            into: club,
            context: context,
            localMemberID: "member-lena"
        )

        let submissions = try context.fetch(FetchDescriptor<BookSubmission>())
        XCTAssertEqual(submissions.first?.title, "Piranesi: Deluxe Edition")
        XCTAssertEqual(submissions.first?.bookDescription, "Updated description.")
        XCTAssertEqual(submissions.first?.publishedYear, 2021)
        XCTAssertEqual(submissions.first?.coverURL, "https://example.com/new.jpg")
        XCTAssertEqual(submissions.first?.externalProvider, "Google Books")
    }

    func test_mergeDeletesSubmissionWithDeletionMarkerFromAnyMember() throws {
        let context = try makeContext()
        let club = BookClub(name: "Sunday Pages")
        club.cloudZoneName = "BookClub-DeletionMarker"
        club.ownerUserRecordName = "owner-record"
        club.shareIsActive = true
        context.insert(club)
        try context.save()

        let ownerSubmission = MemberShareSnapshot.SubmissionPayload(
            selectionID: "selection-annihilation",
            title: "Annihilation",
            author: "Jeff VanderMeer",
            isbn: "",
            submittedBy: "Alex",
            submittedByMemberID: "member-alex",
            submittedAt: Date(timeIntervalSince1970: 1_100),
            initialStatusRaw: BookSubmissionStatus.proposed.rawValue,
            initialPickedAt: nil,
            initialCompletedAt: nil,
            bookDescription: "",
            publishedYear: 2014,
            coverURL: "",
            externalProvider: "",
            externalID: ""
        )
        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            submissions: [ownerSubmission]
        )
        let lena = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_100),
            authorMemberID: "member-lena",
            authorName: "Lena",
            deletedSubmissions: [
                MemberShareSnapshot.SubmissionDeletion(
                    submissionSelectionID: "selection-annihilation",
                    deletedAt: Date(timeIntervalSince1970: 2_050),
                    actorMemberID: "member-lena"
                )
            ]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [owner, lena],
            into: club,
            context: context,
            localMemberID: "member-lena"
        )

        let submissions = try context.fetch(FetchDescriptor<BookSubmission>())
        XCTAssertTrue(submissions.isEmpty)
    }

    func test_nonCreatorPollClosureOverridePublishesPersistsAcrossRefreshAndPrunesOnRemoteConvergence() throws {
        let context = try makeContext()
        let zone = "BookClub-PollOverride-\(UUID().uuidString)"
        let club = try makeJoinedClub(zone: zone, in: context)

        let openPollPayload = MemberShareSnapshot.PollPayload(
            pollID: "poll-1",
            createdByMemberID: "member-alex",
            title: "Next Book",
            createdAt: Date(timeIntervalSince1970: 1_000),
            closesAt: nil,
            statusRaw: SelectionPollStatus.open.rawValue,
            isAnonymousResults: true,
            candidateIDsRaw: "sel-a,sel-b",
            winnerSubmissionID: ""
        )
        let alexOpenSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            polls: [openPollPayload]
        )

        // Initial merge on Lena's device imports Alex's open poll.
        try MemberShareSnapshotStore.merge(
            snapshots: [alexOpenSnapshot],
            into: club,
            context: context,
            localMemberID: "member-lena"
        )
        let poll = try XCTUnwrap(try context.fetch(FetchDescriptor<SelectionPoll>()).first)
        XCTAssertEqual(poll.status, .open)

        // Lena (non-creator) promotes winner and records a poll override.
        poll.status = .closed
        poll.winnerSubmissionID = "sel-a"
        SelectionPollCoordinator.recordPollOverride(
            poll,
            in: club,
            actorMemberID: "member-lena",
            updatedAt: Date(timeIntervalSince1970: 2_500)
        )

        let lenaSnapshot = MemberShareSnapshotStore.snapshot(
            from: club,
            context: context,
            authorMemberID: "member-lena",
            authorName: "Lena",
            includeClubMeta: false,
            capturedAt: Date(timeIntervalSince1970: 2_600)
        )
        XCTAssertTrue(lenaSnapshot.polls.isEmpty, "Non-creator should not emit canonical PollPayload")
        XCTAssertEqual(lenaSnapshot.pollOverrides?.count, 1)
        XCTAssertEqual(lenaSnapshot.pollOverrides?.first?.statusRaw, SelectionPollStatus.closed.rawValue)
        XCTAssertEqual(lenaSnapshot.pollOverrides?.first?.winnerSubmissionID, "sel-a")

        // Next refresh on Lena's device before Alex has converged: poll stays closed
        // and Lena's override is NOT pruned on self-echo.
        try MemberShareSnapshotStore.merge(
            snapshots: [alexOpenSnapshot, lenaSnapshot],
            into: club,
            context: context,
            localMemberID: "member-lena"
        )
        let refreshedPoll = try XCTUnwrap(try context.fetch(FetchDescriptor<SelectionPoll>()).first)
        XCTAssertEqual(refreshedPoll.status, .closed)
        XCTAssertEqual(refreshedPoll.winnerSubmissionID, "sel-a")
        XCTAssertEqual(club.pollOverrideLog.count, 1, "Must not prune on self-echo before canonical author converges")

        // A legacy canonical snapshot without a revision must NOT prune Lena's override.
        let alexLegacyClosedSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_900),
            authorMemberID: "member-alex",
            authorName: "Alex",
            polls: [
                MemberShareSnapshot.PollPayload(
                    pollID: "poll-1",
                    createdByMemberID: "member-alex",
                    title: "Next Book",
                    createdAt: Date(timeIntervalSince1970: 1_000),
                    closesAt: nil,
                    statusRaw: SelectionPollStatus.closed.rawValue,
                    isAnonymousResults: true,
                    candidateIDsRaw: "sel-a,sel-b",
                    winnerSubmissionID: "sel-a"
                )
            ]
        )
        try MemberShareSnapshotStore.merge(
            snapshots: [alexLegacyClosedSnapshot, lenaSnapshot],
            into: club,
            context: context,
            localMemberID: "member-lena"
        )
        XCTAssertEqual(club.pollOverrideLog.count, 1, "Must retain override when canonical poll has no revision")

        // Merge Lena's snapshot on Alex's device and publish Alex's response through
        // the production snapshot builder, then verify Lena prunes her override.
        let alexContext = try makeContext()
        let alexClub = try makeJoinedClub(zone: "BookClub-PollAlex-\(UUID().uuidString)", in: alexContext)
        try MemberShareSnapshotStore.merge(
            snapshots: [alexOpenSnapshot, lenaSnapshot],
            into: alexClub,
            context: alexContext,
            localMemberID: "member-alex"
        )
        let alexClosedSnapshot = MemberShareSnapshotStore.snapshot(
            from: alexClub,
            context: alexContext,
            authorMemberID: "member-alex",
            authorName: "Alex",
            includeClubMeta: false,
            capturedAt: Date(timeIntervalSince1970: 3_000)
        )
        XCTAssertEqual(alexClosedSnapshot.polls.first?.statusRaw, SelectionPollStatus.closed.rawValue)
        XCTAssertEqual(alexClosedSnapshot.polls.first?.winnerSubmissionID, "sel-a")
        XCTAssertEqual(alexClosedSnapshot.polls.first?.statusUpdatedAt, Date(timeIntervalSince1970: 2_500))
        XCTAssertEqual(alexClosedSnapshot.polls.first?.statusUpdatedByMemberID, "member-lena")

        try MemberShareSnapshotStore.merge(
            snapshots: [alexClosedSnapshot, lenaSnapshot],
            into: club,
            context: context,
            localMemberID: "member-lena"
        )
        XCTAssertTrue(club.pollOverrideLog.isEmpty, "Should prune once canonical poll acknowledges the revision")
    }

    func test_nonHostMeetingEditAndCompletionOverridesConvergeAndSanitizeMeetingDetails() throws {
        let context = try makeContext()
        let zone = "BookClub-MeetingOverride-\(UUID().uuidString)"
        let club = try makeJoinedClub(zone: zone, in: context)

        let originalDate = Date(timeIntervalSince1970: 5_000)
        let alexMeetingPayload = MemberShareSnapshot.MeetingPayload(
            meetingID: "meeting-1",
            title: "Initial Title",
            scheduledAt: originalDate,
            hostName: "Alex",
            hostMemberID: "member-alex",
            location: "Library",
            meetingURL: "https://example.com/original",
            reminderOffsetsRaw: "60, 1440,60,30",
            agenda: "Initial agenda",
            createdAt: Date(timeIntervalSince1970: 1_000),
            completedAt: nil,
            submissionSelectionID: nil
        )
        let alexInitialSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            meetings: [alexMeetingPayload]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [alexInitialSnapshot],
            into: club,
            context: context,
            localMemberID: "member-lena"
        )

        let meeting = try XCTUnwrap(try context.fetch(FetchDescriptor<ClubMeeting>()).first)
        XCTAssertEqual(meeting.reminderOffsetsRaw, "1440,60")
        let rescheduledDate = Date(timeIntervalSince1970: 6_000)
        let completedDate = Date(timeIntervalSince1970: 6_500)
        meeting.title = "Rescheduled Discussion"
        meeting.scheduledAt = rescheduledDate
        meeting.hostName = "Lena"
        meeting.location = "Coffee Shop"
        meeting.meetingURL = "javascript:alert(1)"
        meeting.reminderOffsetsRaw = "60"
        meeting.agenda = "Updated agenda"
        ClubMeetingEditor.recordDetailsOverride(
            meeting,
            in: club,
            actorMemberID: "member-lena",
            updatedAt: Date(timeIntervalSince1970: 2_500)
        )
        meeting.completedAt = completedDate
        ClubMeetingEditor.recordCompletionOverride(
            meeting,
            in: club,
            actorMemberID: "member-lena",
            updatedAt: Date(timeIntervalSince1970: 2_550)
        )

        let lenaSnapshot = MemberShareSnapshotStore.snapshot(
            from: club,
            context: context,
            authorMemberID: "member-lena",
            authorName: "Lena",
            includeClubMeta: false,
            capturedAt: Date(timeIntervalSince1970: 2_600)
        )
        XCTAssertTrue(lenaSnapshot.meetings.isEmpty, "Non-host should not emit canonical MeetingPayload")
        XCTAssertEqual(lenaSnapshot.meetingOverrides?.count, 1)

        // Verify a fresh peer receives both revisions and sanitizes the incoming meeting details.
        let peerContext = try makeContext()
        let peerClub = try makeJoinedClub(zone: "BookClub-MeetingPeer-\(UUID().uuidString)", in: peerContext)
        let remoteOverrideSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_600),
            authorMemberID: "member-lena",
            authorName: "Lena",
            meetingOverrides: [
                MemberShareSnapshot.MeetingOverride(
                    meetingID: "meeting-1",
                    title: "Rescheduled Discussion",
                    scheduledAt: rescheduledDate,
                    hostName: "Lena",
                    location: "Coffee Shop",
                    meetingURL: "javascript:alert(1)",
                    reminderOffsetsRaw: "0,30, 60,60",
                    agenda: "Updated agenda",
                    completedAt: completedDate,
                    updatedAt: Date(timeIntervalSince1970: 2_550),
                    actorMemberID: "member-lena",
                    detailsUpdatedAt: Date(timeIntervalSince1970: 2_500),
                    completionUpdatedAt: Date(timeIntervalSince1970: 2_550)
                )
            ]
        )
        XCTAssertEqual(remoteOverrideSnapshot.meetingOverrides?.first?.reminderOffsetsRaw, "0,30, 60,60")
        try MemberShareSnapshotStore.merge(
            snapshots: [alexInitialSnapshot, remoteOverrideSnapshot],
            into: peerClub,
            context: peerContext,
            localMemberID: "member-sam"
        )
        let peerMeeting = try XCTUnwrap(try peerContext.fetch(FetchDescriptor<ClubMeeting>()).first)
        XCTAssertEqual(peerMeeting.title, "Rescheduled Discussion")
        XCTAssertEqual(peerMeeting.scheduledAt, rescheduledDate)
        XCTAssertEqual(peerMeeting.hostName, "Lena")
        XCTAssertEqual(peerMeeting.location, "Coffee Shop")
        XCTAssertEqual(peerMeeting.meetingURL, "", "Unsafe meeting URLs in incoming overrides must be sanitized by the merger")
        XCTAssertEqual(peerMeeting.reminderOffsetsRaw, "60,0")
        XCTAssertEqual(peerMeeting.agenda, "Updated agenda")
        XCTAssertEqual(peerMeeting.completedAt, completedDate)

        // Merge with self-echo before host converges: edits persist, unsafe URL sanitized, override retained.
        try MemberShareSnapshotStore.merge(
            snapshots: [alexInitialSnapshot, lenaSnapshot],
            into: club,
            context: context,
            localMemberID: "member-lena"
        )
        let merged = try XCTUnwrap(try context.fetch(FetchDescriptor<ClubMeeting>()).first)
        XCTAssertEqual(merged.title, "Rescheduled Discussion")
        XCTAssertEqual(merged.scheduledAt, rescheduledDate)
        XCTAssertEqual(merged.hostName, "Lena")
        XCTAssertEqual(merged.location, "Coffee Shop")
        XCTAssertEqual(merged.meetingURL, "", "Unsafe meeting URLs in overrides must be sanitized")
        XCTAssertEqual(merged.reminderOffsetsRaw, "60")
        XCTAssertEqual(merged.agenda, "Updated agenda")
        XCTAssertEqual(merged.completedAt, completedDate)
        XCTAssertEqual(club.meetingOverrideLog.count, 1, "Must not prune on self-echo before host converges")

        // A newer remote override (e.g. host reopening the meeting at T2 > T1) wins and prunes Lena's older override.
        let alexReopenOverride = MemberShareSnapshot.MeetingOverride(
            meetingID: "meeting-1",
            title: "Rescheduled Discussion",
            scheduledAt: rescheduledDate,
            hostName: "Lena",
            location: "Coffee Shop",
            meetingURL: "https://example.com/valid",
            reminderOffsetsRaw: "60",
            agenda: "Updated agenda",
            completedAt: nil,
            updatedAt: Date(timeIntervalSince1970: 3_000),
            actorMemberID: "member-alex"
        )
        let alexReopenSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_100),
            authorMemberID: "member-alex",
            authorName: "Alex",
            meetings: [alexMeetingPayload],
            meetingOverrides: [alexReopenOverride]
        )
        try MemberShareSnapshotStore.merge(
            snapshots: [alexReopenSnapshot, lenaSnapshot],
            into: club,
            context: context,
            localMemberID: "member-lena"
        )
        let reopened = try XCTUnwrap(try context.fetch(FetchDescriptor<ClubMeeting>()).first)
        XCTAssertNil(reopened.completedAt)
        XCTAssertEqual(reopened.meetingURL, "https://example.com/valid")
        XCTAssertTrue(club.meetingOverrideLog.isEmpty, "Older local override should prune when superseded by a newer remote override")
    }

    func test_nonHostEditThenCompletionReachesOtherMembers() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-EditThenComplete-\(UUID().uuidString)", in: context)
        let alexSnapshot = makeAlexMeetingSnapshot()
        try MemberShareSnapshotStore.merge(
            snapshots: [alexSnapshot], into: club, context: context, localMemberID: "member-lena"
        )
        let meeting = try XCTUnwrap(try context.fetch(FetchDescriptor<ClubMeeting>()).first)

        meeting.title = "Rescheduled Discussion"
        try ClubMeetingEditor.saveDetailsEdit(
            meeting, in: club, context: context,
            actorMemberID: "member-lena", actorMemberName: "Lena",
            updatedAt: Date(timeIntervalSince1970: 2_500),
            scheduleReminders: { _, _ in }
        )
        meeting.completedAt = Date(timeIntervalSince1970: 6_500)
        try ClubMeetingEditor.saveCompletionToggle(
            meeting, in: club, context: context,
            actorMemberID: "member-lena", actorMemberName: "Lena",
            updatedAt: Date(timeIntervalSince1970: 2_550),
            scheduleReminders: { _, _ in }
        )
        let lenaSnapshot = MemberShareSnapshotStore.snapshot(
            from: club, context: context,
            authorMemberID: "member-lena", authorName: "Lena",
            includeClubMeta: false, capturedAt: Date(timeIntervalSince1970: 2_600)
        )

        // Sam receives Lena's app-produced snapshot, not a hand-built override.
        let peerContext = try makeContext()
        let peerClub = try makeJoinedClub(zone: "BookClub-EditThenCompletePeer-\(UUID().uuidString)", in: peerContext)
        try MemberShareSnapshotStore.merge(
            snapshots: [alexSnapshot, lenaSnapshot], into: peerClub, context: peerContext, localMemberID: "member-sam"
        )
        let peerMeeting = try XCTUnwrap(try peerContext.fetch(FetchDescriptor<ClubMeeting>()).first)
        XCTAssertEqual(peerMeeting.title, "Rescheduled Discussion", "Completing must not drop the earlier edit")
        XCTAssertEqual(peerMeeting.completedAt, Date(timeIntervalSince1970: 6_500))
    }

    func test_nonHostCompletionThenEditAndReopenReachOtherMembers() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-CompleteThenEdit-\(UUID().uuidString)", in: context)
        let alexSnapshot = makeAlexMeetingSnapshot()
        try MemberShareSnapshotStore.merge(
            snapshots: [alexSnapshot], into: club, context: context, localMemberID: "member-lena"
        )
        let meeting = try XCTUnwrap(try context.fetch(FetchDescriptor<ClubMeeting>()).first)

        meeting.completedAt = Date(timeIntervalSince1970: 6_500)
        try ClubMeetingEditor.saveCompletionToggle(
            meeting, in: club, context: context,
            actorMemberID: "member-lena", actorMemberName: "Lena",
            updatedAt: Date(timeIntervalSince1970: 2_500),
            scheduleReminders: { _, _ in }
        )
        meeting.title = "Rescheduled Discussion"
        try ClubMeetingEditor.saveDetailsEdit(
            meeting, in: club, context: context,
            actorMemberID: "member-lena", actorMemberName: "Lena",
            updatedAt: Date(timeIntervalSince1970: 2_550),
            scheduleReminders: { _, _ in }
        )
        let lenaSnapshot = MemberShareSnapshotStore.snapshot(
            from: club, context: context,
            authorMemberID: "member-lena", authorName: "Lena",
            includeClubMeta: false, capturedAt: Date(timeIntervalSince1970: 2_600)
        )

        let peerContext = try makeContext()
        let peerClub = try makeJoinedClub(zone: "BookClub-CompleteThenEditPeer-\(UUID().uuidString)", in: peerContext)
        try MemberShareSnapshotStore.merge(
            snapshots: [alexSnapshot, lenaSnapshot], into: peerClub, context: peerContext, localMemberID: "member-sam"
        )
        let completedPeer = try XCTUnwrap(try peerContext.fetch(FetchDescriptor<ClubMeeting>()).first)
        XCTAssertEqual(completedPeer.title, "Rescheduled Discussion", "Editing must not drop the earlier completion")
        XCTAssertEqual(completedPeer.completedAt, Date(timeIntervalSince1970: 6_500))

        // Reopening after completion must reach Sam and clear the completion.
        meeting.completedAt = nil
        try ClubMeetingEditor.saveCompletionToggle(
            meeting, in: club, context: context,
            actorMemberID: "member-lena", actorMemberName: "Lena",
            updatedAt: Date(timeIntervalSince1970: 2_700),
            scheduleReminders: { _, _ in }
        )
        let reopenSnapshot = MemberShareSnapshotStore.snapshot(
            from: club, context: context,
            authorMemberID: "member-lena", authorName: "Lena",
            includeClubMeta: false, capturedAt: Date(timeIntervalSince1970: 2_800)
        )
        try MemberShareSnapshotStore.merge(
            snapshots: [alexSnapshot, reopenSnapshot], into: peerClub, context: peerContext, localMemberID: "member-sam"
        )
        let reopenedPeer = try XCTUnwrap(try peerContext.fetch(FetchDescriptor<ClubMeeting>()).first)
        XCTAssertNil(reopenedPeer.completedAt, "Reopened meeting should show as open to other members")
        XCTAssertEqual(reopenedPeer.title, "Rescheduled Discussion")
    }

    func test_concurrentMeetingRescheduleAndCompletionMergeIndependently() throws {
        let context = try makeContext()
        let zone = "BookClub-MeetingConcurrent-\(UUID().uuidString)"
        let club = try makeJoinedClub(zone: zone, in: context)

        let originalDate = Date(timeIntervalSince1970: 5_000)
        let rescheduledDate = Date(timeIntervalSince1970: 6_000)
        let completedDate = Date(timeIntervalSince1970: 6_500)
        let hostSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            meetings: [
                MemberShareSnapshot.MeetingPayload(
                    meetingID: "meeting-1",
                    title: "Original Title",
                    scheduledAt: originalDate,
                    hostName: "Alex",
                    hostMemberID: "member-alex",
                    location: "Library",
                    meetingURL: "https://example.com/original",
                    reminderOffsetsRaw: "1440,60",
                    agenda: "Original agenda",
                    createdAt: Date(timeIntervalSince1970: 1_000),
                    completedAt: nil,
                    submissionSelectionID: nil
                )
            ]
        )
        let rescheduleOverride = MemberShareSnapshot.MeetingOverride(
            meetingID: "meeting-1",
            title: "Rescheduled Title",
            scheduledAt: rescheduledDate,
            hostName: "Lena",
            location: "Park",
            meetingURL: "https://example.com/new",
            reminderOffsetsRaw: "60",
            agenda: "New agenda",
            completedAt: nil,
            updatedAt: Date(timeIntervalSince1970: 2_500),
            actorMemberID: "member-lena",
            detailsUpdatedAt: Date(timeIntervalSince1970: 2_500),
            completionUpdatedAt: nil
        )
        // Sam completes the meeting later from a stale copy with old schedule/location.
        let completionOverride = MemberShareSnapshot.MeetingOverride(
            meetingID: "meeting-1",
            title: "Original Title",
            scheduledAt: originalDate,
            hostName: "Alex",
            location: "Library",
            meetingURL: "https://example.com/original",
            reminderOffsetsRaw: "1440,60",
            agenda: "Original agenda",
            completedAt: completedDate,
            updatedAt: Date(timeIntervalSince1970: 2_600),
            actorMemberID: "member-sam",
            detailsUpdatedAt: nil,
            completionUpdatedAt: Date(timeIntervalSince1970: 2_600)
        )
        let lenaSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_550),
            authorMemberID: "member-lena",
            authorName: "Lena",
            meetingOverrides: [rescheduleOverride]
        )
        let samSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_650),
            authorMemberID: "member-sam",
            authorName: "Sam",
            meetingOverrides: [completionOverride]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [hostSnapshot, lenaSnapshot, samSnapshot],
            into: club,
            context: context,
            localMemberID: "member-alex"
        )

        let merged = try XCTUnwrap(try context.fetch(FetchDescriptor<ClubMeeting>()).first)
        XCTAssertEqual(merged.title, "Rescheduled Title")
        XCTAssertEqual(merged.scheduledAt, rescheduledDate)
        XCTAssertEqual(merged.location, "Park")
        XCTAssertEqual(merged.agenda, "New agenda")
        XCTAssertEqual(merged.completedAt, completedDate)
    }

    func test_pollAndMeetingOverridesPruneAfterParentAuthorIsRemoved() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-RemovedOverrideParents-\(UUID().uuidString)", in: context)
        let (poll, meeting) = addPollAndMeeting(in: club, context: context, authorID: "member-alex")
        let alex = MemberShareSnapshotStore.snapshot(
            from: club, context: context, authorMemberID: "member-alex", authorName: "Alex", includeClubMeta: false
        )
        recordPollAndMeetingOverrides(poll, meeting, in: club, actorID: "member-lena")
        let lena = MemberShareSnapshotStore.snapshot(
            from: club, context: context, authorMemberID: "member-lena", authorName: "Lena", includeClubMeta: false
        )
        XCTAssertEqual(lena.pollOverrides?.map(\.pollID), [poll.pollID])
        XCTAssertEqual(lena.meetingOverrides?.first?.location, meeting.location)
        XCTAssertTrue(lena.polls.isEmpty)
        XCTAssertTrue(lena.meetings.isEmpty)

        // The bound host is temporarily missing. Retain both the parents and their local overrides.
        try MemberShareSnapshotStore.merge(
            snapshots: [lena], localSnapshot: lena, into: club, context: context,
            localMemberID: "member-lena", preservingMemberIDs: ["member-alex"],
            updateMeetingReminders: { _, _ in }
        )
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<SelectionPoll>()), 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<ClubMeeting>()), 1)
        XCTAssertEqual(club.pollOverrideLog.count, 1)
        XCTAssertEqual(club.meetingOverrideLog.count, 1)

        // Filtering the sole remote snapshot leaves no active snapshots.
        // A later remote echo from Lena must not bring the overrides back.
        club.removedMemberIDs = ["member-alex"]
        for snapshots in [[alex], [alex, lena]] {
            try MemberShareSnapshotStore.merge(
                snapshots: snapshots, localSnapshot: lena, into: club, context: context,
                localMemberID: "member-lena", updateMeetingReminders: { _, _ in }
            )
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<SelectionPoll>()), 0)
            XCTAssertEqual(try context.fetchCount(FetchDescriptor<ClubMeeting>()), 0)
            XCTAssertTrue(club.pollOverrideLog.isEmpty)
            XCTAssertTrue(club.meetingOverrideLog.isEmpty)
        }
        let nextExport = MemberShareSnapshotStore.snapshot(
            from: club, context: context, authorMemberID: "member-lena", authorName: "Lena", includeClubMeta: false
        )
        XCTAssertTrue((nextExport.pollOverrides ?? []).isEmpty)
        XCTAssertTrue((nextExport.meetingOverrides ?? []).isEmpty)
    }

    func test_pollAndMeetingOverridesSurviveWhenParentsExistOnlyInLocalSnapshot() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-LocalOverrideParents-\(UUID().uuidString)", in: context)
        let (poll, meeting) = addPollAndMeeting(in: club, context: context, authorID: "member-lena")
        recordPollAndMeetingOverrides(poll, meeting, in: club, actorID: "member-lena")
        let local = MemberShareSnapshotStore.snapshot(
            from: club, context: context, authorMemberID: "member-lena", authorName: "Lena", includeClubMeta: false
        )
        XCTAssertEqual(local.polls.map(\.pollID), [poll.pollID])
        XCTAssertEqual(local.meetings.map(\.meetingID), [meeting.meetingID])
        let owner = MemberShareSnapshot(authorMemberID: "member-owner", authorName: "Owner")

        try MemberShareSnapshotStore.merge(
            snapshots: [owner], localSnapshot: local, into: club, context: context,
            localMemberID: "member-lena", updateMeetingReminders: { _, _ in }
        )

        let nextExport = MemberShareSnapshotStore.snapshot(
            from: club, context: context, authorMemberID: "member-lena", authorName: "Lena", includeClubMeta: false
        )
        XCTAssertEqual(club.pollOverrideLog.count, 1)
        XCTAssertEqual(club.meetingOverrideLog.count, 1)
        XCTAssertEqual(nextExport.pollOverrides?.map(\.pollID), [poll.pollID])
        XCTAssertEqual(nextExport.meetingOverrides?.map(\.meetingID), [meeting.meetingID])

        // A newer remote override can supersede an edit even while the parent is unpublished.
        let remoteRevision = Date.now.addingTimeInterval(1)
        let ownerEdits = MemberShareSnapshot(
            authorMemberID: "member-owner",
            authorName: "Owner",
            pollOverrides: [MemberShareSnapshot.PollOverride(
                pollID: poll.pollID,
                statusRaw: SelectionPollStatus.closed.rawValue,
                winnerSubmissionID: "sel-b",
                updatedAt: remoteRevision,
                actorMemberID: "member-owner"
            )],
            meetingOverrides: [MemberShareSnapshot.MeetingOverride(
                meetingID: meeting.meetingID,
                title: "New Meeting Title",
                scheduledAt: meeting.scheduledAt,
                hostName: meeting.hostName,
                location: meeting.location,
                meetingURL: meeting.meetingURL,
                reminderOffsetsRaw: meeting.reminderOffsetsRaw,
                agenda: meeting.agenda,
                completedAt: nil,
                updatedAt: remoteRevision,
                actorMemberID: "member-owner",
                detailsUpdatedAt: remoteRevision
            )]
        )
        try MemberShareSnapshotStore.merge(
            snapshots: [ownerEdits], localSnapshot: local, into: club, context: context,
            localMemberID: "member-lena", updateMeetingReminders: { _, _ in }
        )
        XCTAssertTrue(club.pollOverrideLog.isEmpty)
        XCTAssertTrue(club.meetingOverrideLog.isEmpty)
    }

    func test_pollAndMeetingOverridesUseCurrentLogsAlongsideLocalSnapshot() throws {
        let context = try makeContext()
        let zone = "BookClub-LocalOverrideSource-\(UUID().uuidString)"
        let club = try makeJoinedClub(zone: zone, in: context)
        let (poll, meeting) = addPollAndMeeting(in: club, context: context, authorID: "member-alex")
        let now = Date.now
        let remote = MemberShareSnapshotStore.snapshot(
            from: club, context: context, authorMemberID: "member-alex", authorName: "Alex",
            includeClubMeta: false, capturedAt: now
        )
        let pollEdit = PollOverrideEntry(
            pollID: poll.pollID, statusRaw: SelectionPollStatus.closed.rawValue,
            winnerSubmissionID: "sel-b", updatedAt: now, actorMemberID: "member-lena"
        )
        let meetingEdit = MeetingOverrideEntry(
            meetingID: meeting.meetingID, title: "Updated meeting", scheduledAt: meeting.scheduledAt,
            hostName: meeting.hostName, location: meeting.location, meetingURL: meeting.meetingURL,
            reminderOffsetsRaw: meeting.reminderOffsetsRaw, agenda: meeting.agenda, completedAt: now,
            updatedAt: now, actorMemberID: "member-lena", detailsUpdatedAt: now, completionUpdatedAt: now
        )
        club.recordPollOverride(pollEdit)
        club.recordMeetingOverride(meetingEdit)
        let local = MemberShareSnapshotStore.snapshot(
            from: club, context: context, authorMemberID: "member-lena", authorName: "Lena",
            includeClubMeta: false, capturedAt: now
        )
        XCTAssertEqual(local.pollOverrides?.count, 1)
        XCTAssertEqual(local.meetingOverrides?.count, 1)

        // A captured overlay can outlive its pending edits. Its copies cannot replay those edits.
        PollOverrideStore.clear(forZone: zone)
        MeetingOverrideStore.clear(forZone: zone)
        try MemberShareSnapshotStore.merge(
            snapshots: [remote], localSnapshot: local, into: club, context: context,
            localMemberID: "member-lena", now: now, updateMeetingReminders: { _, _ in }
        )
        XCTAssertEqual(poll.status, .open)
        XCTAssertEqual(meeting.title, "Book Discussion")
        XCTAssertNil(meeting.completedAt)

        // With the edits pending, evaluate the one source in the logs even if the overlay also contains them.
        club.recordPollOverride(pollEdit)
        club.recordMeetingOverride(meetingEdit)
        try MemberShareSnapshotStore.merge(
            snapshots: [remote], localSnapshot: local, into: club, context: context,
            localMemberID: "member-lena", now: now, updateMeetingReminders: { _, _ in }
        )
        XCTAssertEqual(poll.winnerSubmissionID, "sel-b")
        XCTAssertEqual(meeting.title, "Updated meeting")
        XCTAssertEqual(meeting.completedAt, now)
        XCTAssertEqual(club.pollOverrideLog, [pollEdit])
        XCTAssertEqual(club.meetingOverrideLog, [meetingEdit])
    }

    func test_equalRevisionPollCanonicalAndOverrideValuesHaveTheSameOrder() throws {
        let now = Date.now
        let authorID = "member-alex"
        let closed = SelectionPollStatus.closed.rawValue
        let expectedWinner = "sel-b"
        func canonicalSnapshot(winner: String) -> MemberShareSnapshot {
            MemberShareSnapshot(
                capturedAt: now, authorMemberID: authorID, authorName: "Alex",
                polls: [MemberShareSnapshot.PollPayload(
                    pollID: "poll-1", createdByMemberID: authorID, title: "Next Book", createdAt: now,
                    closesAt: nil, statusRaw: closed, isAnonymousResults: true, candidateIDsRaw: "sel-a,sel-b",
                    winnerSubmissionID: winner, statusUpdatedAt: now, statusUpdatedByMemberID: authorID
                )]
            )
        }
        let lower = canonicalSnapshot(winner: "sel-a")
        let higher = canonicalSnapshot(winner: expectedWinner)
        let overrides = MemberShareSnapshot(
            capturedAt: now, authorMemberID: authorID, authorName: "Alex",
            pollOverrides: [expectedWinner, "sel-a"].map { winner in
                MemberShareSnapshot.PollOverride(
                    pollID: "poll-1", statusRaw: closed, winnerSubmissionID: winner,
                    updatedAt: now, actorMemberID: authorID
                )
            }
        )
        for sequence in [[[lower], [higher]], [[higher], [lower]], [[lower, overrides]]] {
            let context = try makeContext()
            let club = try makeJoinedClub(zone: "BookClub-PollTie-\(UUID().uuidString)", in: context)
            for snapshots in sequence {
                try MemberShareSnapshotStore.merge(
                    snapshots: snapshots,
                    into: club, context: context, localMemberID: "member-lena", now: now,
                    updateMeetingReminders: { _, _ in }
                )
            }
            let poll = try XCTUnwrap(try context.fetch(FetchDescriptor<SelectionPoll>()).first)
            XCTAssertEqual(poll.winnerSubmissionID, expectedWinner)
            XCTAssertEqual(poll.statusUpdatedAt, now)
            XCTAssertEqual(poll.statusUpdatedByMemberID, authorID)
        }
    }

    private func addPollAndMeeting(
        in club: BookClub, context: ModelContext, authorID: String
    ) -> (SelectionPoll, ClubMeeting) {
        let poll = SelectionPoll(title: "Next Book")
        poll.createdByMemberID = authorID
        poll.candidateIDs = ["sel-a", "sel-b"]
        let meeting = ClubMeeting(
            title: "Book Discussion", hostName: "Host", hostMemberID: authorID,
            location: "Private home address", meetingURL: "https://example.com/private", agenda: "Book discussion"
        )
        context.insert(poll)
        context.insert(meeting)
        club.addSelectionPoll(poll)
        club.addMeeting(meeting)
        return (poll, meeting)
    }

    private func recordPollAndMeetingOverrides(
        _ poll: SelectionPoll, _ meeting: ClubMeeting, in club: BookClub, actorID: String
    ) {
        poll.status = .closed
        poll.winnerSubmissionID = "sel-a"
        SelectionPollCoordinator.recordPollOverride(poll, in: club, actorMemberID: actorID)
        ClubMeetingEditor.recordDetailsOverride(meeting, in: club, actorMemberID: actorID)
    }

    func test_staleOfflineOverrideDoesNotOverwriteNewerCanonicalRevision() throws {
        let context = try makeContext()
        let zone = "BookClub-StaleRevision-\(UUID().uuidString)"
        let club = try makeJoinedClub(zone: zone, in: context)

        // Host already published a newer canonical edit at T2 and pruned their local override.
        let hostCanonicalSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            polls: [
                MemberShareSnapshot.PollPayload(
                    pollID: "poll-1",
                    createdByMemberID: "member-alex",
                    title: "Next Book",
                    createdAt: Date(timeIntervalSince1970: 1_000),
                    closesAt: nil,
                    statusRaw: SelectionPollStatus.closed.rawValue,
                    isAnonymousResults: true,
                    candidateIDsRaw: "sel-a,sel-b",
                    winnerSubmissionID: "sel-b",
                    statusUpdatedAt: Date(timeIntervalSince1970: 2_900),
                    statusUpdatedByMemberID: "member-alex"
                )
            ],
            meetings: [
                MemberShareSnapshot.MeetingPayload(
                    meetingID: "meeting-1",
                    title: "Host Newer Title",
                    scheduledAt: Date(timeIntervalSince1970: 7_000),
                    hostName: "Alex",
                    hostMemberID: "member-alex",
                    location: "New Venue",
                    meetingURL: "https://example.com/host",
                    reminderOffsetsRaw: "60",
                    agenda: "Host agenda",
                    createdAt: Date(timeIntervalSince1970: 1_000),
                    completedAt: nil,
                    submissionSelectionID: nil,
                    detailsUpdatedAt: Date(timeIntervalSince1970: 2_900),
                    detailsUpdatedByMemberID: "member-alex",
                    completionUpdatedAt: Date(timeIntervalSince1970: 2_900),
                    completionUpdatedByMemberID: "member-alex"
                )
            ]
        )

        // Lena comes back online with older T1 overrides.
        let staleLenaSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_100),
            authorMemberID: "member-lena",
            authorName: "Lena",
            pollOverrides: [
                MemberShareSnapshot.PollOverride(
                    pollID: "poll-1",
                    statusRaw: SelectionPollStatus.closed.rawValue,
                    winnerSubmissionID: "sel-a",
                    updatedAt: Date(timeIntervalSince1970: 2_100),
                    actorMemberID: "member-lena"
                )
            ],
            meetingOverrides: [
                MemberShareSnapshot.MeetingOverride(
                    meetingID: "meeting-1",
                    title: "Stale Offline Title",
                    scheduledAt: Date(timeIntervalSince1970: 5_000),
                    hostName: "Lena",
                    location: "Old Venue",
                    meetingURL: "https://example.com/stale",
                    reminderOffsetsRaw: "1440",
                    agenda: "Stale agenda",
                    completedAt: Date(timeIntervalSince1970: 5_500),
                    updatedAt: Date(timeIntervalSince1970: 2_100),
                    actorMemberID: "member-lena",
                    detailsUpdatedAt: Date(timeIntervalSince1970: 2_100),
                    completionUpdatedAt: Date(timeIntervalSince1970: 2_100)
                )
            ]
        )
        club.recordPollOverride(
            PollOverrideEntry(
                pollID: "poll-1",
                statusRaw: SelectionPollStatus.closed.rawValue,
                winnerSubmissionID: "sel-a",
                updatedAt: Date(timeIntervalSince1970: 2_100),
                actorMemberID: "member-lena"
            )
        )
        club.recordMeetingOverride(
            MeetingOverrideEntry(
                meetingID: "meeting-1",
                title: "Stale Offline Title",
                scheduledAt: Date(timeIntervalSince1970: 5_000),
                hostName: "Lena",
                location: "Old Venue",
                meetingURL: "https://example.com/stale",
                reminderOffsetsRaw: "1440",
                agenda: "Stale agenda",
                completedAt: Date(timeIntervalSince1970: 5_500),
                updatedAt: Date(timeIntervalSince1970: 2_100),
                actorMemberID: "member-lena",
                detailsUpdatedAt: Date(timeIntervalSince1970: 2_100),
                completionUpdatedAt: Date(timeIntervalSince1970: 2_100)
            )
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [hostCanonicalSnapshot, staleLenaSnapshot],
            into: club,
            context: context,
            localMemberID: "member-lena"
        )

        let poll = try XCTUnwrap(try context.fetch(FetchDescriptor<SelectionPoll>()).first)
        XCTAssertEqual(poll.winnerSubmissionID, "sel-b")
        let meeting = try XCTUnwrap(try context.fetch(FetchDescriptor<ClubMeeting>()).first)
        XCTAssertEqual(meeting.title, "Host Newer Title")
        XCTAssertNil(meeting.completedAt)
        XCTAssertTrue(club.pollOverrideLog.isEmpty, "Stale poll override should prune against newer canonical revision")
        XCTAssertTrue(club.meetingOverrideLog.isEmpty, "Stale meeting override should prune against newer canonical revision")
    }

    func test_equalTimestampOverridesResolveDeterministicallyRegardlessOfSnapshotOrder() throws {
        let sameTimestamp = Date(timeIntervalSince1970: 2_500)
        let hostSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            polls: [
                MemberShareSnapshot.PollPayload(
                    pollID: "poll-1",
                    createdByMemberID: "member-alex",
                    title: "Next Book",
                    createdAt: Date(timeIntervalSince1970: 1_000),
                    closesAt: nil,
                    statusRaw: SelectionPollStatus.open.rawValue,
                    isAnonymousResults: true,
                    candidateIDsRaw: "sel-a,sel-b",
                    winnerSubmissionID: ""
                )
            ],
            meetings: [emptyMeetingPayload(meetingID: "meeting-1", title: "Original")]
        )
        let memberASnapshot = MemberShareSnapshot(
            capturedAt: sameTimestamp,
            authorMemberID: "member-a",
            authorName: "A",
            pollOverrides: [
                MemberShareSnapshot.PollOverride(
                    pollID: "poll-1",
                    statusRaw: SelectionPollStatus.closed.rawValue,
                    winnerSubmissionID: "sel-a",
                    updatedAt: sameTimestamp,
                    actorMemberID: "member-a"
                )
            ],
            meetingOverrides: [
                MemberShareSnapshot.MeetingOverride(
                    meetingID: "meeting-1",
                    title: "Title A",
                    scheduledAt: Date(timeIntervalSince1970: 6_000),
                    hostName: "A",
                    location: "Loc A",
                    meetingURL: "",
                    reminderOffsetsRaw: "60",
                    agenda: "",
                    completedAt: nil,
                    updatedAt: sameTimestamp,
                    actorMemberID: "member-a",
                    detailsUpdatedAt: sameTimestamp,
                    completionUpdatedAt: nil
                )
            ]
        )
        let memberZSnapshot = MemberShareSnapshot(
            capturedAt: sameTimestamp,
            authorMemberID: "member-z",
            authorName: "Z",
            pollOverrides: [
                MemberShareSnapshot.PollOverride(
                    pollID: "poll-1",
                    statusRaw: SelectionPollStatus.closed.rawValue,
                    winnerSubmissionID: "sel-b",
                    updatedAt: sameTimestamp,
                    actorMemberID: "member-z"
                )
            ],
            meetingOverrides: [
                MemberShareSnapshot.MeetingOverride(
                    meetingID: "meeting-1",
                    title: "Title Z",
                    scheduledAt: Date(timeIntervalSince1970: 6_000),
                    hostName: "Z",
                    location: "Loc Z",
                    meetingURL: "",
                    reminderOffsetsRaw: "60",
                    agenda: "",
                    completedAt: nil,
                    updatedAt: sameTimestamp,
                    actorMemberID: "member-z",
                    detailsUpdatedAt: sameTimestamp,
                    completionUpdatedAt: nil
                )
            ]
        )

        let context1 = try makeContext()
        let club1 = try makeJoinedClub(zone: "BookClub-Order1-\(UUID().uuidString)", in: context1)
        try MemberShareSnapshotStore.merge(
            snapshots: [hostSnapshot, memberASnapshot, memberZSnapshot],
            into: club1,
            context: context1,
            localMemberID: "member-alex"
        )

        let context2 = try makeContext()
        let club2 = try makeJoinedClub(zone: "BookClub-Order2-\(UUID().uuidString)", in: context2)
        try MemberShareSnapshotStore.merge(
            snapshots: [hostSnapshot, memberZSnapshot, memberASnapshot],
            into: club2,
            context: context2,
            localMemberID: "member-alex"
        )

        let poll1 = try XCTUnwrap(try context1.fetch(FetchDescriptor<SelectionPoll>()).first)
        let poll2 = try XCTUnwrap(try context2.fetch(FetchDescriptor<SelectionPoll>()).first)
        XCTAssertEqual(poll1.winnerSubmissionID, "sel-b")
        XCTAssertEqual(poll1.winnerSubmissionID, poll2.winnerSubmissionID)

        let meeting1 = try XCTUnwrap(try context1.fetch(FetchDescriptor<ClubMeeting>()).first)
        let meeting2 = try XCTUnwrap(try context2.fetch(FetchDescriptor<ClubMeeting>()).first)
        XCTAssertEqual(meeting1.title, "Title Z")
        XCTAssertEqual(meeting1.title, meeting2.title)
    }

    func test_ignoresFutureDatedAndInvalidCandidateOverrides() throws {
        let context = try makeContext()
        let zone = "BookClub-InvalidOverrides-\(UUID().uuidString)"
        let club = try makeJoinedClub(zone: zone, in: context)

        let mergeNow = Date(timeIntervalSince1970: 10_000)
        let farFuture = mergeNow.addingTimeInterval(3_600)

        let hostSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 9_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            polls: [
                MemberShareSnapshot.PollPayload(
                    pollID: "poll-1",
                    createdByMemberID: "member-alex",
                    title: "Next Book",
                    createdAt: Date(timeIntervalSince1970: 1_000),
                    closesAt: nil,
                    statusRaw: SelectionPollStatus.open.rawValue,
                    isAnonymousResults: true,
                    candidateIDsRaw: "sel-a,sel-b",
                    winnerSubmissionID: "",
                    statusUpdatedAt: farFuture,
                    statusUpdatedByMemberID: "member-alex"
                )
            ],
            meetings: [
                MemberShareSnapshot.MeetingPayload(
                    meetingID: "meeting-1",
                    title: "Original",
                    scheduledAt: Date(timeIntervalSince1970: 8_000),
                    hostName: "Alex",
                    hostMemberID: "member-alex",
                    location: "Library",
                    meetingURL: "",
                    reminderOffsetsRaw: "60",
                    agenda: "",
                    createdAt: Date(timeIntervalSince1970: 1_000),
                    completedAt: nil,
                    submissionSelectionID: nil,
                    detailsUpdatedAt: farFuture,
                    detailsUpdatedByMemberID: "member-alex"
                )
            ]
        )

        let validLenaSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 9_500),
            authorMemberID: "member-lena",
            authorName: "Lena",
            pollOverrides: [
                MemberShareSnapshot.PollOverride(
                    pollID: "poll-1",
                    statusRaw: SelectionPollStatus.closed.rawValue,
                    winnerSubmissionID: "sel-a",
                    updatedAt: Date(timeIntervalSince1970: 9_400),
                    actorMemberID: "member-lena"
                )
            ],
            meetingOverrides: [
                MemberShareSnapshot.MeetingOverride(
                    meetingID: "meeting-1",
                    title: "Valid Edit",
                    scheduledAt: Date(timeIntervalSince1970: 8_500),
                    hostName: "Lena",
                    location: "Cafe",
                    meetingURL: "",
                    reminderOffsetsRaw: "60",
                    agenda: "",
                    completedAt: nil,
                    updatedAt: Date(timeIntervalSince1970: 9_400),
                    actorMemberID: "member-lena",
                    detailsUpdatedAt: Date(timeIntervalSince1970: 9_400),
                    completionUpdatedAt: nil
                )
            ]
        )
        let badSamSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 9_600),
            authorMemberID: "member-sam",
            authorName: "Sam",
            pollOverrides: [
                MemberShareSnapshot.PollOverride(
                    pollID: "poll-1",
                    statusRaw: SelectionPollStatus.closed.rawValue,
                    winnerSubmissionID: "not-a-candidate",
                    updatedAt: Date(timeIntervalSince1970: 9_550),
                    actorMemberID: "member-sam"
                )
            ],
            meetingOverrides: [
                MemberShareSnapshot.MeetingOverride(
                    meetingID: "meeting-1",
                    title: "Far Future Title",
                    scheduledAt: Date(timeIntervalSince1970: 9_999),
                    hostName: "Sam",
                    location: "Future",
                    meetingURL: "",
                    reminderOffsetsRaw: "60",
                    agenda: "",
                    completedAt: nil,
                    updatedAt: farFuture,
                    actorMemberID: "member-sam",
                    detailsUpdatedAt: farFuture,
                    completionUpdatedAt: nil
                )
            ]
        )

        club.recordPollOverride(
            PollOverrideEntry(
                pollID: "poll-1",
                statusRaw: SelectionPollStatus.closed.rawValue,
                winnerSubmissionID: "sel-a",
                updatedAt: Date(timeIntervalSince1970: 9_400),
                actorMemberID: "member-lena"
            )
        )
        club.recordMeetingOverride(
            MeetingOverrideEntry(
                meetingID: "meeting-1",
                title: "Valid Edit",
                scheduledAt: Date(timeIntervalSince1970: 8_500),
                hostName: "Lena",
                location: "Cafe",
                meetingURL: "",
                reminderOffsetsRaw: "60",
                agenda: "",
                completedAt: nil,
                updatedAt: Date(timeIntervalSince1970: 9_400),
                actorMemberID: "member-lena",
                detailsUpdatedAt: Date(timeIntervalSince1970: 9_400),
                completionUpdatedAt: nil
            )
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [hostSnapshot, validLenaSnapshot, badSamSnapshot],
            into: club,
            context: context,
            localMemberID: "member-lena",
            now: mergeNow
        )

        let poll = try XCTUnwrap(try context.fetch(FetchDescriptor<SelectionPoll>()).first)
        XCTAssertEqual(poll.status, .closed)
        XCTAssertEqual(poll.winnerSubmissionID, "sel-a")
        let meeting = try XCTUnwrap(try context.fetch(FetchDescriptor<ClubMeeting>()).first)
        XCTAssertEqual(meeting.title, "Valid Edit")
        XCTAssertEqual(club.pollOverrideLog.count, 1, "Invalid candidate and far-future canonical revisions must not prune valid poll override")
        XCTAssertEqual(club.meetingOverrideLog.count, 1, "Far-future overrides and canonical revisions must not prune valid meeting override")
    }

    func test_refreshWithOlderCanonicalAndAbsentOverrideAuthorPreservesAcceptedOverride() throws {
        let context = try makeContext()
        let zone = "BookClub-AbsentOverrideAuthor-\(UUID().uuidString)"
        let club = try makeJoinedClub(zone: zone, in: context)

        let olderHostSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            polls: [
                MemberShareSnapshot.PollPayload(
                    pollID: "poll-1",
                    createdByMemberID: "member-alex",
                    title: "Next Book",
                    createdAt: Date(timeIntervalSince1970: 1_000),
                    closesAt: nil,
                    statusRaw: SelectionPollStatus.open.rawValue,
                    isAnonymousResults: true,
                    candidateIDsRaw: "sel-a,sel-b",
                    winnerSubmissionID: ""
                )
            ],
            meetings: [
                MemberShareSnapshot.MeetingPayload(
                    meetingID: "meeting-1",
                    title: "Original Title",
                    scheduledAt: Date(timeIntervalSince1970: 5_000),
                    hostName: "Alex",
                    hostMemberID: "member-alex",
                    location: "Library",
                    meetingURL: "https://example.com/old",
                    reminderOffsetsRaw: "1440",
                    agenda: "Old agenda",
                    createdAt: Date(timeIntervalSince1970: 1_000),
                    completedAt: nil,
                    submissionSelectionID: nil
                )
            ]
        )
        let completedAt = Date(timeIntervalSince1970: 6_500)
        let lenaOverrideSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_600),
            authorMemberID: "member-lena",
            authorName: "Lena",
            pollOverrides: [
                MemberShareSnapshot.PollOverride(
                    pollID: "poll-1",
                    statusRaw: SelectionPollStatus.closed.rawValue,
                    winnerSubmissionID: "sel-a",
                    updatedAt: Date(timeIntervalSince1970: 2_500),
                    actorMemberID: "member-lena"
                )
            ],
            meetingOverrides: [
                MemberShareSnapshot.MeetingOverride(
                    meetingID: "meeting-1",
                    title: "Updated Title",
                    scheduledAt: Date(timeIntervalSince1970: 6_000),
                    hostName: "Lena",
                    location: "Cafe",
                    meetingURL: "https://example.com/new",
                    reminderOffsetsRaw: "60",
                    agenda: "New agenda",
                    completedAt: completedAt,
                    updatedAt: Date(timeIntervalSince1970: 2_550),
                    actorMemberID: "member-lena",
                    detailsUpdatedAt: Date(timeIntervalSince1970: 2_500),
                    completionUpdatedAt: Date(timeIntervalSince1970: 2_550)
                )
            ]
        )

        // First merge accepts Lena's overrides on Sam's device.
        try MemberShareSnapshotStore.merge(
            snapshots: [olderHostSnapshot, lenaOverrideSnapshot],
            into: club,
            context: context,
            localMemberID: "member-sam"
        )

        // Subsequent refresh has only Alex's older canonical payload; Lena's snapshot is absent.
        try MemberShareSnapshotStore.merge(
            snapshots: [olderHostSnapshot],
            into: club,
            context: context,
            localMemberID: "member-sam"
        )

        let poll = try XCTUnwrap(try context.fetch(FetchDescriptor<SelectionPoll>()).first)
        XCTAssertEqual(poll.status, .closed)
        XCTAssertEqual(poll.winnerSubmissionID, "sel-a")
        let meeting = try XCTUnwrap(try context.fetch(FetchDescriptor<ClubMeeting>()).first)
        XCTAssertEqual(meeting.title, "Updated Title")
        XCTAssertEqual(meeting.location, "Cafe")
        XCTAssertEqual(meeting.completedAt, completedAt)
    }

    func test_saveFailureRollsBackMeetingOverridesAndDeletionTombstone() throws {
        enum SimulatedSaveError: Error { case diskFull }

        let context = try makeContext()
        let zone = "BookClub-SaveFailureRollback-\(UUID().uuidString)"
        let club = try makeJoinedClub(zone: zone, in: context)

        let meeting = ClubMeeting(title: "Original Meeting")
        context.insert(meeting)
        club.addMeeting(meeting)

        let submission = BookSubmission(
            title: "Piranesi",
            externalProvider: BookMetadataProvider.goodreads.rawValue,
            externalID: "50202953"
        )
        context.insert(submission)
        club.addSubmission(submission)
        try context.save()

        meeting.title = "Edited Meeting"
        var detailsSaveAttempts = 0
        XCTAssertThrowsError(
            try ClubMeetingEditor.saveDetailsEdit(
                meeting,
                in: club,
                context: context,
                actorMemberID: "member-lena",
                actorMemberName: "Lena",
                save: {
                    detailsSaveAttempts += 1
                    throw SimulatedSaveError.diskFull
                },
                scheduleReminders: { _, _ in }
            )
        ) { error in
            XCTAssertTrue(error is SimulatedSaveError)
        }
        XCTAssertEqual(detailsSaveAttempts, 1)
        XCTAssertTrue(club.meetingOverrideLog.isEmpty)
        XCTAssertNil(meeting.detailsUpdatedAt)
        XCTAssertEqual(meeting.title, "Original Meeting", "Failed save must roll back pending meeting edit")

        meeting.completedAt = .now
        var completionSaveAttempts = 0
        XCTAssertThrowsError(
            try ClubMeetingEditor.saveCompletionToggle(
                meeting,
                in: club,
                context: context,
                actorMemberID: "member-lena",
                actorMemberName: "Lena",
                save: {
                    completionSaveAttempts += 1
                    throw SimulatedSaveError.diskFull
                },
                scheduleReminders: { _, _ in }
            )
        ) { error in
            XCTAssertTrue(error is SimulatedSaveError)
        }
        XCTAssertEqual(completionSaveAttempts, 1)
        XCTAssertTrue(club.meetingOverrideLog.isEmpty)
        XCTAssertNil(meeting.completionUpdatedAt)
        XCTAssertNil(meeting.completedAt, "Failed save must roll back pending meeting completion")

        let suiteName = "SharedClubSnapshotTests.MoveRollback.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let inbox = GoodreadsImportInbox(defaults: defaults)

        var moveSaveAttempts = 0
        XCTAssertThrowsError(
            try BookSubmissionDetailsEditor.moveSubmissionToImports(
                submission,
                inbox: inbox,
                in: club,
                context: context,
                actorMemberID: "member-lena",
                actorMemberName: "Lena",
                save: {
                    moveSaveAttempts += 1
                    throw SimulatedSaveError.diskFull
                }
            )
        ) { error in
            XCTAssertTrue(error is SimulatedSaveError)
        }
        XCTAssertEqual(moveSaveAttempts, 1)
        XCTAssertTrue(club.submissionDeletionLog.isEmpty)
        XCTAssertTrue(inbox.pending.isEmpty, "Failed move must not enqueue into Imports")
        try context.save()
        XCTAssertEqual(
            try context.fetch(FetchDescriptor<BookSubmission>()).count,
            1,
            "Subsequent context save after a failed move must preserve the club submission"
        )
    }

    func test_equalRevisionWithMismatchedValuesDoesNotPruneLocalOverride() throws {
        let context = try makeContext()
        let zone = "BookClub-EqualRevMismatch-\(UUID().uuidString)"
        let club = try makeJoinedClub(zone: zone, in: context)

        let timestamp = Date(timeIntervalSince1970: 2_500)
        club.recordPollOverride(
            PollOverrideEntry(
                pollID: "poll-1",
                statusRaw: SelectionPollStatus.closed.rawValue,
                winnerSubmissionID: "sel-a",
                updatedAt: timestamp,
                actorMemberID: "member-lena"
            )
        )
        let mismatchedCanonical = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            polls: [
                MemberShareSnapshot.PollPayload(
                    pollID: "poll-1",
                    createdByMemberID: "member-alex",
                    title: "Next Book",
                    createdAt: Date(timeIntervalSince1970: 1_000),
                    closesAt: nil,
                    statusRaw: SelectionPollStatus.closed.rawValue,
                    isAnonymousResults: true,
                    candidateIDsRaw: "sel-a,sel-b",
                    winnerSubmissionID: "sel-b",
                    statusUpdatedAt: timestamp,
                    statusUpdatedByMemberID: "member-lena"
                )
            ]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [mismatchedCanonical],
            into: club,
            context: context,
            localMemberID: "member-lena"
        )
        XCTAssertEqual(club.pollOverrideLog.count, 1, "Equal revision with mismatched winner must not prune local override")
    }

    // MARK: - Merge engine steps 6-11 (prompts, polls, votes, meetings, RSVPs)

    /// Builds a joined club whose canonical state is owned by `member-alex`,
    /// with the local device acting as a neutral `member-eve`.
    private func makeJoinedClub(
        zone: String,
        in context: ModelContext
    ) throws -> BookClub {
        let club = BookClub(name: "Sunday Pages")
        club.cloudZoneName = zone
        club.ownerUserRecordName = "owner-record"
        club.shareIsActive = true
        context.insert(club)
        try context.save()
        return club
    }

    /// Alex's canonical meeting, as a snapshot other members merge from.
    private func makeAlexMeetingSnapshot() -> MemberShareSnapshot {
        MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            meetings: [
                MemberShareSnapshot.MeetingPayload(
                    meetingID: "meeting-1",
                    title: "Initial Title",
                    scheduledAt: Date(timeIntervalSince1970: 5_000),
                    hostName: "Alex",
                    hostMemberID: "member-alex",
                    location: "Library",
                    meetingURL: "https://example.com/original",
                    reminderOffsetsRaw: "60, 1440,60,30",
                    agenda: "Initial agenda",
                    createdAt: Date(timeIntervalSince1970: 1_000),
                    completedAt: nil,
                    submissionSelectionID: nil
                )
            ]
        )
    }

    private func ownerSubmissionPayload(
        selectionID: String,
        title: String = "Owned Book"
    ) -> MemberShareSnapshot.SubmissionPayload {
        MemberShareSnapshot.SubmissionPayload(
            selectionID: selectionID,
            title: title,
            author: "Author",
            isbn: "",
            submittedBy: "Alex",
            submittedByMemberID: "member-alex",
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

    /// A minimal owner-hosted meeting payload with empty optional fields. Used
    /// by tests that only care about the meeting's child RSVPs.
    private func emptyMeetingPayload(
        meetingID: String = "meeting-1",
        title: String = "Meeting",
        scheduledAt: Date = Date(timeIntervalSince1970: 8_000),
        reminderOffsetsRaw: String = "",
        completedAt: Date? = nil,
        completionUpdatedAt: Date? = nil
    ) -> MemberShareSnapshot.MeetingPayload {
        MemberShareSnapshot.MeetingPayload(
            meetingID: meetingID,
            title: title,
            scheduledAt: scheduledAt,
            hostName: "Alex",
            hostMemberID: "member-alex",
            location: "",
            meetingURL: "",
            reminderOffsetsRaw: reminderOffsetsRaw,
            agenda: "",
            createdAt: Date(timeIntervalSince1970: 4_000),
            completedAt: completedAt,
            submissionSelectionID: nil,
            completionUpdatedAt: completionUpdatedAt
        )
    }

    func test_mergeUpsertsMeetingWithRSVPsFromRemoteMember() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-Meetings", in: context)

        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            submissions: [ownerSubmissionPayload(selectionID: "sel-book")],
            meetings: [
                MemberShareSnapshot.MeetingPayload(
                    meetingID: "meeting-1",
                    title: "Chapter Club",
                    scheduledAt: Date(timeIntervalSince1970: 8_000),
                    hostName: "Alex",
                    hostMemberID: "member-alex",
                    location: "Library",
                    meetingURL: "https://example.com/call",
                    reminderOffsetsRaw: "1440,60",
                    agenda: "Discuss the ending.",
                    createdAt: Date(timeIntervalSince1970: 4_000),
                    completedAt: nil,
                    submissionSelectionID: "sel-book"
                )
            ]
        )
        // A different remote member RSVPs to the owner's meeting.
        let sam = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_100),
            authorMemberID: "member-sam",
            authorName: "Sam",
            rsvps: [
                MemberShareSnapshot.RSVPPayload(
                    meetingID: "meeting-1",
                    memberID: "member-sam",
                    memberName: "Sam",
                    statusRaw: MeetingRSVPStatus.maybe.rawValue,
                    bringingNote: "Dessert",
                    updatedAt: Date(timeIntervalSince1970: 5_050)
                )
            ]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [owner, sam],
            into: club,
            context: context,
            localMemberID: "member-eve"
        )

        let meetings = (try context.fetch(FetchDescriptor<ClubMeeting>()))
            .filter { $0.bookClub?.persistentModelID == club.persistentModelID }
        XCTAssertEqual(meetings.map(\.meetingID), ["meeting-1"])
        let meeting = try XCTUnwrap(meetings.first)
        XCTAssertEqual(meeting.title, "Chapter Club")
        XCTAssertEqual(meeting.agenda, "Discuss the ending.")
        XCTAssertEqual(meeting.bookSubmission?.selectionID, "sel-book", "Meeting must relink to its book by selectionID")

        let rsvps = meeting.rsvps ?? []
        XCTAssertEqual(rsvps.map(\.memberID), ["member-sam"])
        XCTAssertEqual(rsvps.first?.status, .maybe)
        XCTAssertEqual(rsvps.first?.bringingNote, "Dessert")
    }

    func test_mergeUpdatesExistingRemoteRSVPByLatestUpdatedAt() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-RSVPUpdate", in: context)

        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            meetings: [emptyMeetingPayload()]
        )
        // Two snapshots carrying the same (meeting, member) RSVP — the later
        // updatedAt must win, exercising the votesByKey/rsvpsByKey freshness gate.
        let stale = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_100),
            authorMemberID: "member-sam",
            authorName: "Sam",
            rsvps: [
                MemberShareSnapshot.RSVPPayload(
                    meetingID: "meeting-1",
                    memberID: "member-sam",
                    memberName: "Sam",
                    statusRaw: MeetingRSVPStatus.declined.rawValue,
                    bringingNote: "old",
                    updatedAt: Date(timeIntervalSince1970: 5_000)
                )
            ]
        )
        let fresh = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_200),
            authorMemberID: "member-sam",
            authorName: "Sam",
            rsvps: [
                MemberShareSnapshot.RSVPPayload(
                    meetingID: "meeting-1",
                    memberID: "member-sam",
                    memberName: "Sam",
                    statusRaw: MeetingRSVPStatus.attending.rawValue,
                    bringingNote: "new",
                    updatedAt: Date(timeIntervalSince1970: 6_000)
                )
            ]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [owner, stale, fresh],
            into: club,
            context: context,
            localMemberID: "member-eve"
        )

        let meeting = try XCTUnwrap(
            (try context.fetch(FetchDescriptor<ClubMeeting>())).first
        )
        let rsvps = meeting.rsvps ?? []
        XCTAssertEqual(rsvps.count, 1, "Only one canonical RSVP per (meeting, member)")
        XCTAssertEqual(rsvps.first?.status, .attending)
        XCTAssertEqual(rsvps.first?.bringingNote, "new")
    }

    func test_mergeDeletesRemoteMeetingNoLongerInCanonical() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-MeetingDelete", in: context)

        // Seed an existing meeting hosted by a remote member.
        let meeting = ClubMeeting(title: "Stale", hostMemberID: "member-sam")
        meeting.meetingID = "meeting-stale"
        context.insert(meeting)
        club.addMeeting(meeting)
        // A second remote meeting that the owner marks complete.
        let finished = ClubMeeting(title: "Finished", hostMemberID: "member-alex")
        finished.meetingID = "meeting-1"
        context.insert(finished)
        club.addMeeting(finished)
        try context.save()

        // Owner's snapshot no longer carries that meeting; no other snapshot
        // reintroduces it. Eve is local and is not the host, so it must go.
        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            meetings: [emptyMeetingPayload(completedAt: Date(timeIntervalSince1970: 9_000))]
        )
        var deleted: [String] = []
        var completed: [String] = []

        try MemberShareSnapshotStore.merge(
            snapshots: [owner],
            into: club,
            context: context,
            localMemberID: "member-eve",
            updateMeetingReminders: { changes, _ in
                for change in changes {
                    switch change {
                    case let .deleted(_, markers): deleted += markers
                    case let .completed(_, markers): completed += markers
                    case .updated: XCTFail("Unexpected reminder update")
                    }
                }
            }
        )

        let meetings = (try context.fetch(FetchDescriptor<ClubMeeting>()))
            .filter { $0.bookClub?.persistentModelID == club.persistentModelID }
        XCTAssertEqual(meetings.map(\.meetingID), ["meeting-1"], "A remote meeting absent from canonical must be deleted")
        XCTAssertTrue(deleted.contains("bookloom.meeting.meeting-stale."))
        XCTAssertTrue(completed.contains("bookloom.meeting.meeting-1."), "Remote completion cancels reminders too")
    }

    func test_mergeCancelsRemindersForMeetingCompletedByAnOverride() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-MeetingOverrideReminder", in: context)
        let meeting = ClubMeeting(title: "Open", hostMemberID: "member-alex")
        meeting.meetingID = "meeting-1"
        context.insert(meeting)
        club.addMeeting(meeting)
        try context.save()

        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            meetings: [emptyMeetingPayload(completedAt: nil)]
        )
        let sam = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 6_000),
            authorMemberID: "member-sam",
            authorName: "Sam",
            meetingOverrides: [
                MemberShareSnapshot.MeetingOverride(
                    meetingID: "meeting-1", title: "", scheduledAt: Date(timeIntervalSince1970: 1_000),
                    hostName: "", location: "", meetingURL: "", reminderOffsetsRaw: "", agenda: "",
                    completedAt: Date(timeIntervalSince1970: 6_000),
                    updatedAt: Date(timeIntervalSince1970: 6_000),
                    actorMemberID: "member-sam",
                    completionUpdatedAt: Date(timeIntervalSince1970: 6_000)
                )
            ]
        )
        var cancelled: [String] = []

        try MemberShareSnapshotStore.merge(
            snapshots: [owner, sam],
            into: club,
            context: context,
            localMemberID: "member-eve",
            updateMeetingReminders: { changes, _ in
                for case let .completed(_, markers) in changes { cancelled += markers }
            }
        )

        XCTAssertTrue(meeting.isCompleted)
        XCTAssertTrue(cancelled.contains("bookloom.meeting.meeting-1."))
    }

    func test_remoteMeetingRescheduleMovesOnlyPendingReminders() async throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-ReminderMove", in: context)
        let firstDate = Date.now.addingTimeInterval(7_200)
        let nextDate = firstDate.addingTimeInterval(3_600)
        let tracked = "meeting-tracked"
        let untracked = "meeting-untracked"
        func payload(_ id: String, at date: Date, offsets: String) -> MemberShareSnapshot.MeetingPayload {
            emptyMeetingPayload(meetingID: id, scheduledAt: date, reminderOffsetsRaw: offsets)
        }
        let reminders = TestMeetingReminders(pending: ["bookloom.meeting.\(tracked).60.0"])
        try await mergeMeetings(
            [payload(tracked, at: firstDate, offsets: "60"), payload(untracked, at: firstDate, offsets: "60")],
            into: club, context: context, reminders: reminders
        )
        XCTAssertTrue(reminders.added.isEmpty)
        let updated = [
            payload(tracked, at: nextDate, offsets: "15,15,\(Int.max)"),
            payload(untracked, at: nextDate, offsets: "15"),
        ]
        reminders.failNextAdd = true
        try await mergeMeetings(updated, into: club, context: context, reminders: reminders)
        XCTAssertEqual(reminders.pending, ["bookloom.meeting.\(tracked).60.0"])
        XCTAssertEqual(reminders.retries.count, 1)
        try await mergeMeetings(updated, into: club, context: context, reminders: reminders)
        XCTAssertTrue(reminders.retries.isEmpty)

        let meeting = try XCTUnwrap(club.meetings?.first { $0.meetingID == tracked })
        XCTAssertEqual(reminders.pending, MeetingReminderScheduler.identifiers(for: meeting))
        XCTAssertEqual(reminders.pending.count, 1)
        let request = try XCTUnwrap(reminders.added.first)
        let trigger = try XCTUnwrap(request.trigger as? UNCalendarNotificationTrigger)
        XCTAssertEqual(
            trigger.dateComponents,
            Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: nextDate.addingTimeInterval(-900))
        )
    }

    func test_remoteMeetingReopenRestoresOnlyLocallyCancelledReminders() async throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-ReminderReopen", in: context)
        let scheduledAt = Date.now.addingTimeInterval(7_200)
        let tracked = "meeting-tracked"
        let untracked = "meeting-untracked"
        func payloads(completedAt: Date?, revision: TimeInterval) -> [MemberShareSnapshot.MeetingPayload] {
            [tracked, untracked].map {
                emptyMeetingPayload(
                    meetingID: $0, scheduledAt: scheduledAt, reminderOffsetsRaw: "60", completedAt: completedAt,
                    completionUpdatedAt: Date(timeIntervalSince1970: revision)
                )
            }
        }
        let reminders = TestMeetingReminders(pending: ["bookloom.meeting.\(tracked).60.0"])
        let suite = "BookLoomMeetingReminderTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try await mergeMeetings(
            payloads(completedAt: nil, revision: 5_000), into: club, context: context, reminders: reminders, defaults: defaults
        )
        try await mergeMeetings(
            payloads(completedAt: .now, revision: 6_000), into: club, context: context, reminders: reminders, defaults: defaults
        )
        XCTAssertTrue(reminders.pending.isEmpty)
        XCTAssertEqual(
            defaults.dictionary(forKey: MeetingReminderScheduler.remotelyCompletedKey) as? [String: [String]],
            [club.cloudZoneName: [tracked]]
        )

        let reopened = payloads(completedAt: nil, revision: 7_000)
        reminders.failNextAdd = true
        try await mergeMeetings(reopened, into: club, context: context, reminders: reminders, defaults: defaults)
        XCTAssertEqual(reminders.retries.count, 1)
        XCTAssertNotNil(defaults.object(forKey: MeetingReminderScheduler.remotelyCompletedKey))
        try await mergeMeetings(reopened, into: club, context: context, reminders: reminders, defaults: defaults)
        XCTAssertTrue(reminders.retries.isEmpty)

        let meeting = try XCTUnwrap(club.meetings?.first { $0.meetingID == tracked })
        XCTAssertEqual(reminders.pending, MeetingReminderScheduler.identifiers(for: meeting))
        XCTAssertEqual(reminders.pending.count, 1)
        XCTAssertNil(defaults.object(forKey: MeetingReminderScheduler.remotelyCompletedKey))
    }

    private func mergeMeetings(
        _ payloads: [MemberShareSnapshot.MeetingPayload],
        into club: BookClub,
        context: ModelContext,
        reminders: TestMeetingReminders,
        defaults: UserDefaults = .standard
    ) async throws {
        var changes: [MeetingReminderChange] = []
        try MemberShareSnapshotStore.merge(
            snapshots: [MemberShareSnapshot(authorMemberID: "member-alex", authorName: "Alex", meetings: payloads)],
            into: club,
            context: context,
            localMemberID: "member-eve",
            updateMeetingReminders: { updates, _ in changes = updates }
        )
        reminders.retries = await MeetingReminderScheduler.apply(
            changes, retrying: reminders.retries, zoneName: club.cloudZoneName, using: reminders.client, defaults: defaults
        )
    }

    @MainActor
    final class TestMeetingReminders {
        var pending: [String]
        var delivered: [String] = []
        var added: [UNNotificationRequest] = []
        var retries: [MeetingReminderChange] = []
        var failNextAdd = false
        var allowsScheduling = true
        var allowsPermission = true
        var permissionRequests = 0

        init(pending: [String]) {
            self.pending = pending
        }

        var client: MeetingReminderNotifications {
            MeetingReminderNotifications(
                pendingIdentifiers: { self.pending },
                removePending: { identifiers in self.pending.removeAll(where: identifiers.contains) },
                deliveredIdentifiers: { self.delivered },
                removeDelivered: { identifiers in self.delivered.removeAll(where: identifiers.contains) },
                canSchedule: { self.allowsScheduling },
                requestPermission: {
                    self.permissionRequests += 1
                    return self.allowsPermission
                },
                add: { request in
                    if self.failNextAdd {
                        self.failNextAdd = false
                        throw CocoaError(.fileWriteUnknown)
                    }
                    self.added.append(request)
                    self.pending.removeAll { $0 == request.identifier }
                    self.pending.append(request.identifier)
                }
            )
        }
    }

    @MainActor
    func test_removeMeetingRemindersRemovesPendingAndDelivered() async {
        let marker = "bookloom.club-meeting.em9uZQ==.bWVldGluZy0xMjM=."
        let reminders = TestMeetingReminders(pending: ["\(marker)60.0", "unrelated.pending"])
        reminders.delivered = ["\(marker)1440.0", "unrelated.delivered"]

        await MeetingReminderScheduler.removeReminders(matching: [marker], using: reminders.client)

        XCTAssertEqual(reminders.pending, ["unrelated.pending"])
        XCTAssertEqual(reminders.delivered, ["unrelated.delivered"])
    }

    func test_mergeKeepsLocallyHostedMeetingAbsentFromCanonical() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-LocalMeeting", in: context)

        // Eve (local) hosts an unpublished meeting.
        let meeting = ClubMeeting(title: "Eve's draft", hostMemberID: "member-eve")
        meeting.meetingID = "meeting-eve"
        context.insert(meeting)
        club.addMeeting(meeting)
        try context.save()

        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            meetings: []
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [owner],
            into: club,
            context: context,
            localMemberID: "member-eve"
        )

        let meetings = (try context.fetch(FetchDescriptor<ClubMeeting>()))
            .filter { $0.bookClub?.persistentModelID == club.persistentModelID }
        XCTAssertEqual(meetings.map(\.meetingID), ["meeting-eve"], "Locally-hosted meetings survive even when absent from canonical")
    }

    func test_mergeUpsertsPromptFromNonLocalMember() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-Prompts", in: context)

        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            submissions: [ownerSubmissionPayload(selectionID: "sel-book")],
            prompts: [
                MemberShareSnapshot.PromptPayload(
                    promptID: "prompt-1",
                    submissionSelectionID: "sel-book",
                    createdByMemberID: "member-alex",
                    question: "What surprised you most?",
                    orderIndex: 2,
                    sourceRaw: DiscussionPromptSource.custom.rawValue,
                    createdAt: Date(timeIntervalSince1970: 4_500),
                    isArchived: false
                )
            ]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [owner],
            into: club,
            context: context,
            localMemberID: "member-eve"
        )

        let prompts = try context.fetch(FetchDescriptor<DiscussionPrompt>())
        XCTAssertEqual(prompts.map(\.promptID), ["prompt-1"])
        let prompt = try XCTUnwrap(prompts.first)
        XCTAssertEqual(prompt.question, "What surprised you most?")
        XCTAssertEqual(prompt.orderIndex, 2)
        XCTAssertEqual(prompt.createdByMemberID, "member-alex")
        XCTAssertEqual(prompt.submission?.selectionID, "sel-book", "Prompt must be parented to its submission")
    }

    func test_mergeDeletesRemotePromptNoLongerInCanonical() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-PromptDelete", in: context)

        // Seed a submission + a remote-authored prompt.
        let submission = BookSubmission(
            title: "Owned Book",
            submittedBy: "Alex",
            submittedByMemberID: "member-alex"
        )
        submission.selectionID = "sel-book"
        context.insert(submission)
        club.addSubmission(submission)
        let prompt = DiscussionPrompt(question: "Stale?")
        prompt.promptID = "prompt-stale"
        prompt.createdByMemberID = "member-sam"
        prompt.submission = submission
        context.insert(prompt)
        submission.discussionPrompts = [prompt]
        try context.save()

        // Owner still carries the submission, but the prompt is gone from
        // canonical and Eve (local) didn't author it.
        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            submissions: [ownerSubmissionPayload(selectionID: "sel-book")],
            prompts: []
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [owner],
            into: club,
            context: context,
            localMemberID: "member-eve"
        )

        let prompts = try context.fetch(FetchDescriptor<DiscussionPrompt>())
        XCTAssertTrue(prompts.isEmpty, "A remote prompt absent from canonical must be deleted")
    }

    func test_mergeKeepsStarterPromptWithEmptyAuthorOnMerge() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-Starter", in: context)

        let submission = BookSubmission(
            title: "Owned Book",
            submittedBy: "Alex",
            submittedByMemberID: "member-alex"
        )
        submission.selectionID = "sel-book"
        context.insert(submission)
        club.addSubmission(submission)
        // Auto-generated starter prompt: empty createdByMemberID, not synced.
        let starter = DiscussionPrompt(question: "Starter", source: .starter)
        starter.promptID = "prompt-starter"
        starter.createdByMemberID = ""
        starter.submission = submission
        context.insert(starter)
        submission.discussionPrompts = [starter]
        try context.save()

        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            submissions: [ownerSubmissionPayload(selectionID: "sel-book")],
            prompts: []
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [owner],
            into: club,
            context: context,
            localMemberID: "member-eve"
        )

        let prompts = try context.fetch(FetchDescriptor<DiscussionPrompt>())
        XCTAssertEqual(prompts.map(\.promptID), ["prompt-starter"], "Starter prompts (empty author) survive merge")
    }

    func test_mergeUpsertsPollAndVoteFromRemoteMember() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-Polls", in: context)

        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            polls: [
                MemberShareSnapshot.PollPayload(
                    pollID: "poll-1",
                    createdByMemberID: "member-alex",
                    title: "June Pick",
                    createdAt: Date(timeIntervalSince1970: 4_000),
                    closesAt: Date(timeIntervalSince1970: 9_000),
                    statusRaw: SelectionPollStatus.open.rawValue,
                    isAnonymousResults: true,
                    candidateIDsRaw: "sel-a,sel-b",
                    winnerSubmissionID: ""
                )
            ]
        )
        // A remote member's ballot on the owner's poll.
        let sam = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_100),
            authorMemberID: "member-sam",
            authorName: "Sam",
            votes: [
                MemberShareSnapshot.VotePayload(
                    pollID: "poll-1",
                    memberID: "member-sam",
                    memberName: "Sam",
                    rankedSubmissionIDsRaw: "sel-b,sel-a",
                    updatedAt: Date(timeIntervalSince1970: 5_050)
                )
            ]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [owner, sam],
            into: club,
            context: context,
            localMemberID: "member-eve"
        )

        let polls = (try context.fetch(FetchDescriptor<SelectionPoll>()))
            .filter { $0.bookClub?.persistentModelID == club.persistentModelID }
        XCTAssertEqual(polls.map(\.pollID), ["poll-1"])
        let poll = try XCTUnwrap(polls.first)
        XCTAssertEqual(poll.title, "June Pick")
        XCTAssertEqual(poll.candidateIDs, ["sel-a", "sel-b"])

        let votes = poll.votes ?? []
        XCTAssertEqual(votes.map(\.memberID), ["member-sam"])
        XCTAssertEqual(votes.first?.rankedSubmissionIDs, ["sel-b", "sel-a"], "Vote must be keyed to the correct poll and decode its ranks")
    }

    func test_mergeDoesNotMisKeyVotesAcrossPolls() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-MultiPoll", in: context)

        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            polls: [
                MemberShareSnapshot.PollPayload(
                    pollID: "poll-1",
                    createdByMemberID: "member-alex",
                    title: "Poll One",
                    createdAt: Date(timeIntervalSince1970: 4_000),
                    closesAt: nil,
                    statusRaw: SelectionPollStatus.open.rawValue,
                    isAnonymousResults: true,
                    candidateIDsRaw: "sel-a",
                    winnerSubmissionID: ""
                ),
                MemberShareSnapshot.PollPayload(
                    pollID: "poll-2",
                    createdByMemberID: "member-alex",
                    title: "Poll Two",
                    createdAt: Date(timeIntervalSince1970: 4_100),
                    closesAt: nil,
                    statusRaw: SelectionPollStatus.open.rawValue,
                    isAnonymousResults: true,
                    candidateIDsRaw: "sel-b",
                    winnerSubmissionID: ""
                )
            ],
            votes: [
                MemberShareSnapshot.VotePayload(
                    pollID: "poll-1",
                    memberID: "member-alex",
                    memberName: "Alex",
                    rankedSubmissionIDsRaw: "sel-a",
                    updatedAt: Date(timeIntervalSince1970: 4_500)
                ),
                MemberShareSnapshot.VotePayload(
                    pollID: "poll-2",
                    memberID: "member-alex",
                    memberName: "Alex",
                    rankedSubmissionIDsRaw: "sel-b",
                    updatedAt: Date(timeIntervalSince1970: 4_600)
                )
            ]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [owner],
            into: club,
            context: context,
            localMemberID: "member-eve"
        )

        let polls = (try context.fetch(FetchDescriptor<SelectionPoll>()))
            .filter { $0.bookClub?.persistentModelID == club.persistentModelID }
        let pollOne = try XCTUnwrap(polls.first { $0.pollID == "poll-1" })
        let pollTwo = try XCTUnwrap(polls.first { $0.pollID == "poll-2" })
        XCTAssertEqual(pollOne.votes?.map(\.rankedSubmissionIDs), [["sel-a"]], "poll-1 keeps only its own vote")
        XCTAssertEqual(pollTwo.votes?.map(\.rankedSubmissionIDs), [["sel-b"]], "poll-2 keeps only its own vote")
    }

    func test_mergeDeletesRemotePollNoLongerInCanonical() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-PollDelete", in: context)

        let poll = SelectionPoll(title: "Stale Poll")
        poll.pollID = "poll-stale"
        poll.createdByMemberID = "member-sam"
        context.insert(poll)
        club.addSelectionPoll(poll)
        try context.save()

        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            polls: []
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [owner],
            into: club,
            context: context,
            localMemberID: "member-eve"
        )

        let polls = (try context.fetch(FetchDescriptor<SelectionPoll>()))
            .filter { $0.bookClub?.persistentModelID == club.persistentModelID }
        XCTAssertTrue(polls.isEmpty, "A remote poll absent from canonical must be deleted")
    }

    func test_mergeDeletesRemoteVoteNoLongerInCanonical() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-VoteDelete", in: context)

        // Owner poll exists locally with a stale remote vote attached.
        let poll = SelectionPoll(title: "Poll")
        poll.pollID = "poll-1"
        poll.createdByMemberID = "member-alex"
        poll.candidateIDsRaw = "sel-a"
        context.insert(poll)
        club.addSelectionPoll(poll)
        let staleVote = BookVote(memberID: "member-sam", memberName: "Sam", rankedSubmissionIDs: ["sel-a"])
        staleVote.poll = poll
        context.insert(staleVote)
        poll.votes = [staleVote]
        try context.save()

        // Owner re-publishes the poll but Sam's vote is gone from canonical.
        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            polls: [
                MemberShareSnapshot.PollPayload(
                    pollID: "poll-1",
                    createdByMemberID: "member-alex",
                    title: "Poll",
                    createdAt: Date(timeIntervalSince1970: 4_000),
                    closesAt: nil,
                    statusRaw: SelectionPollStatus.open.rawValue,
                    isAnonymousResults: true,
                    candidateIDsRaw: "sel-a",
                    winnerSubmissionID: ""
                )
            ],
            votes: []
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [owner],
            into: club,
            context: context,
            localMemberID: "member-eve"
        )

        let poll1 = try XCTUnwrap(
            (try context.fetch(FetchDescriptor<SelectionPoll>())).first { $0.pollID == "poll-1" }
        )
        XCTAssertTrue((poll1.votes ?? []).isEmpty, "A remote vote absent from canonical must be deleted")
    }

    func test_mergeDeletesRemoteRSVPNoLongerInCanonical() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-RSVPDelete", in: context)

        let meeting = ClubMeeting(title: "Meeting", hostMemberID: "member-alex")
        meeting.meetingID = "meeting-1"
        context.insert(meeting)
        club.addMeeting(meeting)
        let staleRSVP = MeetingRSVP(memberID: "member-sam", memberName: "Sam", status: .attending)
        staleRSVP.meeting = meeting
        context.insert(staleRSVP)
        meeting.rsvps = [staleRSVP]
        try context.save()

        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            meetings: [emptyMeetingPayload()],
            rsvps: []
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [owner],
            into: club,
            context: context,
            localMemberID: "member-eve"
        )

        let meeting1 = try XCTUnwrap(
            (try context.fetch(FetchDescriptor<ClubMeeting>())).first { $0.meetingID == "meeting-1" }
        )
        XCTAssertTrue((meeting1.rsvps ?? []).isEmpty, "A remote RSVP absent from canonical must be deleted")
    }

    func test_mergePreservesLocalMembersOwnRSVPAbsentFromCanonical() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-LocalRSVP", in: context)

        let meeting = ClubMeeting(title: "Meeting", hostMemberID: "member-alex")
        meeting.meetingID = "meeting-1"
        context.insert(meeting)
        club.addMeeting(meeting)
        // Eve (local) RSVP'd but hasn't published yet — must not be wiped.
        let localRSVP = MeetingRSVP(memberID: "member-eve", memberName: "Eve", status: .attending, bringingNote: "Wine")
        localRSVP.meeting = meeting
        context.insert(localRSVP)
        meeting.rsvps = [localRSVP]
        try context.save()

        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            meetings: [emptyMeetingPayload()],
            rsvps: []
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [owner],
            into: club,
            context: context,
            localMemberID: "member-eve"
        )

        let meeting1 = try XCTUnwrap(
            (try context.fetch(FetchDescriptor<ClubMeeting>())).first { $0.meetingID == "meeting-1" }
        )
        let rsvps = meeting1.rsvps ?? []
        XCTAssertEqual(rsvps.map(\.memberID), ["member-eve"], "The local member's own RSVP must survive a merge that omits it")
        XCTAssertEqual(rsvps.first?.bringingNote, "Wine")
    }

    // MARK: - clubMeta selection (step 1)

    func test_mergeAdoptsClubMetaFromLatestMutationVersion() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-MetaTiebreak", in: context)

        // A stale owner snapshot reports a higher participant count, which
        // must not let stale admin/removal metadata outrank a newer snapshot.
        let stale = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 7_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            clubMeta: MemberShareSnapshot.ClubMeta(
                name: "Old Name",
                createdAt: Date(timeIntervalSince1970: 1_000),
                cloudZoneName: "BookClub-MetaTiebreak",
                shareParticipantCount: 5,
                creatorMemberID: "member-alex",
                adminMemberIDs: [],
                removedMemberIDs: [],
                metadataUpdatedAt: Date(timeIntervalSince1970: 2_000),
                inviteURLString: nil,
                nameUpdatedAt: nil
            )
        )
        // A fresher owner snapshot reports the new canonical state.
        let fresh = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 6_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            clubMeta: MemberShareSnapshot.ClubMeta(
                name: "New Name",
                createdAt: Date(timeIntervalSince1970: 1_000),
                cloudZoneName: "BookClub-MetaTiebreak",
                shareParticipantCount: 2,
                creatorMemberID: "member-alex",
                adminMemberIDs: [],
                removedMemberIDs: [],
                metadataUpdatedAt: Date(timeIntervalSince1970: 3_000),
                inviteURLString: nil,
                nameUpdatedAt: nil
            )
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [stale, fresh],
            into: club,
            context: context,
            localMemberID: "member-eve"
        )

        XCTAssertEqual(club.name, "New Name", "a recaptured stale snapshot must not outrank a newer metadata mutation")
        XCTAssertEqual(club.shareParticipantCount, 2)
    }

    func test_mergeUsesCaptureTimeForLegacyClubMetaWithoutMutationVersion() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-LegacyMeta", in: context)
        let createdAt = Date(timeIntervalSince1970: 1_000)
        let stale = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            clubMeta: .init(
                name: "Old Name",
                createdAt: createdAt,
                cloudZoneName: "BookClub-LegacyMeta",
                shareParticipantCount: 4,
                creatorMemberID: "member-alex",
                adminMemberIDs: [],
                removedMemberIDs: [],
                inviteURLString: nil,
                nameUpdatedAt: nil
            )
        )
        let fresh = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            clubMeta: .init(
                name: "Fresh Name",
                createdAt: createdAt,
                cloudZoneName: "BookClub-LegacyMeta",
                shareParticipantCount: 2,
                creatorMemberID: "member-alex",
                adminMemberIDs: [],
                removedMemberIDs: [],
                inviteURLString: nil,
                nameUpdatedAt: nil
            )
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [stale, fresh],
            into: club,
            context: context,
            localMemberID: "member-eve"
        )

        XCTAssertEqual(club.name, "Fresh Name")
        XCTAssertEqual(club.shareParticipantCount, 2)
        XCTAssertEqual(club.clubMetaUpdatedAt, fresh.capturedAt)
    }

    func test_mergeIgnoresNonOwnerSnapshotsCarryingNoClubMeta() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-NoMetaAdoption", in: context)
        club.name = "Canonical Name"
        club.shareParticipantCount = 3
        try context.save()

        // Only non-owner participants publish, none carrying clubMeta. The
        // club's existing canonical fields must be left intact (no clubMeta to
        // adopt → the step-1 block is skipped entirely).
        let sam = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-sam",
            authorName: "Sam",
            submissions: [ownerSubmissionPayload(selectionID: "sel-sam", title: "Sam's Book")]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [sam],
            into: club,
            context: context,
            localMemberID: "member-eve"
        )

        XCTAssertEqual(club.name, "Canonical Name", "Without clubMeta, a non-owner snapshot must not change the club name")
        XCTAssertEqual(club.shareParticipantCount, 3, "Participant count is owner-published; non-owner snapshots can't lower it")
    }

    func test_mergeCollapsesRatingsVotesAndRSVPsAcrossOnePersonsDevices() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-CrossDevice", in: context)
        club.memberIdentityBindings = [
            "member-alex": "cloud-owner",
            "member-sam-phone": "cloud-sam",
            "member-sam-mac": "cloud-sam"
        ]

        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            submissions: [ownerSubmissionPayload(selectionID: "sel-book")],
            polls: [
                .init(
                    pollID: "poll-1",
                    createdByMemberID: "member-alex",
                    title: "Pick One",
                    createdAt: Date(timeIntervalSince1970: 4_000),
                    closesAt: nil,
                    statusRaw: SelectionPollStatus.open.rawValue,
                    isAnonymousResults: false,
                    candidateIDsRaw: "sel-book",
                    winnerSubmissionID: ""
                )
            ],
            meetings: [emptyMeetingPayload()]
        )
        let phone = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_100),
            authorMemberID: "member-sam-phone",
            authorName: "Sam",
            ratings: [
                .init(
                    submissionSelectionID: "sel-book",
                    memberID: "member-sam-phone",
                    memberName: "Sam",
                    stars: 3,
                    createdAt: Date(timeIntervalSince1970: 5_010)
                )
            ],
            votes: [
                .init(
                    pollID: "poll-1",
                    memberID: "member-sam-phone",
                    memberName: "Sam",
                    rankedSubmissionIDsRaw: "sel-book",
                    updatedAt: Date(timeIntervalSince1970: 5_010)
                )
            ],
            rsvps: [
                .init(
                    meetingID: "meeting-1",
                    memberID: "member-sam-phone",
                    memberName: "Sam",
                    statusRaw: MeetingRSVPStatus.maybe.rawValue,
                    bringingNote: "",
                    updatedAt: Date(timeIntervalSince1970: 5_010)
                )
            ]
        )
        let mac = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_200),
            authorMemberID: "member-sam-mac",
            authorName: "Sam",
            ratings: [
                .init(
                    submissionSelectionID: "sel-book",
                    memberID: "member-sam-mac",
                    memberName: "Sam",
                    stars: 5,
                    createdAt: Date(timeIntervalSince1970: 5_020)
                )
            ],
            votes: [
                .init(
                    pollID: "poll-1",
                    memberID: "member-sam-mac",
                    memberName: "Sam",
                    rankedSubmissionIDsRaw: "sel-book",
                    updatedAt: Date(timeIntervalSince1970: 5_020)
                )
            ],
            rsvps: [
                .init(
                    meetingID: "meeting-1",
                    memberID: "member-sam-mac",
                    memberName: "Sam",
                    statusRaw: MeetingRSVPStatus.attending.rawValue,
                    bringingNote: "Snacks",
                    updatedAt: Date(timeIntervalSince1970: 5_020)
                )
            ]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [owner, phone, mac],
            into: club,
            context: context,
            localMemberID: "member-eve"
        )

        let submission = try XCTUnwrap(
            context.fetch(FetchDescriptor<BookSubmission>()).first { $0.selectionID == "sel-book" }
        )
        XCTAssertEqual(submission.ratings?.count, 1, "One Apple ID gets one rating")
        let rating = try XCTUnwrap(submission.ratings?.first)
        XCTAssertEqual(rating.memberID, "member-sam-mac")
        XCTAssertEqual(rating.stars, 5)

        let poll = try XCTUnwrap(
            context.fetch(FetchDescriptor<SelectionPoll>()).first { $0.pollID == "poll-1" }
        )
        XCTAssertEqual(poll.votes?.count, 1, "One Apple ID gets one ballot even when it publishes from multiple devices")
        XCTAssertEqual(poll.votes?.first?.memberID, "member-sam-mac")

        let meeting = try XCTUnwrap(
            context.fetch(FetchDescriptor<ClubMeeting>()).first { $0.meetingID == "meeting-1" }
        )
        XCTAssertEqual(meeting.rsvps?.count, 1, "One Apple ID gets one RSVP")
        XCTAssertEqual(meeting.rsvps?.first?.status, .attending)
        XCTAssertEqual(meeting.rsvps?.first?.bringingNote, "Snacks")
    }

    private func phoneContributions(at date: Date) -> MemberShareSnapshot {
        let phone = "member-alex"
        return MemberShareSnapshot(
            capturedAt: date, authorMemberID: phone, authorName: "Alex",
            submissions: [ownerSubmissionPayload(selectionID: "book")],
            ratings: [.init(submissionSelectionID: "book", memberID: phone, memberName: "Alex", stars: 3, createdAt: date)],
            notes: [.init(submissionSelectionID: "book", memberID: phone, memberName: "Alex", text: "Good ending", createdAt: date)],
            polls: [.init(
                pollID: "poll", createdByMemberID: phone, title: "Next book", createdAt: date, closesAt: nil,
                statusRaw: SelectionPollStatus.open.rawValue, isAnonymousResults: false, candidateIDsRaw: "book", winnerSubmissionID: ""
            )],
            votes: [.init(pollID: "poll", memberID: phone, memberName: "Alex", rankedSubmissionIDsRaw: "book", updatedAt: date)],
            meetings: [emptyMeetingPayload()],
            rsvps: [.init(
                meetingID: "meeting-1", memberID: phone, memberName: "Alex", statusRaw: MeetingRSVPStatus.maybe.rawValue,
                bringingNote: "", updatedAt: date
            )]
        )
    }

    func test_siblingMergePreservesPhoneExportUntilMacExplicitlyEdits() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-SiblingExport", in: context)
        let date = Date(timeIntervalSince1970: 5_000)
        let phone = phoneContributions(at: date)
        let mac = MemberIdentity()
        let previousID = mac.memberID
        mac.memberID = "member-mac"
        defer { mac.memberID = previousID }
        club.memberIdentityBindings = [phone.authorMemberID: "cloud-alex", mac.memberID: "cloud-alex"]
        func merge(_ snapshot: MemberShareSnapshot) throws {
            try MemberShareSnapshotStore.merge(
                snapshots: [snapshot], into: club, context: context, localMemberID: mac.memberID,
                notify: { _ in }, updateMeetingReminders: { _, _ in }
            )
        }
        func snapshot(for author: String) -> MemberShareSnapshot {
            MemberShareSnapshotStore.snapshot(
                from: club, context: context, authorMemberID: author, authorName: "Alex", includeClubMeta: false
            )
        }
        // Exercise both the initial inserts and upserts on rows already in the private store.
        try merge(phone)
        try merge(phone)
        let phoneExport = snapshot(for: phone.authorMemberID)
        XCTAssertEqual(phoneExport.ratings, phone.ratings)
        XCTAssertEqual(phoneExport.notes, phone.notes)
        XCTAssertEqual(phoneExport.votes, phone.votes)
        XCTAssertEqual(phoneExport.rsvps, phone.rsvps)

        let submission = try XCTUnwrap(club.submissions?.first)
        let poll = try XCTUnwrap(club.selectionPolls?.first)
        let meeting = try XCTUnwrap(club.meetings?.first)
        let rating = try XCTUnwrap(submission.rating(for: mac.memberID, memberName: mac.name))
        let vote = try XCTUnwrap(poll.vote(for: mac.memberID, memberName: mac.name))
        let rsvp = try XCTUnwrap(meeting.rsvp(for: mac.memberID, memberName: mac.name))
        XCTAssertNil(submission.rating(for: "unrelated", memberName: "Alex"))
        XCTAssertNil(poll.vote(for: "unrelated", memberName: "Alex"))
        XCTAssertNil(meeting.rsvp(for: "unrelated", memberName: "Alex"))

        let coordinator = ClubActionCoordinator(context: context, memberIdentity: mac)
        XCTAssertTrue(coordinator.setRating(5, for: submission))
        XCTAssertTrue(poll.replaceVote(memberID: mac.memberID, memberName: mac.name, rankedSubmissionIDs: []) === vote)
        XCTAssertTrue(meeting.upsertRSVP(memberID: mac.memberID, memberName: mac.name, status: .attending) === rsvp)
        XCTAssertEqual(rating.memberID, mac.memberID)
        XCTAssertGreaterThan(rating.createdAt, date)
        XCTAssertGreaterThan(vote.updatedAt, date)
        XCTAssertGreaterThan(rsvp.updatedAt, date)
        try context.save()
        try merge(phone)
        let macExport = snapshot(for: mac.memberID)
        XCTAssertEqual(macExport.ratings.map(\.stars), [5])
        XCTAssertEqual(macExport.votes.map(\.rankedSubmissionIDsRaw), [""])
        XCTAssertEqual(macExport.rsvps.map(\.statusRaw), [MeetingRSVPStatus.attending.rawValue])
        let remaining = snapshot(for: phone.authorMemberID)
        XCTAssertEqual(remaining.notes, phone.notes)
        XCTAssertTrue(remaining.ratings.isEmpty && remaining.votes.isEmpty && remaining.rsvps.isEmpty)

        // Phone edits again after the Mac. The same rows now belong in the phone export.
        let nextDate = max(rating.createdAt, vote.updatedAt, rsvp.updatedAt).addingTimeInterval(1)
        let updatedPhone = phoneContributions(at: nextDate)
        try merge(updatedPhone)
        let updatedExport = snapshot(for: phone.authorMemberID)
        XCTAssertEqual(updatedExport.ratings, updatedPhone.ratings)
        XCTAssertEqual(updatedExport.votes, updatedPhone.votes)
        XCTAssertEqual(updatedExport.rsvps, updatedPhone.rsvps)
    }

    func test_privateSyncDuplicatesKeepNewestRowAndPreferLocalOnEqualTimestamps() throws {
        let published = Date(timeIntervalSince1970: 5_000)
        let phone = phoneContributions(at: published)
        let mac = "member-mac"
        for tied in [false, true] {
            let context = try makeContext()
            let club = try makeJoinedClub(zone: "BookClub-PrivateDuplicates", in: context)
            club.memberIdentityBindings = [phone.authorMemberID: "cloud-alex", mac: "cloud-alex"]
            func merge() throws {
                try MemberShareSnapshotStore.merge(
                    snapshots: [phone], into: club, context: context, localMemberID: mac,
                    notify: { _ in }, updateMeetingReminders: { _, _ in }
                )
            }
            try merge()
            let submission = try XCTUnwrap(club.submissions?.first)
            let poll = try XCTUnwrap(club.selectionPolls?.first)
            let meeting = try XCTUnwrap(club.meetings?.first)
            let phoneRating = try XCTUnwrap(submission.ratings?.first)
            let phoneVote = try XCTUnwrap(poll.votes?.first)
            let phoneRSVP = try XCTUnwrap(meeting.rsvps?.first)
            let newest = published.addingTimeInterval(10)
            phoneRating.createdAt = newest
            phoneVote.updatedAt = newest
            phoneRSVP.updatedAt = newest
            let macDate = tied ? newest : published
            let macRating = Rating(memberID: mac, stars: 4, createdAt: macDate)
            macRating.submission = submission
            context.insert(macRating)
            let macVote = BookVote(memberID: mac, rankedSubmissionIDs: [], updatedAt: macDate)
            macVote.poll = poll
            context.insert(macVote)
            let macRSVP = MeetingRSVP(memberID: mac, status: .attending, updatedAt: macDate)
            macRSVP.meeting = meeting
            context.insert(macRSVP)
            try context.save()

            // The fetched phone snapshot still predates its privately replicated edit.
            try merge()
            XCTAssertEqual(try context.fetch(FetchDescriptor<Rating>()).map(\.persistentModelID),
                           [(tied ? macRating : phoneRating).persistentModelID])
            XCTAssertEqual(try context.fetch(FetchDescriptor<BookVote>()).map(\.persistentModelID),
                           [(tied ? macVote : phoneVote).persistentModelID])
            XCTAssertEqual(try context.fetch(FetchDescriptor<MeetingRSVP>()).map(\.persistentModelID),
                           [(tied ? macRSVP : phoneRSVP).persistentModelID])
            let winner = tied ? mac : phone.authorMemberID
            let snapshot = MemberShareSnapshotStore.snapshot(
                from: club, context: context, authorMemberID: winner, authorName: "Alex", includeClubMeta: false
            )
            XCTAssertEqual(snapshot.ratings.map(\.createdAt), [newest])
            XCTAssertEqual(snapshot.votes.map(\.updatedAt), [newest])
            XCTAssertEqual(snapshot.rsvps.map(\.updatedAt), [newest])
        }
    }

    func test_mergePreservesCachedContributionsWhenBoundSnapshotIsTemporarilyMissing() throws {
        let context = try makeContext()
        let club = BookClub(name: "Sunday Pages")
        club.shareIsActive = true
        club.creatorMemberID = "member-owner"
        club.memberIdentityBindings = [
            "member-owner": "cloud-owner",
            "member-sam": "cloud-sam"
        ]
        club.knownMemberRoster = ["member-owner": "Owner", "member-sam": "Sam"]
        context.insert(club)

        let cachedSubmission = BookSubmission(
            title: "Keep Sam's Book",
            submittedBy: "Sam",
            submittedByMemberID: "member-sam"
        )
        cachedSubmission.selectionID = "selection-sam"
        club.addSubmission(cachedSubmission)
        context.insert(cachedSubmission)
        let cachedRating = Rating(memberID: "member-sam", memberName: "Sam", stars: 5)
        cachedRating.submission = cachedSubmission
        cachedSubmission.ratings = [cachedRating]
        context.insert(cachedRating)
        try context.save()

        let owner = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 5_000),
            authorMemberID: "member-owner",
            authorName: "Owner",
            clubMeta: .init(
                name: club.name,
                createdAt: club.createdAt,
                cloudZoneName: club.cloudZoneName,
                shareParticipantCount: 2,
                creatorMemberID: "member-owner",
                adminMemberIDs: [],
                removedMemberIDs: [],
                memberIdentityBindings: [
                    .init(memberID: "member-owner", cloudKitUserRecordName: "cloud-owner"),
                    .init(memberID: "member-sam", cloudKitUserRecordName: "cloud-sam")
                ],
                metadataUpdatedAt: Date(timeIntervalSince1970: 5_000),
                inviteURLString: nil,
                nameUpdatedAt: nil
            )
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [owner],
            into: club,
            context: context,
            localMemberID: "member-owner",
            preservingMemberIDs: ["member-sam"]
        )

        let submissions = try context.fetch(FetchDescriptor<BookSubmission>())
        XCTAssertEqual(submissions.map(\.selectionID), ["selection-sam"])
        XCTAssertEqual(submissions.first?.ratings?.first?.stars, 5)
        XCTAssertEqual(club.knownMemberRoster["member-sam"], "Sam")
    }

    // MARK: - Collaborative override convergence

    func test_deletionOverrideSurvivesRepeatedPublishRefreshUntilSubmitterConverges() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-DeletionConvergence", in: context)
        let aliceContext = try makeContext()
        let aliceClub = BookClub(name: "Sunday Pages")
        aliceClub.cloudZoneName = "BookClub-DeletionConvergence-Alice"
        aliceClub.shareIsActive = true
        aliceContext.insert(aliceClub)
        let alicePersisted = BookSubmission(
            title: "Annihilation",
            author: "Jeff VanderMeer",
            submittedBy: "Alex",
            submittedByMemberID: "member-alex",
            submittedAt: Date(timeIntervalSince1970: 1_500)
        )
        alicePersisted.selectionID = "sel-annihilation"
        aliceClub.addSubmission(alicePersisted)
        aliceContext.insert(alicePersisted)
        try aliceContext.save()

        let aliceStale = MemberShareSnapshotStore.snapshot(
            from: aliceClub,
            context: aliceContext,
            authorMemberID: "member-alex",
            authorName: "Alex",
            includeClubMeta: true,
            capturedAt: Date(timeIntervalSince1970: 2_000)
        )
        XCTAssertEqual(aliceStale.submissions.map(\.selectionID), ["sel-annihilation"])

        // Bob imports Alice's submission, then deletes it locally.
        try MemberShareSnapshotStore.merge(
            snapshots: [aliceStale],
            into: club,
            context: context,
            localMemberID: "member-bob"
        )
        let bobCopy = try XCTUnwrap(
            context.fetch(FetchDescriptor<BookSubmission>()).first { $0.selectionID == "sel-annihilation" }
        )
        BookSubmissionDetailsEditor.recordDeletion(
            bobCopy,
            in: club,
            actorMemberID: "member-bob",
            deletedAt: Date(timeIntervalSince1970: 2_500)
        )
        context.delete(bobCopy)
        try context.save()

        // Cycle 1: Bob publishes his deletion and refreshes while Alice is still stale.
        let bobRemote1 = MemberShareSnapshotStore.snapshot(
            from: club,
            context: context,
            authorMemberID: "member-bob",
            authorName: "Bob",
            includeClubMeta: false,
            capturedAt: Date(timeIntervalSince1970: 2_600)
        )
        XCTAssertEqual(bobRemote1.deletedSubmissions?.map(\.submissionSelectionID), ["sel-annihilation"])

        try MemberShareSnapshotStore.merge(
            snapshots: [aliceStale, bobRemote1],
            localSnapshot: bobRemote1,
            into: club,
            context: context,
            localMemberID: "member-bob"
        )
        XCTAssertTrue(try context.fetch(FetchDescriptor<BookSubmission>()).isEmpty)
        XCTAssertEqual(club.submissionDeletionLog.map(\.submissionSelectionID), ["sel-annihilation"])

        // Cycle 2: Bob publishes again and refreshes; the deletion must not drop or resurrect the book.
        let bobRemote2 = MemberShareSnapshotStore.snapshot(
            from: club,
            context: context,
            authorMemberID: "member-bob",
            authorName: "Bob",
            includeClubMeta: false,
            capturedAt: Date(timeIntervalSince1970: 2_700)
        )
        XCTAssertEqual(bobRemote2.deletedSubmissions?.map(\.submissionSelectionID), ["sel-annihilation"])

        try MemberShareSnapshotStore.merge(
            snapshots: [aliceStale, bobRemote2],
            localSnapshot: bobRemote2,
            into: club,
            context: context,
            localMemberID: "member-bob"
        )
        XCTAssertTrue(try context.fetch(FetchDescriptor<BookSubmission>()).isEmpty)
        XCTAssertEqual(club.submissionDeletionLog.map(\.submissionSelectionID), ["sel-annihilation"])

        // Alice merges Bob's deletion and republishes without the submission.
        try MemberShareSnapshotStore.merge(
            snapshots: [aliceStale, bobRemote2],
            into: aliceClub,
            context: aliceContext,
            localMemberID: "member-alex"
        )
        XCTAssertTrue(try aliceContext.fetch(FetchDescriptor<BookSubmission>()).isEmpty)
        let aliceConverged = MemberShareSnapshotStore.snapshot(
            from: aliceClub,
            context: aliceContext,
            authorMemberID: "member-alex",
            authorName: "Alex",
            includeClubMeta: true,
            capturedAt: Date(timeIntervalSince1970: 3_000)
        )
        XCTAssertTrue(aliceConverged.submissions.isEmpty)

        // Bob refreshes after Alice converges: local deletion log prunes cleanly.
        let bobLocal3 = MemberShareSnapshotStore.snapshot(
            from: club,
            context: context,
            authorMemberID: "member-bob",
            authorName: "Bob",
            includeClubMeta: false,
            capturedAt: Date(timeIntervalSince1970: 3_100)
        )
        try MemberShareSnapshotStore.merge(
            snapshots: [aliceConverged, bobRemote2],
            localSnapshot: bobLocal3,
            into: club,
            context: context,
            localMemberID: "member-bob"
        )
        XCTAssertTrue(club.submissionDeletionLog.isEmpty)
        let bobAfterPrune = MemberShareSnapshotStore.snapshot(
            from: club,
            context: context,
            authorMemberID: "member-bob",
            authorName: "Bob",
            includeClubMeta: false,
            capturedAt: Date(timeIntervalSince1970: 3_200)
        )
        XCTAssertEqual(bobAfterPrune.deletedSubmissions, [])
    }

    func test_statusOverrideSurvivesRepeatedPublishRefreshUntilSubmitterConverges() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-StatusConvergence", in: context)

        let aliceStale = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            submissions: [ownerSubmissionPayload(selectionID: "sel-piranesi", title: "Piranesi")]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [aliceStale],
            into: club,
            context: context,
            localMemberID: "member-bob"
        )
        let bobCopy = try XCTUnwrap(
            context.fetch(FetchDescriptor<BookSubmission>()).first { $0.selectionID == "sel-piranesi" }
        )
        let completedAt = Date(timeIntervalSince1970: 3_000)
        BookSubmissionStatusEditor.markComplete(
            bobCopy,
            in: club,
            actorMemberID: "member-bob",
            now: completedAt
        )
        try context.save()

        // Two publish + refresh cycles while Alice's snapshot still says `.proposed`.
        for tick in [3_100.0, 3_200.0] {
            let bobSnapshot = MemberShareSnapshotStore.snapshot(
                from: club,
                context: context,
                authorMemberID: "member-bob",
                authorName: "Bob",
                includeClubMeta: false,
                capturedAt: Date(timeIntervalSince1970: tick)
            )
            XCTAssertEqual(bobSnapshot.statusOverrides.map(\.submissionSelectionID), ["sel-piranesi"])

            try MemberShareSnapshotStore.merge(
                snapshots: [aliceStale, bobSnapshot],
                localSnapshot: bobSnapshot,
                into: club,
                context: context,
                localMemberID: "member-bob"
            )
            let updated = try XCTUnwrap(
                context.fetch(FetchDescriptor<BookSubmission>()).first { $0.selectionID == "sel-piranesi" }
            )
            XCTAssertEqual(updated.status, .completed)
            XCTAssertEqual(updated.completedAt, completedAt)
            XCTAssertEqual(club.statusOverrideLog.count, 1)
        }

        let bobRemote = MemberShareSnapshotStore.snapshot(
            from: club,
            context: context,
            authorMemberID: "member-bob",
            authorName: "Bob",
            includeClubMeta: false,
            capturedAt: Date(timeIntervalSince1970: 3_250)
        )

        // Alice converges, but Charlie still carries an older remote status override
        // that would outrank Alice's `initialStatusRaw` if Bob dropped his entry.
        let aliceConverged = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_300),
            authorMemberID: "member-alex",
            authorName: "Alex",
            submissions: [
                MemberShareSnapshot.SubmissionPayload(
                    selectionID: "sel-piranesi",
                    title: "Piranesi",
                    author: "Author",
                    isbn: "",
                    submittedBy: "Alex",
                    submittedByMemberID: "member-alex",
                    submittedAt: Date(timeIntervalSince1970: 1_000),
                    initialStatusRaw: BookSubmissionStatus.completed.rawValue,
                    initialPickedAt: nil,
                    initialCompletedAt: completedAt,
                    bookDescription: "",
                    publishedYear: nil,
                    coverURL: "",
                    externalProvider: "",
                    externalID: ""
                )
            ]
        )
        let charlieOlder = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_350),
            authorMemberID: "member-charlie",
            authorName: "Charlie",
            statusOverrides: [
                MemberShareSnapshot.StatusOverride(
                    submissionSelectionID: "sel-piranesi",
                    statusRaw: BookSubmissionStatus.current.rawValue,
                    pickedAt: Date(timeIntervalSince1970: 2_500),
                    completedAt: nil,
                    occurredAt: Date(timeIntervalSince1970: 2_500)
                )
            ]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [aliceConverged, bobRemote, charlieOlder],
            localSnapshot: bobRemote,
            into: club,
            context: context,
            localMemberID: "member-bob"
        )
        XCTAssertEqual(
            club.statusOverrideLog.count,
            1,
            "Bob must keep his override while Charlie still carries an older remote override"
        )

        // Once Charlie drops his stale override and Alice matches, Bob prunes cleanly.
        try MemberShareSnapshotStore.merge(
            snapshots: [aliceConverged, bobRemote],
            localSnapshot: bobRemote,
            into: club,
            context: context,
            localMemberID: "member-bob"
        )
        XCTAssertTrue(club.statusOverrideLog.isEmpty)
    }

    func test_futureSubmissionOverridesAreIgnoredAndValidOverridesStillApply() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-FutureOverrides", in: context)
        let now = Date(timeIntervalSince1970: 2_000)
        let owner = MemberShareSnapshot(
            capturedAt: now,
            authorMemberID: "member-alex",
            authorName: "Alex",
            submissions: [ownerSubmissionPayload(selectionID: "sel-piranesi", title: "Piranesi")]
        )
        let future = submissionOverrideSnapshot(
            memberID: "member-bob", revisionDate: now.addingTimeInterval(301),
            status: .current, title: "Future title"
        )
        try MemberShareSnapshotStore.merge(
            snapshots: [owner], into: club, context: context, localMemberID: "member-eve", now: now,
            notify: { _ in }
        )
        let selectionKey = BookLoomNotificationPreferences.selectionKey
        let defaults = UserDefaults.standard
        let previousPreference = defaults.object(forKey: selectionKey)
        defaults.set(true, forKey: selectionKey)
        defer { defaults.set(previousPreference, forKey: selectionKey) }
        var events: [BookLoomNotificationEvent] = []
        try MemberShareSnapshotStore.merge(
            snapshots: [owner, future], into: club, context: context, localMemberID: "member-eve", now: now,
            notify: { events.append(contentsOf: $0) }
        )
        let submission = try XCTUnwrap(club.submissions?.first)
        XCTAssertEqual(submission.status, .proposed)
        XCTAssertEqual(submission.title, "Piranesi")
        XCTAssertEqual(submission.coverURL, "")
        XCTAssertFalse(events.contains { $0.kind == .selection })

        let valid = submissionOverrideSnapshot(
            memberID: "member-dana", revisionDate: now.addingTimeInterval(300),
            status: .current, title: "Revised title"
        )
        try MemberShareSnapshotStore.merge(
            snapshots: [owner, future, valid], into: club, context: context, localMemberID: "member-eve", now: now,
            notify: { events.append(contentsOf: $0) }
        )
        XCTAssertEqual(submission.status, .current)
        XCTAssertEqual(submission.title, "Revised title")
        XCTAssertEqual(submission.coverURL, "https://example.com/member-dana.jpg")
        XCTAssertTrue(events.contains { $0.kind == .selection })

        events.removeAll()
        try MemberShareSnapshotStore.merge(
            snapshots: [owner, future, valid], into: club, context: context, localMemberID: "member-eve", now: now,
            notify: { events.append(contentsOf: $0) }
        )
        XCTAssertFalse(events.contains { $0.kind == .selection })
    }

    func test_futureSubmissionOverridesCannotReplaceOrPrunePendingLocalOverrides() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-FutureOverrideConvergence", in: context)
        let now = Date(timeIntervalSince1970: 2_000)
        let owner = MemberShareSnapshot(
            capturedAt: now,
            authorMemberID: "member-alex",
            authorName: "Alex",
            submissions: [ownerSubmissionPayload(selectionID: "sel-piranesi", title: "Piranesi")]
        )
        let local = submissionOverrideSnapshot(
            memberID: "member-eve", revisionDate: now,
            status: .current, title: "Pending title"
        )
        let localStatus = try XCTUnwrap(local.statusOverrides.first)
        let localDetails = try XCTUnwrap(local.detailsOverrides?.first)
        club.recordStatusOverride(StatusOverrideEntry(
            submissionSelectionID: localStatus.submissionSelectionID,
            statusRaw: localStatus.statusRaw,
            pickedAt: localStatus.pickedAt,
            completedAt: localStatus.completedAt,
            occurredAt: localStatus.occurredAt,
            actorMemberID: local.authorMemberID
        ))
        club.recordSubmissionDetailsOverride(SubmissionDetailsOverrideEntry(
            submissionSelectionID: localDetails.submissionSelectionID,
            title: localDetails.title,
            author: localDetails.author,
            isbn: localDetails.isbn,
            bookDescription: localDetails.bookDescription,
            publishedYear: localDetails.publishedYear,
            coverURL: localDetails.coverURL,
            externalProvider: localDetails.externalProvider,
            externalID: localDetails.externalID,
            updatedAt: localDetails.updatedAt,
            actorMemberID: localDetails.actorMemberID
        ))
        let expectedStatusLog = club.statusOverrideLog
        let expectedDetailsLog = club.submissionDetailsOverrideLog
        let sameAuthor = submissionOverrideSnapshot(
            memberID: "member-eve", revisionDate: .distantFuture,
            status: .completed, title: "Future title from another device"
        )
        let anotherAuthor = submissionOverrideSnapshot(
            memberID: "member-bob", revisionDate: .distantFuture,
            status: .completed, title: "Future title from another member"
        )

        for preservingMemberIDs: Set<String> in [["member-missing"], []] {
            try MemberShareSnapshotStore.merge(
                snapshots: [owner, sameAuthor, anotherAuthor], localSnapshot: local,
                into: club, context: context, localMemberID: local.authorMemberID, now: now,
                preservingMemberIDs: preservingMemberIDs, notify: { _ in }
            )
            let submission = try XCTUnwrap(club.submissions?.first)
            XCTAssertEqual(submission.status, .current)
            XCTAssertEqual(submission.title, "Pending title")
            XCTAssertEqual(club.statusOverrideLog, expectedStatusLog)
            XCTAssertEqual(club.submissionDetailsOverrideLog, expectedDetailsLog)
        }
    }

    func test_equalSubmissionOverrideRevisionsResolveIndependentlyOfSnapshotOrder() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-EqualSubmissionRevisions", in: context)
        let now = Date(timeIntervalSince1970: 2_000)
        let owner = MemberShareSnapshot(
            capturedAt: now,
            authorMemberID: "member-alex",
            authorName: "Alex",
            submissions: [ownerSubmissionPayload(selectionID: "sel-piranesi", title: "Piranesi")]
        )
        let bob = submissionOverrideSnapshot(
            memberID: "member-bob", revisionDate: now, status: .completed, title: "Bob's title"
        )
        let eve = submissionOverrideSnapshot(
            memberID: "member-eve", revisionDate: now, status: .current, title: "Eve's title"
        )

        for snapshots in [[owner, bob, eve], [owner, eve, bob]] {
            try MemberShareSnapshotStore.merge(
                snapshots: snapshots, into: club, context: context, localMemberID: "member-alex", now: now,
                notify: { _ in }
            )
            let submission = try XCTUnwrap(club.submissions?.first)
            XCTAssertEqual(submission.status, .current)
            XCTAssertEqual(submission.title, "Eve's title")
        }
    }

    func test_futureSnapshotCaptureDoesNotSilenceSubsequentRatingsAndNotes() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-FutureCapture", in: context)
        let now = Date(timeIntervalSince1970: 2_000)
        let future = MemberShareSnapshot(
            capturedAt: .distantFuture, authorMemberID: "member-bob", authorName: "Bob"
        )
        let discussionKey = BookLoomNotificationPreferences.discussionKey
        let defaults = UserDefaults.standard
        let previousPreference = defaults.object(forKey: discussionKey)
        defaults.set(true, forKey: discussionKey)
        defer { defaults.set(previousPreference, forKey: discussionKey) }

        try MemberShareSnapshotStore.merge(
            snapshots: [future], into: club, context: context, localMemberID: "member-eve", now: now,
            notify: { _ in }
        )
        XCTAssertEqual(club.lastSharedSnapshotAt, now)

        // A future-only refresh must leave a cutoff that subsequent activity can pass.
        let activityAt = now.addingTimeInterval(25)
        let activity = MemberShareSnapshot(
            capturedAt: activityAt,
            authorMemberID: "member-alex",
            authorName: "Alex",
            submissions: [
                ownerSubmissionPayload(selectionID: "book-rated", title: "Rated Book"),
                ownerSubmissionPayload(selectionID: "book-noted", title: "Noted Book")
            ],
            ratings: [MemberShareSnapshot.RatingPayload(
                submissionSelectionID: "book-rated", memberID: "member-alex", memberName: "Alex",
                stars: 5, createdAt: activityAt
            )],
            notes: [MemberShareSnapshot.NotePayload(
                submissionSelectionID: "book-noted", memberID: "member-alex", memberName: "Alex",
                text: "Good read", createdAt: activityAt
            )]
        )
        var events: [BookLoomNotificationEvent] = []
        try MemberShareSnapshotStore.merge(
            snapshots: [future, activity], into: club, context: context, localMemberID: "member-eve",
            now: now.addingTimeInterval(50), notify: { events.append(contentsOf: $0) }
        )
        XCTAssertEqual(club.lastSharedSnapshotAt, activityAt)
        XCTAssertEqual(Set(events.filter { $0.kind == .discussion }.map(\.body)), [
            "Rated Book has new ratings or notes.",
            "Noted Book has new ratings or notes."
        ])

        // Simulate a cursor persisted by a client before it bounded capture time.
        club.lastSharedSnapshotAt = .distantFuture
        let recovered = MemberShareSnapshot(
            capturedAt: .distantFuture,
            authorMemberID: "member-bob",
            authorName: "Bob",
            notes: [MemberShareSnapshot.NotePayload(
                submissionSelectionID: "book-rated", memberID: "member-bob", memberName: "Bob",
                text: "I read it too", createdAt: activityAt.addingTimeInterval(10)
            )]
        )
        events.removeAll()
        try MemberShareSnapshotStore.merge(
            snapshots: [recovered, activity], into: club, context: context, localMemberID: "member-eve",
            now: now.addingTimeInterval(50), notify: { events.append(contentsOf: $0) }
        )
        XCTAssertEqual(club.lastSharedSnapshotAt, activityAt)
        XCTAssertEqual(events.filter { $0.kind == .discussion }.map(\.body), ["Rated Book has new ratings or notes."])

        events.removeAll()
        try MemberShareSnapshotStore.merge(
            snapshots: [recovered, activity], into: club, context: context, localMemberID: "member-eve",
            now: now.addingTimeInterval(50), notify: { events.append(contentsOf: $0) }
        )
        XCTAssertFalse(events.contains { $0.kind == .discussion })

        // An older snapshot can temporarily remove Alex's activity. Its replay
        // should still be quiet when the later copy brings those rows back.
        let older = MemberShareSnapshot(
            capturedAt: now,
            authorMemberID: "member-alex",
            authorName: "Alex",
            submissions: activity.submissions
        )
        try MemberShareSnapshotStore.merge(
            snapshots: [older, recovered], into: club, context: context, localMemberID: "member-eve",
            now: now.addingTimeInterval(50), notify: { _ in }
        )
        XCTAssertEqual(club.lastSharedSnapshotAt, activityAt)
        XCTAssertTrue(club.submissions?.first { $0.selectionID == "book-rated" }?.ratings?.isEmpty == true)
        XCTAssertTrue(club.submissions?.first { $0.selectionID == "book-noted" }?.notes?.isEmpty == true)
        try MemberShareSnapshotStore.merge(
            snapshots: [activity, recovered], into: club, context: context, localMemberID: "member-eve",
            now: now.addingTimeInterval(50), notify: { events.append(contentsOf: $0) }
        )
        XCTAssertFalse(events.contains { $0.kind == .discussion })
    }

    func test_impossiblePickDatesCannotDemoteARealPick() throws {
        enum BadDate: CaseIterable {
            case completedOverride, completedPayload, currentSubmittedAt, preservedLocal
        }
        let now = Date(timeIntervalSince1970: 100_000)
        for badDate in BadDate.allCases {
            let context = try makeContext()
            let club = try makeJoinedClub(zone: "BookClub-BadPick-\(UUID().uuidString)", in: context)
            if badDate == .preservedLocal {
                let local = BookSubmission(
                    title: "Unpublished", submittedByMemberID: "member-eve", status: .completed
                )
                local.selectionID = "sel-local"
                local.pickedAt = .distantFuture
                context.insert(local)
                club.addSubmission(local)
            }
            let bad: MemberShareSnapshot.SubmissionPayload = switch badDate {
            case .completedPayload:
                pickPayload("sel-bad", status: .completed, pickedAt: .distantFuture)
            case .currentSubmittedAt:
                pickPayload("sel-bad", status: .current, submittedAt: .distantFuture)
            case .completedOverride, .preservedLocal:
                pickPayload("sel-bad")
            }
            let owner = MemberShareSnapshot(
                capturedAt: now, authorMemberID: "member-alex", authorName: "Alex",
                submissions: [pickPayload("sel-legit"), bad]
            )
            let hostile = MemberShareSnapshot(
                capturedAt: now, authorMemberID: "member-bob", authorName: "Bob",
                statusOverrides: badDate == .completedOverride ? [.init(
                    submissionSelectionID: "sel-bad", statusRaw: BookSubmissionStatus.completed.rawValue,
                    pickedAt: .distantFuture, completedAt: now, occurredAt: now
                )] : []
            )
            // The pick, then the same book picked again a day later.
            for pickedAt in [now.addingTimeInterval(-60), now.addingTimeInterval(86_400)] {
                let pick = MemberShareSnapshot(
                    capturedAt: pickedAt, authorMemberID: "member-sam", authorName: "Sam",
                    statusOverrides: [.init(
                        submissionSelectionID: "sel-legit", statusRaw: BookSubmissionStatus.current.rawValue,
                        pickedAt: pickedAt, completedAt: nil, occurredAt: pickedAt
                    )]
                )
                try MemberShareSnapshotStore.merge(
                    snapshots: [owner, hostile, pick], into: club, context: context,
                    localMemberID: "member-eve", now: max(now, pickedAt), notify: { _ in }
                )
                XCTAssertEqual(club.sections.current?.selectionID, "sel-legit", "\(badDate)")
            }
        }
    }

    func test_anotherMemberCanPickAfterAFastClockPick() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-FastClock", in: context)
        let now = Date(timeIntervalSince1970: 100_000)
        let fast = now.addingTimeInterval(2 * 86_400)
        let owner = MemberShareSnapshot(
            capturedAt: now, authorMemberID: "member-alex", authorName: "Alex",
            submissions: [pickPayload("sel-legit"), pickPayload("sel-fast", status: .current, pickedAt: fast)]
        )
        func merge(_ snapshots: [MemberShareSnapshot], at date: Date) throws {
            try MemberShareSnapshotStore.merge(
                snapshots: snapshots, into: club, context: context, localMemberID: "member-eve", now: date,
                notify: { _ in }
            )
        }
        try merge([owner], at: now)
        XCTAssertEqual(club.sections.current?.selectionID, "sel-fast")

        let later = now.addingTimeInterval(3_600)
        let winner = try XCTUnwrap(club.allSubmissions.first { $0.selectionID == "sel-legit" })
        SelectionPollCoordinator.promoteWinner(winner, in: club, pickedAt: later, actorMemberID: "member-eve")
        let eve = MemberShareSnapshotStore.snapshot(
            from: club, context: context, authorMemberID: "member-eve", authorName: "Eve",
            includeClubMeta: false, capturedAt: later
        )
        try merge([owner, eve], at: later)
        XCTAssertEqual(club.sections.current?.selectionID, "sel-legit")
    }

    func test_completingABookWithAFuturePickDateRecordsNoPickDate() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-FutureCompletion", in: context)
        let now = Date(timeIntervalSince1970: 100_000)
        let submission = BookSubmission(title: "Fast", status: .current)
        submission.pickedAt = now.addingTimeInterval(86_400)
        context.insert(submission)
        club.addSubmission(submission)

        BookSubmissionStatusEditor.markComplete(submission, in: club, actorMemberID: "member-eve", now: now)

        XCTAssertNil(submission.pickedAt)
        let entry = try XCTUnwrap(club.statusOverrideLog.first)
        XCTAssertEqual(entry.statusRaw, BookSubmissionStatus.completed.rawValue)
        XCTAssertNil(entry.pickedAt)
    }

    private func pickPayload(
        _ selectionID: String,
        status: BookSubmissionStatus = .proposed,
        submittedAt: Date = Date(timeIntervalSince1970: 1_000),
        pickedAt: Date? = nil
    ) -> MemberShareSnapshot.SubmissionPayload {
        MemberShareSnapshot.SubmissionPayload(
            selectionID: selectionID, title: selectionID, author: "Author", isbn: "",
            submittedBy: "Alex", submittedByMemberID: "member-alex", submittedAt: submittedAt,
            initialStatusRaw: status.rawValue, initialPickedAt: pickedAt, initialCompletedAt: nil,
            bookDescription: "", publishedYear: nil, coverURL: "", externalProvider: "", externalID: ""
        )
    }

    private func submissionOverrideSnapshot(
        memberID: String, revisionDate: Date, status: BookSubmissionStatus, title: String
    ) -> MemberShareSnapshot {
        MemberShareSnapshot(
            capturedAt: revisionDate,
            authorMemberID: memberID,
            authorName: memberID,
            statusOverrides: [MemberShareSnapshot.StatusOverride(
                submissionSelectionID: "sel-piranesi", statusRaw: status.rawValue,
                pickedAt: revisionDate, completedAt: status == .completed ? revisionDate : nil,
                occurredAt: revisionDate
            )],
            detailsOverrides: [MemberShareSnapshot.SubmissionDetailsOverride(
                submissionSelectionID: "sel-piranesi", title: title, author: "Author", isbn: "",
                bookDescription: "", publishedYear: nil, coverURL: "https://example.com/\(memberID).jpg",
                externalProvider: "", externalID: "", updatedAt: revisionDate, actorMemberID: memberID
            )]
        )
    }

    func test_statusOverridePrunedWhenSupersededByStrictlyNewerRemoteOverride() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-StatusSuperseded", in: context)

        let aliceStale = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            submissions: [ownerSubmissionPayload(selectionID: "sel-piranesi", title: "Piranesi")]
        )
        let bobEntry = StatusOverrideEntry(
            submissionSelectionID: "sel-piranesi",
            statusRaw: BookSubmissionStatus.current.rawValue,
            pickedAt: Date(timeIntervalSince1970: 3_000),
            completedAt: nil,
            occurredAt: Date(timeIntervalSince1970: 3_000),
            actorMemberID: "member-bob"
        )
        club.recordStatusOverride(bobEntry)
        let bobRemote = MemberShareSnapshotStore.snapshot(
            from: club,
            context: context,
            authorMemberID: "member-bob",
            authorName: "Bob",
            includeClubMeta: false,
            capturedAt: Date(timeIntervalSince1970: 3_100)
        )
        let charlieNewer = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_600),
            authorMemberID: "member-charlie",
            authorName: "Charlie",
            statusOverrides: [
                MemberShareSnapshot.StatusOverride(
                    submissionSelectionID: "sel-piranesi",
                    statusRaw: BookSubmissionStatus.completed.rawValue,
                    pickedAt: Date(timeIntervalSince1970: 3_000),
                    completedAt: Date(timeIntervalSince1970: 3_500),
                    occurredAt: Date(timeIntervalSince1970: 3_500)
                )
            ]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [aliceStale, bobRemote, charlieNewer],
            localSnapshot: bobRemote,
            into: club,
            context: context,
            localMemberID: "member-bob"
        )

        let updated = try XCTUnwrap(
            context.fetch(FetchDescriptor<BookSubmission>()).first { $0.selectionID == "sel-piranesi" }
        )
        XCTAssertEqual(updated.status, .completed)
        XCTAssertTrue(club.statusOverrideLog.isEmpty)
    }

    func test_detailsOverrideSurvivesRepeatedPublishRefreshUntilAllFieldsConverge() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-DetailsConvergence", in: context)

        let aliceStalePayload = MemberShareSnapshot.SubmissionPayload(
            selectionID: "sel-piranesi",
            title: "Piranesi",
            author: "Susanna Clarke",
            isbn: "9781635575637",
            submittedBy: "Alex",
            submittedByMemberID: "member-alex",
            submittedAt: Date(timeIntervalSince1970: 1_000),
            initialStatusRaw: BookSubmissionStatus.proposed.rawValue,
            initialPickedAt: nil,
            initialCompletedAt: nil,
            bookDescription: "Original description",
            publishedYear: 2020,
            coverURL: "https://example.com/old.jpg",
            externalProvider: "Open Library",
            externalID: "OL1"
        )
        let aliceStale = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            submissions: [aliceStalePayload]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [aliceStale],
            into: club,
            context: context,
            localMemberID: "member-bob"
        )
        let bobCopy = try XCTUnwrap(
            context.fetch(FetchDescriptor<BookSubmission>()).first { $0.selectionID == "sel-piranesi" }
        )
        bobCopy.title = "Piranesi: Collector's Edition"
        bobCopy.author = "S. Clarke"
        bobCopy.isbn = "9780000000001"
        bobCopy.bookDescription = "Expanded notes."
        bobCopy.publishedYear = 2021
        bobCopy.coverURL = "https://example.com/new.jpg"
        bobCopy.externalProvider = "Google Books"
        bobCopy.externalID = "gb-99"
        BookSubmissionDetailsEditor.recordDetailsOverride(
            bobCopy,
            in: club,
            actorMemberID: "member-bob",
            updatedAt: Date(timeIntervalSince1970: 3_000)
        )
        try context.save()

        // Two publish + refresh cycles while Alice is stale.
        for tick in [3_100.0, 3_200.0] {
            let bobSnapshot = MemberShareSnapshotStore.snapshot(
                from: club,
                context: context,
                authorMemberID: "member-bob",
                authorName: "Bob",
                includeClubMeta: false,
                capturedAt: Date(timeIntervalSince1970: tick)
            )
            XCTAssertEqual(bobSnapshot.detailsOverrides?.count, 1)

            try MemberShareSnapshotStore.merge(
                snapshots: [aliceStale, bobSnapshot],
                localSnapshot: bobSnapshot,
                into: club,
                context: context,
                localMemberID: "member-bob"
            )
            let updated = try XCTUnwrap(
                context.fetch(FetchDescriptor<BookSubmission>()).first { $0.selectionID == "sel-piranesi" }
            )
            XCTAssertEqual(updated.title, "Piranesi: Collector's Edition")
            XCTAssertEqual(updated.externalID, "gb-99")
            XCTAssertEqual(club.submissionDetailsOverrideLog.count, 1)
        }

        let bobRemote = MemberShareSnapshotStore.snapshot(
            from: club,
            context: context,
            authorMemberID: "member-bob",
            authorName: "Bob",
            includeClubMeta: false,
            capturedAt: Date(timeIntervalSince1970: 3_250)
        )

        // Partial convergence (title matches, coverURL still stale) must not prune.
        let alicePartial = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_300),
            authorMemberID: "member-alex",
            authorName: "Alex",
            submissions: [
                MemberShareSnapshot.SubmissionPayload(
                    selectionID: "sel-piranesi",
                    title: "Piranesi: Collector's Edition",
                    author: "S. Clarke",
                    isbn: "9780000000001",
                    submittedBy: "Alex",
                    submittedByMemberID: "member-alex",
                    submittedAt: Date(timeIntervalSince1970: 1_000),
                    initialStatusRaw: BookSubmissionStatus.proposed.rawValue,
                    initialPickedAt: nil,
                    initialCompletedAt: nil,
                    bookDescription: "Expanded notes.",
                    publishedYear: 2021,
                    coverURL: "https://example.com/old.jpg",
                    externalProvider: "Google Books",
                    externalID: "gb-99"
                )
            ]
        )
        try MemberShareSnapshotStore.merge(
            snapshots: [alicePartial, bobRemote],
            localSnapshot: bobRemote,
            into: club,
            context: context,
            localMemberID: "member-bob"
        )
        XCTAssertEqual(club.submissionDetailsOverrideLog.count, 1)

        // Full convergence on Alice's payload still waits while Charlie has an older override.
        let aliceConverged = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_400),
            authorMemberID: "member-alex",
            authorName: "Alex",
            submissions: [
                MemberShareSnapshot.SubmissionPayload(
                    selectionID: "sel-piranesi",
                    title: "Piranesi: Collector's Edition",
                    author: "S. Clarke",
                    isbn: "9780000000001",
                    submittedBy: "Alex",
                    submittedByMemberID: "member-alex",
                    submittedAt: Date(timeIntervalSince1970: 1_000),
                    initialStatusRaw: BookSubmissionStatus.proposed.rawValue,
                    initialPickedAt: nil,
                    initialCompletedAt: nil,
                    bookDescription: "Expanded notes.",
                    publishedYear: 2021,
                    coverURL: "https://example.com/new.jpg",
                    externalProvider: "Google Books",
                    externalID: "gb-99"
                )
            ]
        )
        let charlieOlder = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_450),
            authorMemberID: "member-charlie",
            authorName: "Charlie",
            detailsOverrides: [
                MemberShareSnapshot.SubmissionDetailsOverride(
                    submissionSelectionID: "sel-piranesi",
                    title: "Old Charlie Edit",
                    author: "Susanna Clarke",
                    isbn: "",
                    bookDescription: "",
                    publishedYear: 2020,
                    coverURL: "",
                    externalProvider: "",
                    externalID: "",
                    updatedAt: Date(timeIntervalSince1970: 2_500),
                    actorMemberID: "member-charlie"
                )
            ]
        )
        try MemberShareSnapshotStore.merge(
            snapshots: [aliceConverged, bobRemote, charlieOlder],
            localSnapshot: bobRemote,
            into: club,
            context: context,
            localMemberID: "member-bob"
        )
        XCTAssertEqual(club.submissionDetailsOverrideLog.count, 1)

        // Once Charlie drops his older override, Bob prunes cleanly.
        try MemberShareSnapshotStore.merge(
            snapshots: [aliceConverged, bobRemote],
            localSnapshot: bobRemote,
            into: club,
            context: context,
            localMemberID: "member-bob"
        )
        XCTAssertTrue(club.submissionDetailsOverrideLog.isEmpty)
    }

    func test_detailsOverridePrunedWhenSupersededByStrictlyNewerRemoteOverride() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-DetailsSuperseded", in: context)

        let aliceStale = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            submissions: [ownerSubmissionPayload(selectionID: "sel-piranesi", title: "Piranesi")]
        )
        club.recordSubmissionDetailsOverride(
            SubmissionDetailsOverrideEntry(
                submissionSelectionID: "sel-piranesi",
                title: "Bob Edit",
                author: "Author",
                isbn: "",
                bookDescription: "",
                publishedYear: nil,
                coverURL: "",
                externalProvider: "",
                externalID: "",
                updatedAt: Date(timeIntervalSince1970: 3_000),
                actorMemberID: "member-bob"
            )
        )
        let bobRemote = MemberShareSnapshotStore.snapshot(
            from: club,
            context: context,
            authorMemberID: "member-bob",
            authorName: "Bob",
            includeClubMeta: false,
            capturedAt: Date(timeIntervalSince1970: 3_100)
        )
        let charlieNewer = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_600),
            authorMemberID: "member-charlie",
            authorName: "Charlie",
            detailsOverrides: [
                MemberShareSnapshot.SubmissionDetailsOverride(
                    submissionSelectionID: "sel-piranesi",
                    title: "Charlie Newer Edit",
                    author: "Author",
                    isbn: "",
                    bookDescription: "",
                    publishedYear: nil,
                    coverURL: "",
                    externalProvider: "",
                    externalID: "",
                    updatedAt: Date(timeIntervalSince1970: 3_500),
                    actorMemberID: "member-charlie"
                )
            ]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [aliceStale, bobRemote, charlieNewer],
            localSnapshot: bobRemote,
            into: club,
            context: context,
            localMemberID: "member-bob"
        )

        let updated = try XCTUnwrap(
            context.fetch(FetchDescriptor<BookSubmission>()).first { $0.selectionID == "sel-piranesi" }
        )
        XCTAssertEqual(updated.title, "Charlie Newer Edit")
        XCTAssertTrue(club.submissionDetailsOverrideLog.isEmpty)
    }

    func test_offlineLocalSnapshotOverridesAreNeverPrunedBeforeUpload() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-OfflineOverrides", in: context)

        let aliceStale = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            submissions: [
                ownerSubmissionPayload(selectionID: "sel-status", title: "Status Book"),
                ownerSubmissionPayload(selectionID: "sel-details", title: "Details Book"),
                ownerSubmissionPayload(selectionID: "sel-delete", title: "Delete Book")
            ]
        )
        try MemberShareSnapshotStore.merge(
            snapshots: [aliceStale],
            into: club,
            context: context,
            localMemberID: "member-bob"
        )

        let byID = Dictionary(
            uniqueKeysWithValues: try context.fetch(FetchDescriptor<BookSubmission>()).map { ($0.selectionID, $0) }
        )
        let statusBook = try XCTUnwrap(byID["sel-status"])
        let detailsBook = try XCTUnwrap(byID["sel-details"])
        let deleteBook = try XCTUnwrap(byID["sel-delete"])

        BookSubmissionStatusEditor.markComplete(
            statusBook,
            in: club,
            actorMemberID: "member-bob",
            now: Date(timeIntervalSince1970: 3_000)
        )
        detailsBook.title = "Offline Edited Title"
        BookSubmissionDetailsEditor.recordDetailsOverride(
            detailsBook,
            in: club,
            actorMemberID: "member-bob",
            updatedAt: Date(timeIntervalSince1970: 3_000)
        )
        BookSubmissionDetailsEditor.recordDeletion(
            deleteBook,
            in: club,
            actorMemberID: "member-bob",
            deletedAt: Date(timeIntervalSince1970: 3_000)
        )
        context.delete(deleteBook)
        try context.save()

        let bobLocalOffline = MemberShareSnapshotStore.snapshot(
            from: club,
            context: context,
            authorMemberID: "member-bob",
            authorName: "Bob",
            includeClubMeta: false,
            capturedAt: Date(timeIntervalSince1970: 3_100)
        )

        // Relaunch refresh runs before Bob's offline publish succeeds.
        try MemberShareSnapshotStore.merge(
            snapshots: [aliceStale],
            localSnapshot: bobLocalOffline,
            into: club,
            context: context,
            localMemberID: "member-bob"
        )
        XCTAssertEqual(club.statusOverrideLog.count, 1)
        XCTAssertEqual(club.submissionDetailsOverrideLog.count, 1)
        XCTAssertEqual(club.submissionDeletionLog.count, 1)

        let afterRefresh = Dictionary(
            uniqueKeysWithValues: try context.fetch(FetchDescriptor<BookSubmission>()).map { ($0.selectionID, $0) }
        )
        XCTAssertEqual(afterRefresh["sel-status"]?.status, .completed)
        XCTAssertEqual(afterRefresh["sel-details"]?.title, "Offline Edited Title")
        XCTAssertNil(afterRefresh["sel-delete"])

        // Merging with zero remote snapshots and only `localSnapshot` must also never prune.
        try MemberShareSnapshotStore.merge(
            snapshots: [],
            localSnapshot: bobLocalOffline,
            into: club,
            context: context,
            localMemberID: "member-bob"
        )
        XCTAssertEqual(club.statusOverrideLog.count, 1)
        XCTAssertEqual(club.submissionDetailsOverrideLog.count, 1)
        XCTAssertEqual(club.submissionDeletionLog.count, 1)

        // Offline move-back to Alice's original `.proposed` status must not prune while
        // Bob's stale remote snapshot in CloudKit still holds an older `.current` override.
        let bobStaleRemote = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_500),
            authorMemberID: "member-bob",
            authorName: "Bob",
            statusOverrides: [
                MemberShareSnapshot.StatusOverride(
                    submissionSelectionID: "sel-status",
                    statusRaw: BookSubmissionStatus.current.rawValue,
                    pickedAt: Date(timeIntervalSince1970: 2_500),
                    completedAt: nil,
                    occurredAt: Date(timeIntervalSince1970: 2_500)
                )
            ]
        )
        BookSubmissionStatusEditor.moveToProposals(
            try XCTUnwrap(afterRefresh["sel-status"]),
            in: club,
            actorMemberID: "member-bob",
            now: Date(timeIntervalSince1970: 3_500)
        )
        let bobLocalRevert = MemberShareSnapshotStore.snapshot(
            from: club,
            context: context,
            authorMemberID: "member-bob",
            authorName: "Bob",
            includeClubMeta: false,
            capturedAt: Date(timeIntervalSince1970: 3_600)
        )
        try MemberShareSnapshotStore.merge(
            snapshots: [aliceStale, bobStaleRemote],
            localSnapshot: bobLocalRevert,
            into: club,
            context: context,
            localMemberID: "member-bob"
        )
        XCTAssertEqual(
            club.statusOverrideLog.count,
            1,
            "An offline revert must not prune while an older remote override from the same actor still exists"
        )
        XCTAssertEqual(club.statusOverrideLog.first?.statusRaw, BookSubmissionStatus.proposed.rawValue)
    }

    func test_overridePruningSkippedWhilePreservingMemberIDsIsNonEmpty() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-PreservingMembers", in: context)

        club.recordStatusOverride(
            StatusOverrideEntry(
                submissionSelectionID: "sel-missing-alice",
                statusRaw: BookSubmissionStatus.completed.rawValue,
                pickedAt: nil,
                completedAt: Date(timeIntervalSince1970: 3_000),
                occurredAt: Date(timeIntervalSince1970: 3_000),
                actorMemberID: "member-bob"
            )
        )
        club.recordSubmissionDetailsOverride(
            SubmissionDetailsOverrideEntry(
                submissionSelectionID: "sel-missing-alice",
                title: "Updated Title",
                author: "Author",
                isbn: "",
                bookDescription: "",
                publishedYear: nil,
                coverURL: "",
                externalProvider: "",
                externalID: "",
                updatedAt: Date(timeIntervalSince1970: 3_000),
                actorMemberID: "member-bob"
            )
        )
        club.recordSubmissionDeletion(
            SubmissionDeletionEntry(
                submissionSelectionID: "sel-missing-alice",
                deletedAt: Date(timeIntervalSince1970: 3_000),
                actorMemberID: "member-bob"
            )
        )

        let ownerOnly = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 4_000),
            authorMemberID: "member-owner",
            authorName: "Owner",
            submissions: []
        )

        // Alice is temporarily missing from CloudKit results (`preservingMemberIDs` non-empty).
        // Even though `sel-missing-alice` is absent from `ownerOnly`, nothing may be pruned.
        try MemberShareSnapshotStore.merge(
            snapshots: [ownerOnly],
            into: club,
            context: context,
            localMemberID: "member-bob",
            preservingMemberIDs: ["member-alice"]
        )
        XCTAssertEqual(club.statusOverrideLog.count, 1)
        XCTAssertEqual(club.submissionDetailsOverrideLog.count, 1)
        XCTAssertEqual(club.submissionDeletionLog.count, 1)

        // Once all bound participants are accounted for (`preservingMemberIDs` empty)
        // and the submission is genuinely gone from remote snapshots, all three prune cleanly.
        try MemberShareSnapshotStore.merge(
            snapshots: [ownerOnly],
            into: club,
            context: context,
            localMemberID: "member-bob",
            preservingMemberIDs: []
        )
        XCTAssertTrue(club.statusOverrideLog.isEmpty)
        XCTAssertTrue(club.submissionDetailsOverrideLog.isEmpty)
        XCTAssertTrue(club.submissionDeletionLog.isEmpty)
    }

    func test_overrideRetainedWhenSecondSnapshotDuplicatesSelectionIDWithMatchingPayload() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-AmbiguousPayload", in: context)
        let timestamp = Date(timeIntervalSince1970: 3_000)

        club.recordStatusOverride(
            StatusOverrideEntry(
                submissionSelectionID: "sel-piranesi",
                statusRaw: BookSubmissionStatus.completed.rawValue,
                pickedAt: nil,
                completedAt: timestamp,
                occurredAt: timestamp,
                actorMemberID: "member-bob"
            )
        )
        club.recordSubmissionDetailsOverride(
            SubmissionDetailsOverrideEntry(
                submissionSelectionID: "sel-piranesi",
                title: "Piranesi: Updated",
                author: "Author",
                isbn: "",
                bookDescription: "",
                publishedYear: nil,
                coverURL: "",
                externalProvider: "",
                externalID: "",
                updatedAt: timestamp,
                actorMemberID: "member-bob"
            )
        )

        // Submitter Alice still carries stale fields, while a second snapshot
        // duplicates the selection ID with matching fields.
        let aliceStale = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            submissions: [ownerSubmissionPayload(selectionID: "sel-piranesi", title: "Piranesi")]
        )
        let charlieDuplicate = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_100),
            authorMemberID: "member-charlie",
            authorName: "Charlie",
            submissions: [
                MemberShareSnapshot.SubmissionPayload(
                    selectionID: "sel-piranesi",
                    title: "Piranesi: Updated",
                    author: "Author",
                    isbn: "",
                    submittedBy: "Alex",
                    submittedByMemberID: "member-alex",
                    submittedAt: Date(timeIntervalSince1970: 1_000),
                    initialStatusRaw: BookSubmissionStatus.completed.rawValue,
                    initialPickedAt: nil,
                    initialCompletedAt: timestamp,
                    bookDescription: "",
                    publishedYear: nil,
                    coverURL: "",
                    externalProvider: "",
                    externalID: ""
                )
            ]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [aliceStale, charlieDuplicate],
            into: club,
            context: context,
            localMemberID: "member-bob"
        )

        XCTAssertEqual(club.statusOverrideLog.count, 1)
        XCTAssertEqual(club.submissionDetailsOverrideLog.count, 1)
    }

    func test_identicalOverridesFromDifferentAuthorsAtSameTimestampPruneAfterConvergence() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-IdenticalTie", in: context)
        let timestamp = Date(timeIntervalSince1970: 3_000)

        club.recordStatusOverride(
            StatusOverrideEntry(
                submissionSelectionID: "sel-piranesi",
                statusRaw: BookSubmissionStatus.completed.rawValue,
                pickedAt: nil,
                completedAt: timestamp,
                occurredAt: timestamp,
                actorMemberID: "member-bob"
            )
        )
        club.recordSubmissionDetailsOverride(
            SubmissionDetailsOverrideEntry(
                submissionSelectionID: "sel-piranesi",
                title: "Piranesi: Deluxe",
                author: "Susanna Clarke",
                isbn: "9781635575637",
                bookDescription: "Updated",
                publishedYear: 2021,
                coverURL: "https://example.com/new.jpg",
                externalProvider: "Google Books",
                externalID: "gb-1",
                updatedAt: timestamp,
                actorMemberID: "member-bob"
            )
        )

        let aliceConverged = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_500),
            authorMemberID: "member-alex",
            authorName: "Alex",
            submissions: [
                MemberShareSnapshot.SubmissionPayload(
                    selectionID: "sel-piranesi",
                    title: "Piranesi: Deluxe",
                    author: "Susanna Clarke",
                    isbn: "9781635575637",
                    submittedBy: "Alex",
                    submittedByMemberID: "member-alex",
                    submittedAt: Date(timeIntervalSince1970: 1_000),
                    initialStatusRaw: BookSubmissionStatus.completed.rawValue,
                    initialPickedAt: nil,
                    initialCompletedAt: timestamp,
                    bookDescription: "Updated",
                    publishedYear: 2021,
                    coverURL: "https://example.com/new.jpg",
                    externalProvider: "Google Books",
                    externalID: "gb-1"
                )
            ]
        )
        let bobRemote = MemberShareSnapshotStore.snapshot(
            from: club,
            context: context,
            authorMemberID: "member-bob",
            authorName: "Bob",
            includeClubMeta: false,
            capturedAt: Date(timeIntervalSince1970: 3_100)
        )
        let charlieIdentical = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_200),
            authorMemberID: "member-charlie",
            authorName: "Charlie",
            statusOverrides: [
                MemberShareSnapshot.StatusOverride(
                    submissionSelectionID: "sel-piranesi",
                    statusRaw: BookSubmissionStatus.completed.rawValue,
                    pickedAt: nil,
                    completedAt: timestamp,
                    occurredAt: timestamp
                )
            ],
            detailsOverrides: [
                MemberShareSnapshot.SubmissionDetailsOverride(
                    submissionSelectionID: "sel-piranesi",
                    title: "Piranesi: Deluxe",
                    author: "Susanna Clarke",
                    isbn: "9781635575637",
                    bookDescription: "Updated",
                    publishedYear: 2021,
                    coverURL: "https://example.com/new.jpg",
                    externalProvider: "Google Books",
                    externalID: "gb-1",
                    updatedAt: timestamp,
                    actorMemberID: "member-charlie"
                )
            ]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [aliceConverged, bobRemote, charlieIdentical],
            localSnapshot: bobRemote,
            into: club,
            context: context,
            localMemberID: "member-bob"
        )

        XCTAssertTrue(
            club.statusOverrideLog.isEmpty,
            "Identical status overrides at the same timestamp must prune cleanly once submitter converges"
        )
        XCTAssertTrue(
            club.submissionDetailsOverrideLog.isEmpty,
            "Identical details overrides at the same timestamp must prune cleanly once submitter converges"
        )
    }

    func test_newerSameAuthorRemoteOverridesAreCarriedIntoNextPublishUntilSubmitterConverges() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-SameAuthorCarryForward", in: context)

        let aliceStale = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            submissions: [ownerSubmissionPayload(selectionID: "sel-piranesi", title: "Piranesi")]
        )

        // Device A holds an older local status and details override for `member-bob`.
        club.recordStatusOverride(
            StatusOverrideEntry(
                submissionSelectionID: "sel-piranesi",
                statusRaw: BookSubmissionStatus.current.rawValue,
                pickedAt: Date(timeIntervalSince1970: 2_500),
                completedAt: nil,
                occurredAt: Date(timeIntervalSince1970: 2_500),
                actorMemberID: "member-bob"
            )
        )
        club.recordSubmissionDetailsOverride(
            SubmissionDetailsOverrideEntry(
                submissionSelectionID: "sel-piranesi",
                title: "Piranesi: Older Edit",
                author: "Author",
                isbn: "",
                bookDescription: "",
                publishedYear: nil,
                coverURL: "",
                externalProvider: "",
                externalID: "",
                updatedAt: Date(timeIntervalSince1970: 2_500),
                actorMemberID: "member-bob"
            )
        )

        // Device B (sharing `member-bob`) published newer edits to Bob's remote snapshot
        // while submitter Alice still publishes stale fields.
        let newerTimestamp = Date(timeIntervalSince1970: 3_500)
        let bobRemoteNewer = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_600),
            authorMemberID: "member-bob",
            authorName: "Bob",
            statusOverrides: [
                MemberShareSnapshot.StatusOverride(
                    submissionSelectionID: "sel-piranesi",
                    statusRaw: BookSubmissionStatus.completed.rawValue,
                    pickedAt: Date(timeIntervalSince1970: 2_500),
                    completedAt: newerTimestamp,
                    occurredAt: newerTimestamp
                )
            ],
            detailsOverrides: [
                MemberShareSnapshot.SubmissionDetailsOverride(
                    submissionSelectionID: "sel-piranesi",
                    title: "Piranesi: Newer Edit",
                    author: "Susanna Clarke",
                    isbn: "9781635575637",
                    bookDescription: "Updated on second device",
                    publishedYear: 2021,
                    coverURL: "https://example.com/newer.jpg",
                    externalProvider: "Google Books",
                    externalID: "gb-newer",
                    updatedAt: newerTimestamp,
                    actorMemberID: "member-bob"
                )
            ]
        )

        let bobLocalBeforeRefresh = MemberShareSnapshotStore.snapshot(
            from: club,
            context: context,
            authorMemberID: "member-bob",
            authorName: "Bob",
            includeClubMeta: false,
            capturedAt: Date(timeIntervalSince1970: 3_650)
        )

        // Refresh on Device A, then publish from Device A.
        try MemberShareSnapshotStore.merge(
            snapshots: [aliceStale, bobRemoteNewer],
            localSnapshot: bobLocalBeforeRefresh,
            into: club,
            context: context,
            localMemberID: "member-bob"
        )

        let bobNextPublish = MemberShareSnapshotStore.snapshot(
            from: club,
            context: context,
            authorMemberID: "member-bob",
            authorName: "Bob",
            includeClubMeta: false,
            capturedAt: Date(timeIntervalSince1970: 3_700)
        )

        XCTAssertEqual(bobNextPublish.statusOverrides.count, 1)
        XCTAssertEqual(bobNextPublish.statusOverrides.first?.statusRaw, BookSubmissionStatus.completed.rawValue)
        XCTAssertEqual(bobNextPublish.statusOverrides.first?.occurredAt, newerTimestamp)
        XCTAssertEqual(bobNextPublish.detailsOverrides?.count, 1)
        XCTAssertEqual(bobNextPublish.detailsOverrides?.first?.title, "Piranesi: Newer Edit")
        XCTAssertEqual(bobNextPublish.detailsOverrides?.first?.updatedAt, newerTimestamp)

        // Subsequent refresh against Alice's still-stale snapshot + Device A's publish
        // must keep the newer status and details intact.
        try MemberShareSnapshotStore.merge(
            snapshots: [aliceStale, bobNextPublish],
            localSnapshot: bobNextPublish,
            into: club,
            context: context,
            localMemberID: "member-bob"
        )
        let submission = try XCTUnwrap(
            context.fetch(FetchDescriptor<BookSubmission>()).first { $0.selectionID == "sel-piranesi" }
        )
        XCTAssertEqual(submission.status, .completed)
        XCTAssertEqual(submission.completedAt, newerTimestamp)
        XCTAssertEqual(submission.title, "Piranesi: Newer Edit")

        // Once Alice converges to the newer status and details, both prune cleanly.
        let aliceConverged = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 4_000),
            authorMemberID: "member-alex",
            authorName: "Alex",
            submissions: [
                MemberShareSnapshot.SubmissionPayload(
                    selectionID: "sel-piranesi",
                    title: "Piranesi: Newer Edit",
                    author: "Susanna Clarke",
                    isbn: "9781635575637",
                    submittedBy: "Alex",
                    submittedByMemberID: "member-alex",
                    submittedAt: Date(timeIntervalSince1970: 1_000),
                    initialStatusRaw: BookSubmissionStatus.completed.rawValue,
                    initialPickedAt: Date(timeIntervalSince1970: 2_500),
                    initialCompletedAt: newerTimestamp,
                    bookDescription: "Updated on second device",
                    publishedYear: 2021,
                    coverURL: "https://example.com/newer.jpg",
                    externalProvider: "Google Books",
                    externalID: "gb-newer"
                )
            ]
        )
        try MemberShareSnapshotStore.merge(
            snapshots: [aliceConverged, bobNextPublish],
            localSnapshot: bobNextPublish,
            into: club,
            context: context,
            localMemberID: "member-bob"
        )
        XCTAssertTrue(club.statusOverrideLog.isEmpty)
        XCTAssertTrue(club.submissionDetailsOverrideLog.isEmpty)
    }

    func test_incompleteRefreshAdoptsNewerSameAuthorOverridesWithoutPruning() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-IncompleteRefreshAdopt", in: context)

        // Device A holds an older status/details override plus a deletion entry
        // for a submission whose submitter (Alice) is temporarily missing.
        club.recordStatusOverride(
            StatusOverrideEntry(
                submissionSelectionID: "sel-piranesi",
                statusRaw: BookSubmissionStatus.current.rawValue,
                pickedAt: Date(timeIntervalSince1970: 2_500),
                completedAt: nil,
                occurredAt: Date(timeIntervalSince1970: 2_500),
                actorMemberID: "member-bob"
            )
        )
        club.recordSubmissionDetailsOverride(
            SubmissionDetailsOverrideEntry(
                submissionSelectionID: "sel-piranesi",
                title: "Piranesi: Older Local",
                author: "Author",
                isbn: "",
                bookDescription: "",
                publishedYear: nil,
                coverURL: "",
                externalProvider: "",
                externalID: "",
                updatedAt: Date(timeIntervalSince1970: 2_500),
                actorMemberID: "member-bob"
            )
        )
        club.recordSubmissionDeletion(
            SubmissionDeletionEntry(
                submissionSelectionID: "sel-missing-alice",
                deletedAt: Date(timeIntervalSince1970: 2_500),
                actorMemberID: "member-bob"
            )
        )

        let newerTimestamp = Date(timeIntervalSince1970: 3_500)
        let bobRemoteNewer = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_600),
            authorMemberID: "member-bob",
            authorName: "Bob",
            statusOverrides: [
                MemberShareSnapshot.StatusOverride(
                    submissionSelectionID: "sel-piranesi",
                    statusRaw: BookSubmissionStatus.completed.rawValue,
                    pickedAt: Date(timeIntervalSince1970: 2_500),
                    completedAt: newerTimestamp,
                    occurredAt: newerTimestamp
                )
            ],
            detailsOverrides: [
                MemberShareSnapshot.SubmissionDetailsOverride(
                    submissionSelectionID: "sel-piranesi",
                    title: "Piranesi: Newer Remote",
                    author: "Susanna Clarke",
                    isbn: "",
                    bookDescription: "",
                    publishedYear: 2021,
                    coverURL: "",
                    externalProvider: "",
                    externalID: "",
                    updatedAt: newerTimestamp,
                    actorMemberID: "member-bob"
                )
            ]
        )
        let ownerOnly = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_600),
            authorMemberID: "member-owner",
            authorName: "Owner",
            submissions: []
        )

        // Refresh is incomplete (`preservingMemberIDs` contains Alice):
        // Device A must adopt Bob's newer remote overrides without pruning anything.
        try MemberShareSnapshotStore.merge(
            snapshots: [ownerOnly, bobRemoteNewer],
            into: club,
            context: context,
            localMemberID: "member-bob",
            preservingMemberIDs: ["member-alice"]
        )

        let publishedAfterIncompleteRefresh = MemberShareSnapshotStore.snapshot(
            from: club,
            context: context,
            authorMemberID: "member-bob",
            authorName: "Bob",
            includeClubMeta: false,
            capturedAt: Date(timeIntervalSince1970: 3_700)
        )
        XCTAssertEqual(publishedAfterIncompleteRefresh.statusOverrides.first?.statusRaw, BookSubmissionStatus.completed.rawValue)
        XCTAssertEqual(publishedAfterIncompleteRefresh.statusOverrides.first?.occurredAt, newerTimestamp)
        XCTAssertEqual(publishedAfterIncompleteRefresh.detailsOverrides?.first?.title, "Piranesi: Newer Remote")
        XCTAssertEqual(publishedAfterIncompleteRefresh.detailsOverrides?.first?.updatedAt, newerTimestamp)
        XCTAssertEqual(publishedAfterIncompleteRefresh.deletedSubmissions?.map(\.submissionSelectionID), ["sel-missing-alice"])
    }

    func test_localOverlaySubmissionOverridesSurviveRefreshWithOlderConflictingRemoteOverride() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-LocalOverlayConflict", in: context)

        let bobBook = BookSubmission(
            title: "Bob's Revised Title",
            author: "Bob Author",
            submittedBy: "Bob",
            submittedByMemberID: "member-bob",
            submittedAt: Date(timeIntervalSince1970: 1_000),
            status: .completed
        )
        bobBook.selectionID = "sel-bob-local"
        bobBook.completedAt = Date(timeIntervalSince1970: 3_000)
        club.addSubmission(bobBook)
        context.insert(bobBook)

        let bobOverrideAt = Date(timeIntervalSince1970: 3_000)
        BookSubmissionStatusEditor.markComplete(
            bobBook,
            in: club,
            actorMemberID: "member-bob",
            now: bobOverrideAt
        )
        BookSubmissionDetailsEditor.recordDetailsOverride(
            bobBook,
            in: club,
            actorMemberID: "member-bob",
            updatedAt: bobOverrideAt
        )
        try context.save()

        let bobLocal = MemberShareSnapshotStore.snapshot(
            from: club,
            context: context,
            authorMemberID: "member-bob",
            authorName: "Bob",
            includeClubMeta: false,
            capturedAt: Date(timeIntervalSince1970: 3_100)
        )

        // Remote batch lacks `sel-bob-local` (Bob hasn't published it yet),
        // while Charlie carries older conflicting overrides for that selection ID.
        let charlieConflicting = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_500),
            authorMemberID: "member-charlie",
            authorName: "Charlie",
            statusOverrides: [
                MemberShareSnapshot.StatusOverride(
                    submissionSelectionID: "sel-bob-local",
                    statusRaw: BookSubmissionStatus.current.rawValue,
                    pickedAt: Date(timeIntervalSince1970: 2_000),
                    completedAt: nil,
                    occurredAt: Date(timeIntervalSince1970: 2_000)
                )
            ],
            detailsOverrides: [
                MemberShareSnapshot.SubmissionDetailsOverride(
                    submissionSelectionID: "sel-bob-local",
                    title: "Charlie Stale Title",
                    author: "Bob Author",
                    isbn: "",
                    bookDescription: "",
                    publishedYear: nil,
                    coverURL: "",
                    externalProvider: "",
                    externalID: "",
                    updatedAt: Date(timeIntervalSince1970: 2_000),
                    actorMemberID: "member-charlie"
                )
            ]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [charlieConflicting],
            localSnapshot: bobLocal,
            into: club,
            context: context,
            localMemberID: "member-bob"
        )

        // Bob's newer overrides must remain in his local stores so his next publish
        // continues to outrank Charlie's older conflicting overrides.
        XCTAssertEqual(club.statusOverrideLog.count, 1)
        XCTAssertEqual(club.submissionDetailsOverrideLog.count, 1)

        let bobPublished = MemberShareSnapshotStore.snapshot(
            from: club,
            context: context,
            authorMemberID: "member-bob",
            authorName: "Bob",
            includeClubMeta: false,
            capturedAt: Date(timeIntervalSince1970: 3_200)
        )
        XCTAssertEqual(bobPublished.statusOverrides.count, 1)
        XCTAssertEqual(bobPublished.detailsOverrides?.count, 1)

        try MemberShareSnapshotStore.merge(
            snapshots: [charlieConflicting, bobPublished],
            localSnapshot: bobPublished,
            into: club,
            context: context,
            localMemberID: "member-bob"
        )
        let merged = try XCTUnwrap(
            context.fetch(FetchDescriptor<BookSubmission>()).first { $0.selectionID == "sel-bob-local" }
        )
        XCTAssertEqual(merged.status, .completed)
        XCTAssertEqual(merged.title, "Bob's Revised Title")
    }

    func test_adminSecondBoundDeviceNameProposalAdoptedInMerge() throws {
        let context = try makeContext()
        let club = BookClub(name: "Sunday Pages")
        club.cloudZoneName = "BookClub-AdminSecondDevice"
        club.ownerUserRecordName = "cloud-owner"
        club.creatorMemberID = "member-owner"
        club.setAdmin(true, memberID: "member-lena-phone")
        club.memberIdentityBindings = [
            "member-owner": "cloud-owner",
            "member-lena-phone": "cloud-lena",
            "member-lena-mac": "cloud-lena"
        ]
        club.shareIsActive = true
        context.insert(club)
        try context.save()

        let proposal = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 6_000),
            authorMemberID: "member-lena-mac",
            authorName: "Lena",
            nameProposal: MemberShareSnapshot.NameProposal(
                name: "Sunday Mornings",
                updatedAt: Date(timeIntervalSince1970: 5_500),
                proposerMemberID: "member-lena-mac"
            )
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [proposal],
            into: club,
            context: context,
            localMemberID: "member-owner",
            now: Date(timeIntervalSince1970: 6_000)
        )

        XCTAssertEqual(club.name, "Sunday Mornings")
        XCTAssertEqual(club.nameUpdatedAt, Date(timeIntervalSince1970: 5_500))
    }

    func test_mergePreservesUnpublishedSameUserItemsFromBoundSiblingDevice() throws {
        let context = try makeContext()
        let club = BookClub(name: "Sunday Pages")
        club.cloudZoneName = "BookClub-SiblingPreservation"
        club.creatorMemberID = "member-eve-phone"
        club.memberIdentityBindings = [
            "member-eve-phone": "cloud-eve",
            "member-eve-mac": "cloud-eve",
            "member-other": "cloud-other"
        ]
        club.shareIsActive = true
        context.insert(club)

        let sharedSubmission = BookSubmission(
            title: "Shared Book",
            author: "Author",
            submittedBy: "Other",
            submittedByMemberID: "member-other"
        )
        sharedSubmission.selectionID = "sel-shared"
        context.insert(sharedSubmission)
        club.addSubmission(sharedSubmission)

        let siblingSubmission = BookSubmission(
            title: "Unpublished Phone Book",
            author: "Author",
            submittedBy: "Eve",
            submittedByMemberID: "member-eve-phone"
        )
        siblingSubmission.selectionID = "sel-eve-phone"
        context.insert(siblingSubmission)
        club.addSubmission(siblingSubmission)

        let removedOtherSubmission = BookSubmission(
            title: "Deleted Remote Book",
            author: "Author",
            submittedBy: "Other",
            submittedByMemberID: "member-other"
        )
        removedOtherSubmission.selectionID = "sel-other-deleted"
        context.insert(removedOtherSubmission)
        club.addSubmission(removedOtherSubmission)

        let siblingPrompt = DiscussionPrompt(
            question: "Unpublished phone prompt?",
            orderIndex: 0,
            source: .custom
        )
        siblingPrompt.createdByMemberID = "member-eve-phone"
        siblingPrompt.promptID = "prompt-eve-phone"
        siblingPrompt.submission = sharedSubmission
        context.insert(siblingPrompt)

        let siblingPoll = SelectionPoll(title: "Unpublished Phone Poll", candidates: [sharedSubmission])
        siblingPoll.pollID = "poll-eve-phone"
        siblingPoll.createdByMemberID = "member-eve-phone"
        context.insert(siblingPoll)
        club.addSelectionPoll(siblingPoll)

        let sharedPoll = SelectionPoll(title: "Shared Poll", candidates: [sharedSubmission])
        sharedPoll.pollID = "poll-shared"
        sharedPoll.createdByMemberID = "member-other"
        context.insert(sharedPoll)
        club.addSelectionPoll(sharedPoll)

        let siblingMeeting = ClubMeeting(title: "Unpublished Phone Meeting", hostMemberID: "member-eve-phone")
        siblingMeeting.meetingID = "meeting-eve-phone"
        context.insert(siblingMeeting)
        club.addMeeting(siblingMeeting)

        let sharedMeeting = ClubMeeting(title: "Shared Meeting", hostMemberID: "member-other")
        sharedMeeting.meetingID = "meeting-shared"
        context.insert(sharedMeeting)
        club.addMeeting(sharedMeeting)

        let siblingRating = Rating(memberID: "member-eve-phone", memberName: "Eve", stars: 5)
        siblingRating.submission = sharedSubmission
        context.insert(siblingRating)

        let siblingNote = BookNote(memberID: "member-eve-phone", memberName: "Eve", text: "Loved it")
        siblingNote.submission = sharedSubmission
        context.insert(siblingNote)

        let siblingVote = BookVote(
            memberID: "member-eve-phone",
            memberName: "Eve",
            rankedSubmissionIDs: [sharedSubmission.selectionID]
        )
        siblingVote.poll = sharedPoll
        context.insert(siblingVote)

        let siblingRSVP = MeetingRSVP(memberID: "member-eve-phone", memberName: "Eve", status: .attending)
        siblingRSVP.meeting = sharedMeeting
        context.insert(siblingRSVP)

        try context.save()

        let overrideDate = Date(timeIntervalSince1970: 2_500)
        club.recordStatusOverride(StatusOverrideEntry(
            submissionSelectionID: "sel-eve-phone",
            statusRaw: BookSubmissionStatus.current.rawValue,
            pickedAt: overrideDate,
            completedAt: nil,
            occurredAt: overrideDate,
            actorMemberID: "member-eve-mac"
        ))
        club.recordSubmissionDetailsOverride(SubmissionDetailsOverrideEntry(
            submissionSelectionID: "sel-eve-phone",
            title: "Unpublished Phone Book: Mac Edit",
            author: "Author",
            isbn: "",
            bookDescription: "",
            publishedYear: nil,
            coverURL: "",
            externalProvider: "",
            externalID: "",
            updatedAt: overrideDate,
            actorMemberID: "member-eve-mac"
        ))
        club.recordStatusOverride(StatusOverrideEntry(
            submissionSelectionID: "sel-other-deleted",
            statusRaw: BookSubmissionStatus.current.rawValue,
            pickedAt: overrideDate,
            completedAt: nil,
            occurredAt: overrideDate,
            actorMemberID: "member-eve-mac"
        ))
        club.recordSubmissionDetailsOverride(SubmissionDetailsOverrideEntry(
            submissionSelectionID: "sel-other-deleted",
            title: "Deleted Remote Book: Mac Edit",
            author: "Author",
            isbn: "",
            bookDescription: "",
            publishedYear: nil,
            coverURL: "",
            externalProvider: "",
            externalID: "",
            updatedAt: overrideDate,
            actorMemberID: "member-eve-mac"
        ))

        // Eve's phone has an older remote snapshot that does not yet contain
        // the newly mirrored items. Other member's snapshot keeps only the
        // shared parent objects, omitting `sel-other-deleted`.
        let olderPhoneSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_000),
            authorMemberID: "member-eve-phone",
            authorName: "Eve"
        )
        let otherSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_000),
            authorMemberID: "member-other",
            authorName: "Other",
            submissions: [
                MemberShareSnapshot.SubmissionPayload(
                    selectionID: "sel-shared",
                    title: "Shared Book",
                    author: "Author",
                    isbn: "",
                    submittedBy: "Other",
                    submittedByMemberID: "member-other",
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
            ],
            polls: [
                MemberShareSnapshot.PollPayload(
                    pollID: "poll-shared",
                    createdByMemberID: "member-other",
                    title: "Shared Poll",
                    createdAt: Date(timeIntervalSince1970: 1_000),
                    closesAt: nil,
                    statusRaw: SelectionPollStatus.open.rawValue,
                    isAnonymousResults: false,
                    candidateIDsRaw: "sel-shared",
                    winnerSubmissionID: ""
                )
            ],
            meetings: [
                MemberShareSnapshot.MeetingPayload(
                    meetingID: "meeting-shared",
                    title: "Shared Meeting",
                    scheduledAt: Date(timeIntervalSince1970: 3_000),
                    hostName: "Other",
                    hostMemberID: "member-other",
                    location: "",
                    meetingURL: "",
                    reminderOffsetsRaw: "",
                    agenda: "",
                    createdAt: Date(timeIntervalSince1970: 1_000),
                    completedAt: nil,
                    submissionSelectionID: nil
                )
            ]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [olderPhoneSnapshot, otherSnapshot],
            into: club,
            context: context,
            localMemberID: "member-eve-mac"
        )

        let submissionIDs = Set(try context.fetch(FetchDescriptor<BookSubmission>()).map(\.selectionID))
        XCTAssertTrue(submissionIDs.contains("sel-eve-phone"))
        XCTAssertFalse(submissionIDs.contains("sel-other-deleted"))
        XCTAssertEqual(try context.fetch(FetchDescriptor<DiscussionPrompt>()).map(\.promptID), ["prompt-eve-phone"])
        XCTAssertTrue(Set(try context.fetch(FetchDescriptor<SelectionPoll>()).map(\.pollID)).contains("poll-eve-phone"))
        XCTAssertTrue(Set(try context.fetch(FetchDescriptor<ClubMeeting>()).map(\.meetingID)).contains("meeting-eve-phone"))
        XCTAssertEqual(try context.fetch(FetchDescriptor<Rating>()).count, 1)
        XCTAssertEqual(try context.fetch(FetchDescriptor<BookNote>()).count, 1)
        XCTAssertEqual(try context.fetch(FetchDescriptor<BookVote>()).count, 1)
        XCTAssertEqual(try context.fetch(FetchDescriptor<MeetingRSVP>()).count, 1)
        XCTAssertEqual(club.statusOverrideLog.map(\.submissionSelectionID), ["sel-eve-phone"])
        XCTAssertEqual(club.submissionDetailsOverrideLog.map(\.submissionSelectionID), ["sel-eve-phone"])
    }

    func test_mergeSuppressesSelfNotificationsAcrossBoundLocalDevices() throws {
        let context = try makeContext()
        let club = BookClub(name: "Sunday Pages")
        club.cloudZoneName = "BookClub-MultiDeviceNotify"
        club.creatorMemberID = "member-eve-phone"
        club.lastSharedSnapshotAt = Date(timeIntervalSince1970: 1_000)
        club.memberIdentityBindings = [
            "member-eve-phone": "cloud-eve",
            "member-eve-mac": "cloud-eve",
            "member-sam": "cloud-sam"
        ]
        club.shareIsActive = true
        context.insert(club)
        try context.save()

        let evePhoneSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_000),
            authorMemberID: "member-eve-phone",
            authorName: "Eve",
            submissions: [
                MemberShareSnapshot.SubmissionPayload(
                    selectionID: "sel-eve-proposal",
                    title: "Eve's Proposal",
                    author: "Author",
                    isbn: "",
                    submittedBy: "Eve",
                    submittedByMemberID: "member-eve-phone",
                    submittedAt: Date(timeIntervalSince1970: 1_500),
                    initialStatusRaw: BookSubmissionStatus.proposed.rawValue,
                    initialPickedAt: nil,
                    initialCompletedAt: nil,
                    bookDescription: "",
                    publishedYear: nil,
                    coverURL: "",
                    externalProvider: "",
                    externalID: ""
                )
            ],
            statusOverrides: [
                MemberShareSnapshot.StatusOverride(
                    submissionSelectionID: "sel-eve-proposal",
                    statusRaw: BookSubmissionStatus.current.rawValue,
                    pickedAt: Date(timeIntervalSince1970: 1_700),
                    completedAt: nil,
                    occurredAt: Date(timeIntervalSince1970: 1_700)
                )
            ],
            ratings: [
                MemberShareSnapshot.RatingPayload(
                    submissionSelectionID: "sel-eve-proposal",
                    memberID: "member-eve-phone",
                    memberName: "Eve",
                    stars: 5,
                    createdAt: Date(timeIntervalSince1970: 1_600)
                )
            ],
            notes: [
                MemberShareSnapshot.NotePayload(
                    submissionSelectionID: "sel-eve-proposal",
                    memberID: "member-eve-phone",
                    memberName: "Eve",
                    text: "Great read",
                    createdAt: Date(timeIntervalSince1970: 1_600)
                )
            ],
            prompts: [
                MemberShareSnapshot.PromptPayload(
                    promptID: "prompt-eve",
                    submissionSelectionID: "sel-eve-proposal",
                    createdByMemberID: "member-eve-phone",
                    question: "What did you think?",
                    orderIndex: 0,
                    sourceRaw: DiscussionPromptSource.custom.rawValue,
                    createdAt: Date(timeIntervalSince1970: 1_600),
                    isArchived: false
                )
            ],
            polls: [
                MemberShareSnapshot.PollPayload(
                    pollID: "poll-eve",
                    createdByMemberID: "member-eve-phone",
                    title: "Next Pick",
                    createdAt: Date(timeIntervalSince1970: 1_600),
                    closesAt: nil,
                    statusRaw: SelectionPollStatus.open.rawValue,
                    isAnonymousResults: false,
                    candidateIDsRaw: "sel-eve-proposal",
                    winnerSubmissionID: ""
                )
            ],
            meetings: [
                MemberShareSnapshot.MeetingPayload(
                    meetingID: "meeting-eve",
                    title: "Eve's Meeting",
                    scheduledAt: Date(timeIntervalSince1970: 3_000),
                    hostName: "Eve",
                    hostMemberID: "member-eve-phone",
                    location: "",
                    meetingURL: "",
                    reminderOffsetsRaw: "",
                    agenda: "",
                    createdAt: Date(timeIntervalSince1970: 1_600),
                    completedAt: nil,
                    submissionSelectionID: "sel-eve-proposal"
                )
            ]
        )

        var selfEvents: [BookLoomNotificationEvent] = []
        try MemberShareSnapshotStore.merge(
            snapshots: [evePhoneSnapshot],
            into: club,
            context: context,
            localMemberID: "member-eve-mac",
            notify: { selfEvents.append(contentsOf: $0) }
        )
        XCTAssertTrue(selfEvents.isEmpty, "Activity from another bound device of the same user must not fire self-notifications")

        let samSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_000),
            authorMemberID: "member-sam",
            authorName: "Sam",
            submissions: [
                MemberShareSnapshot.SubmissionPayload(
                    selectionID: "sel-sam-proposal",
                    title: "Sam's Proposal",
                    author: "Author",
                    isbn: "",
                    submittedBy: "Sam",
                    submittedByMemberID: "member-sam",
                    submittedAt: Date(timeIntervalSince1970: 2_500),
                    initialStatusRaw: BookSubmissionStatus.proposed.rawValue,
                    initialPickedAt: nil,
                    initialCompletedAt: nil,
                    bookDescription: "",
                    publishedYear: nil,
                    coverURL: "",
                    externalProvider: "",
                    externalID: ""
                )
            ]
        )

        var remoteEvents: [BookLoomNotificationEvent] = []
        try MemberShareSnapshotStore.merge(
            snapshots: [evePhoneSnapshot, samSnapshot],
            into: club,
            context: context,
            localMemberID: "member-eve-mac",
            notify: { remoteEvents.append(contentsOf: $0) }
        )
        XCTAssertEqual(remoteEvents.count, 1, "Eve's pick on her phone must not notify her Mac; only Sam's proposal should")
        XCTAssertEqual(remoteEvents.first?.kind, .proposal)

        let samPick = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_100),
            authorMemberID: "member-sam",
            authorName: "Sam",
            submissions: samSnapshot.submissions,
            statusOverrides: [
                MemberShareSnapshot.StatusOverride(
                    submissionSelectionID: "sel-sam-proposal",
                    statusRaw: BookSubmissionStatus.current.rawValue,
                    pickedAt: Date(timeIntervalSince1970: 3_100),
                    completedAt: nil,
                    occurredAt: Date(timeIntervalSince1970: 3_100)
                )
            ]
        )
        var pickEvents: [BookLoomNotificationEvent] = []
        try MemberShareSnapshotStore.merge(
            snapshots: [evePhoneSnapshot, samPick],
            into: club,
            context: context,
            localMemberID: "member-eve-mac",
            notify: { pickEvents.append(contentsOf: $0) }
        )
        XCTAssertEqual(pickEvents.filter { $0.kind == .selection }.count, 1, "A pick by another member must still notify")
    }

    func test_mergePreservesUnpublishedSiblingRowsEvenAfterClockRollback() throws {
        let context = try makeContext()
        let club = BookClub(name: "Sunday Pages")
        club.cloudZoneName = "BookClub-SiblingClockRollback"
        club.creatorMemberID = "member-eve-phone"
        club.memberIdentityBindings = [
            "member-eve-phone": "cloud-eve",
            "member-eve-mac": "cloud-eve",
            "member-other": "cloud-other"
        ]
        club.shareIsActive = true
        context.insert(club)

        let sharedSubmission = BookSubmission(
            title: "Shared Book",
            author: "Author",
            submittedBy: "Other",
            submittedByMemberID: "member-other"
        )
        sharedSubmission.selectionID = "sel-shared"
        context.insert(sharedSubmission)
        club.addSubmission(sharedSubmission)

        let sharedPoll = SelectionPoll(title: "Shared Poll", candidates: [sharedSubmission])
        sharedPoll.pollID = "poll-shared"
        sharedPoll.createdByMemberID = "member-other"
        context.insert(sharedPoll)
        club.addSelectionPoll(sharedPoll)

        let sharedMeeting = ClubMeeting(title: "Shared Meeting", hostMemberID: "member-other")
        sharedMeeting.meetingID = "meeting-shared"
        context.insert(sharedMeeting)
        club.addMeeting(sharedMeeting)

        // Device A's clock moved backward after capturing an earlier snapshot,
        // so the unpublished row carries a timestamp older than `capturedAt`.
        let rolledBackTimestamp = Date(timeIntervalSince1970: 1_500)
        let siblingRating = Rating(memberID: "member-eve-phone", memberName: "Eve", stars: 4, createdAt: rolledBackTimestamp)
        siblingRating.submission = sharedSubmission
        context.insert(siblingRating)

        let siblingNote = BookNote(memberID: "member-eve-phone", memberName: "Eve", text: "Unpublished note", createdAt: rolledBackTimestamp)
        siblingNote.submission = sharedSubmission
        context.insert(siblingNote)

        let siblingVote = BookVote(
            memberID: "member-eve-phone",
            memberName: "Eve",
            rankedSubmissionIDs: [sharedSubmission.selectionID],
            updatedAt: rolledBackTimestamp
        )
        siblingVote.poll = sharedPoll
        context.insert(siblingVote)

        let siblingRSVP = MeetingRSVP(
            memberID: "member-eve-phone",
            memberName: "Eve",
            status: .attending,
            updatedAt: rolledBackTimestamp
        )
        siblingRSVP.meeting = sharedMeeting
        context.insert(siblingRSVP)
        try context.save()

        let earlierSnapshotWithAheadClock = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_000),
            authorMemberID: "member-eve-phone",
            authorName: "Eve"
        )
        let otherSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_000),
            authorMemberID: "member-other",
            authorName: "Other",
            submissions: [
                MemberShareSnapshot.SubmissionPayload(
                    selectionID: "sel-shared",
                    title: "Shared Book",
                    author: "Author",
                    isbn: "",
                    submittedBy: "Other",
                    submittedByMemberID: "member-other",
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
            ],
            polls: [
                MemberShareSnapshot.PollPayload(
                    pollID: "poll-shared",
                    createdByMemberID: "member-other",
                    title: "Shared Poll",
                    createdAt: Date(timeIntervalSince1970: 1_000),
                    closesAt: nil,
                    statusRaw: SelectionPollStatus.open.rawValue,
                    isAnonymousResults: false,
                    candidateIDsRaw: "sel-shared",
                    winnerSubmissionID: ""
                )
            ],
            meetings: [
                MemberShareSnapshot.MeetingPayload(
                    meetingID: "meeting-shared",
                    title: "Shared Meeting",
                    scheduledAt: Date(timeIntervalSince1970: 4_000),
                    hostName: "Other",
                    hostMemberID: "member-other",
                    location: "",
                    meetingURL: "",
                    reminderOffsetsRaw: "",
                    agenda: "",
                    createdAt: Date(timeIntervalSince1970: 1_000),
                    completedAt: nil,
                    submissionSelectionID: nil
                )
            ]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [earlierSnapshotWithAheadClock, otherSnapshot],
            into: club,
            context: context,
            localMemberID: "member-eve-mac"
        )

        XCTAssertEqual(try context.fetch(FetchDescriptor<Rating>()).count, 1)
        XCTAssertEqual(try context.fetch(FetchDescriptor<BookNote>()).count, 1)
        XCTAssertEqual(try context.fetch(FetchDescriptor<BookVote>()).count, 1)
        XCTAssertEqual(try context.fetch(FetchDescriptor<MeetingRSVP>()).count, 1)
    }

    func test_mergeDoesNotPreserveSiblingDeviceRowsWhenLocalAccountIsRemoved() throws {
        let context = try makeContext()
        let club = BookClub(name: "Sunday Pages")
        club.cloudZoneName = "BookClub-RemovedLocalSibling"
        club.ownerUserRecordName = "cloud-owner"
        club.creatorMemberID = "member-owner"
        club.memberIdentityBindings = [
            "member-owner": "cloud-owner",
            "member-eve-phone": "cloud-eve",
            "member-eve-mac": "cloud-eve"
        ]
        club.removedMemberIDs = ["member-eve-phone"]
        club.shareIsActive = true
        context.insert(club)

        let siblingSubmission = BookSubmission(
            title: "Removed Sibling Book",
            author: "Author",
            submittedBy: "Eve",
            submittedByMemberID: "member-eve-phone"
        )
        siblingSubmission.selectionID = "sel-eve-removed"
        context.insert(siblingSubmission)
        club.addSubmission(siblingSubmission)
        try context.save()

        let ownerSnapshot = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 3_000),
            authorMemberID: "member-owner",
            authorName: "Owner",
            clubMeta: MemberShareSnapshot.ClubMeta(
                name: "Sunday Pages",
                createdAt: Date(timeIntervalSince1970: 1_000),
                cloudZoneName: "BookClub-RemovedLocalSibling",
                shareParticipantCount: 1,
                creatorMemberID: "member-owner",
                adminMemberIDs: [],
                removedMemberIDs: ["member-eve-phone"],
                inviteURLString: nil,
                nameUpdatedAt: nil
            )
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [ownerSnapshot],
            into: club,
            context: context,
            localMemberID: "member-eve-mac",
            preservingMemberIDs: ["member-eve-mac"]
        )

        XCTAssertTrue(try context.fetch(FetchDescriptor<BookSubmission>()).isEmpty)
    }

    func test_ownerSecondDeviceRenameAdoptedWhenCreatorIDUnbound() throws {
        let context = try makeContext()
        let club = BookClub(name: "Sunday Pages")
        club.cloudZoneName = "BookClub-UnboundCreator"
        club.ownerUserRecordName = "cloud-owner"
        club.creatorMemberID = "member-owner-legacy"
        // Original creator ID is absent from bindings, while the second owner
        // device is authenticated to the verified share owner identity.
        club.memberIdentityBindings = [
            "member-owner-mac": "cloud-owner"
        ]
        club.shareIsActive = true
        context.insert(club)
        try context.save()

        let proposal = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 6_000),
            authorMemberID: "member-owner-mac",
            authorName: "Owner",
            nameProposal: MemberShareSnapshot.NameProposal(
                name: "Owner Mac Title",
                updatedAt: Date(timeIntervalSince1970: 5_500),
                proposerMemberID: "member-owner-mac"
            )
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [proposal],
            into: club,
            context: context,
            localMemberID: "member-participant",
            now: Date(timeIntervalSince1970: 6_000)
        )

        XCTAssertEqual(club.name, "Owner Mac Title")
    }

    func test_removedAccountSiblingDeviceNameProposalIsIgnoredInMerge() throws {
        let context = try makeContext()
        let club = BookClub(name: "Sunday Pages")
        club.cloudZoneName = "BookClub-RemovedSiblingRename"
        club.ownerUserRecordName = "cloud-owner"
        club.creatorMemberID = "member-owner"
        club.adminMemberIDs = ["member-sam-mac"]
        club.removedMemberIDs = ["member-sam-phone"]
        club.memberIdentityBindings = [
            "member-owner": "cloud-owner",
            "member-sam-phone": "cloud-sam",
            "member-sam-mac": "cloud-sam"
        ]
        club.shareIsActive = true
        context.insert(club)
        try context.save()

        let removedSiblingProposal = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 6_000),
            authorMemberID: "member-sam-mac",
            authorName: "Sam",
            nameProposal: MemberShareSnapshot.NameProposal(
                name: "Hijacked After Removal",
                updatedAt: Date(timeIntervalSince1970: 5_500),
                proposerMemberID: "member-sam-mac"
            )
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [removedSiblingProposal],
            into: club,
            context: context,
            localMemberID: "member-owner",
            now: Date(timeIntervalSince1970: 6_000)
        )

        XCTAssertEqual(club.name, "Sunday Pages")
    }

    func test_offlineRatingAndNoteUploadedAfterRefreshNotifyOnce() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-OfflineActivity", in: context)
        let discussionKey = BookLoomNotificationPreferences.discussionKey
        let defaults = UserDefaults.standard
        let previousPreference = defaults.object(forKey: discussionKey)
        defaults.set(true, forKey: discussionKey)
        defer { defaults.set(previousPreference, forKey: discussionKey) }

        func at(_ seconds: TimeInterval) -> Date { Date(timeIntervalSince1970: seconds) }
        let owner = MemberShareSnapshot(
            capturedAt: at(1_000), authorMemberID: "member-owner", authorName: "Owner",
            submissions: [
                ownerSubmissionPayload(selectionID: "book-rated", title: "Rated Book"),
                ownerSubmissionPayload(selectionID: "book-noted", title: "Noted Book")
            ]
        )
        func merge(_ remote: [MemberShareSnapshot], at now: Date) throws -> [String] {
            var events: [BookLoomNotificationEvent] = []
            // This device's own state, both freshly captured and as published earlier.
            let local = MemberShareSnapshot(capturedAt: now, authorMemberID: "member-eve", authorName: "Eve")
            try MemberShareSnapshotStore.merge(
                snapshots: remote + [local], localSnapshot: local, into: club, context: context,
                localMemberID: "member-eve", now: now, notify: { events.append(contentsOf: $0) }
            )
            return events.filter { $0.kind == .discussion }.map(\.body)
        }

        XCTAssertEqual(try merge([owner], at: at(1_100)), [])
        XCTAssertEqual(club.lastSharedSnapshotAt, at(1_000))
        XCTAssertEqual(try merge([owner], at: at(1_300)), [])
        XCTAssertEqual(club.lastSharedSnapshotAt, at(1_000), "No remote change must not move the cutoff")

        // Alex rated at 1_050, before that refresh, but uploaded after it.
        let rating = MemberShareSnapshot.RatingPayload(
            submissionSelectionID: "book-rated", memberID: "member-alex", memberName: "Alex",
            stars: 5, createdAt: at(1_050)
        )
        let alexRating = MemberShareSnapshot(
            capturedAt: at(1_400), authorMemberID: "member-alex", authorName: "Alex", ratings: [rating]
        )
        XCTAssertEqual(try merge([owner, alexRating], at: at(1_500)), ["Rated Book has new ratings or notes."])
        XCTAssertEqual(try merge([owner, alexRating], at: at(1_600)), [])

        // Alex's note predates Carol's publish, which Eve imports first.
        let carol = MemberShareSnapshot(capturedAt: at(1_800), authorMemberID: "member-carol", authorName: "Carol")
        XCTAssertEqual(try merge([owner, alexRating, carol], at: at(1_900)), [])
        let alexNote = MemberShareSnapshot(
            capturedAt: at(2_000), authorMemberID: "member-alex", authorName: "Alex", ratings: [rating],
            notes: [MemberShareSnapshot.NotePayload(
                submissionSelectionID: "book-noted", memberID: "member-alex", memberName: "Alex",
                text: "Good read", createdAt: at(1_700)
            )]
        )
        XCTAssertEqual(try merge([owner, alexNote, carol], at: at(2_100)), ["Noted Book has new ratings or notes."])
        XCTAssertEqual(try merge([owner, alexNote, carol], at: at(2_200)), [])
    }

    func test_ratingForAbsentBookDoesNotNotifyWhenItsAuthorRepublishes() throws {
        let context = try makeContext()
        let club = try makeJoinedClub(zone: "BookClub-OrphanActivity", in: context)
        let discussionKey = BookLoomNotificationPreferences.discussionKey
        let defaults = UserDefaults.standard
        let previousPreference = defaults.object(forKey: discussionKey)
        defaults.set(true, forKey: discussionKey)
        defer { defaults.set(previousPreference, forKey: discussionKey) }
        club.lastSharedSnapshotAt = Date(timeIntervalSince1970: 1_000)

        let orphan = MemberShareSnapshot(
            capturedAt: Date(timeIntervalSince1970: 2_000), authorMemberID: "member-alex", authorName: "Alex",
            ratings: [MemberShareSnapshot.RatingPayload(
                submissionSelectionID: "book-gone", memberID: "member-alex", memberName: "Alex",
                stars: 4, createdAt: Date(timeIntervalSince1970: 500)
            )]
        )
        var events: [BookLoomNotificationEvent] = []
        try MemberShareSnapshotStore.merge(
            snapshots: [orphan], into: club, context: context, localMemberID: "member-eve",
            now: Date(timeIntervalSince1970: 3_000), notify: { events.append(contentsOf: $0) }
        )
        XCTAssertFalse(events.contains { $0.kind == .discussion })
    }

    func test_notificationsEmptyLocalMemberIDSuppressesEmptyAuthorActivity() {
        let defaults = UserDefaults.standard
        let previousValues = Dictionary(
            uniqueKeysWithValues: BookLoomNotificationEvent.Kind.allCases.map {
                ($0.defaultsKey, defaults.object(forKey: $0.defaultsKey))
            }
        )
        defer {
            for (key, value) in previousValues {
                if let value {
                    defaults.set(value, forKey: key)
                } else {
                    defaults.removeObject(forKey: key)
                }
            }
        }
        BookLoomNotificationPreferences.writeAll(enabled: true)

        let events = BookLoomNotificationEvent.events(
            clubName: "Sunday Pages",
            previousSubmissionIDs: [],
            previousCurrentID: nil,
            previousPromptIDs: [],
            previousPollIDs: [],
            previousMeetingIDs: [],
            canonicalSubmissions: [
                MemberShareSnapshot.SubmissionPayload(
                    selectionID: "sel-empty",
                    title: "Empty Author Book",
                    author: "Author",
                    isbn: "",
                    submittedBy: "",
                    submittedByMemberID: "",
                    submittedAt: Date(timeIntervalSince1970: 2_000),
                    initialStatusRaw: BookSubmissionStatus.proposed.rawValue,
                    initialPickedAt: nil,
                    initialCompletedAt: nil,
                    bookDescription: "",
                    publishedYear: nil,
                    coverURL: "",
                    externalProvider: "",
                    externalID: ""
                ),
                MemberShareSnapshot.SubmissionPayload(
                    selectionID: "sel-remote",
                    title: "Remote Author Book",
                    author: "Author",
                    isbn: "",
                    submittedBy: "Sam",
                    submittedByMemberID: "member-sam",
                    submittedAt: Date(timeIntervalSince1970: 2_000),
                    initialStatusRaw: BookSubmissionStatus.proposed.rawValue,
                    initialPickedAt: nil,
                    initialCompletedAt: nil,
                    bookDescription: "",
                    publishedYear: nil,
                    coverURL: "",
                    externalProvider: "",
                    externalID: ""
                )
            ],
            canonicalStatusOverrides: [],
            canonicalRatings: [
                MemberShareSnapshot.RatingPayload(
                    submissionSelectionID: "sel-empty",
                    memberID: "",
                    memberName: "",
                    stars: 5,
                    createdAt: Date(timeIntervalSince1970: 2_000)
                )
            ],
            canonicalNotes: [
                MemberShareSnapshot.NotePayload(
                    submissionSelectionID: "sel-empty",
                    memberID: "",
                    memberName: "",
                    text: "Note",
                    createdAt: Date(timeIntervalSince1970: 2_000)
                )
            ],
            canonicalPrompts: [],
            canonicalPolls: [
                MemberShareSnapshot.PollPayload(
                    pollID: "poll-empty",
                    createdByMemberID: "",
                    title: "Empty Poll",
                    createdAt: Date(timeIntervalSince1970: 2_000),
                    closesAt: nil,
                    statusRaw: SelectionPollStatus.open.rawValue,
                    isAnonymousResults: false,
                    candidateIDsRaw: "",
                    winnerSubmissionID: ""
                )
            ],
            canonicalMeetings: [
                MemberShareSnapshot.MeetingPayload(
                    meetingID: "meeting-empty",
                    title: "Empty Meeting",
                    scheduledAt: Date(timeIntervalSince1970: 3_000),
                    hostName: "",
                    hostMemberID: "",
                    location: "",
                    meetingURL: "",
                    reminderOffsetsRaw: "",
                    agenda: "",
                    createdAt: Date(timeIntervalSince1970: 2_000),
                    completedAt: nil,
                    submissionSelectionID: nil
                )
            ],
            localMemberID: ""
        )

        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.kind, .proposal)
        XCTAssertEqual(events.first?.body, "Remote Author Book was added to the book list.")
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

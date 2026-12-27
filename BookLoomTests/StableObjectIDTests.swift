import Foundation
import SwiftData
import XCTest
@testable import BookLoom

final class StableObjectIDTests: XCTestCase {
    func test_authorizationRequiresNonblankStableObjectIDs() {
        let valid = readerSnapshot()
        XCTAssertEqual(authorize(valid).snapshots.last, valid)

        for field in IDField.allCases {
            for blank in field.invalidValues {
                let result = authorize(readerSnapshot(replacing: [field], with: blank))
                XCTAssertTrue(result.isTrustEstablished, "\(field)")
                XCTAssertEqual(result.rejectedRecordNames, ["MemberSnapshot-reader"], "\(field)")
                XCTAssertEqual(result.snapshots.map(\.authorMemberID), ["owner"], "\(field)")
            }
        }
    }

    @MainActor
    func test_mergeKeepsValidRowsAndDoesNotRepeatNotifications() throws {
        let context = try makeContext()
        let club = BookClub(name: "Reading Club")
        club.lastSharedSnapshotAt = Date(timeIntervalSince1970: 1_000)
        context.insert(club)
        try context.save()

        let snapshots = [
            readerSnapshot(replacing: Set(IDField.allCases), with: "", keepingValidRows: true),
            readerSnapshot(replacing: Set(IDField.allCases), with: " \t\n ", keepingValidRows: true)
        ]
        var notifications: [BookLoomNotificationEvent] = []
        for pass in 0..<2 {
            try MemberShareSnapshotStore.merge(
                snapshots: snapshots,
                into: club,
                context: context,
                localMemberID: "owner",
                now: snapshotDate,
                notify: { notifications.append(contentsOf: $0) },
                updateMeetingReminders: { _, _ in }
            )
            XCTAssertEqual(try context.fetch(FetchDescriptor<BookSubmission>()).map(\.selectionID), ["book-1"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<DiscussionPrompt>()).map(\.promptID), ["prompt-1"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<SelectionPoll>()).map(\.pollID), ["poll-1"])
            XCTAssertEqual(try context.fetch(FetchDescriptor<ClubMeeting>()).map(\.meetingID), ["meeting-1"])
            if pass == 0 {
                XCTAssertFalse(notifications.isEmpty, "Valid new activity should notify")
            } else {
                XCTAssertTrue(notifications.isEmpty, "The second merge should remain quiet")
            }
            notifications.removeAll()
        }
    }

    @MainActor
    func test_mergeDoesNotSaveBlankOverrideTargetsForRepublishing() throws {
        let context = try makeContext()
        let club = BookClub(name: "Reading Club")
        club.cloudZoneName = "Stable-ID-\(UUID().uuidString)"
        context.insert(club)
        try context.save()
        defer {
            for prefix in [StatusOverrideStore.prefix, SubmissionDetailsOverrideStore.prefix,
                           SubmissionDeletionStore.prefix, PollOverrideStore.prefix, MeetingOverrideStore.prefix] {
                UserDefaults.standard.removeObject(forKey: prefix + club.cloudZoneName)
            }
        }

        try MemberShareSnapshotStore.merge(
            snapshots: [readerSnapshot(replacing: Set(IDField.allCases), with: " \t ")],
            into: club,
            context: context,
            localMemberID: "reader",
            now: snapshotDate,
            preservingMemberIDs: ["offline-reader"],
            updateMeetingReminders: { _, _ in }
        )

        XCTAssertTrue(club.statusOverrideLog.isEmpty)
        XCTAssertTrue(club.submissionDetailsOverrideLog.isEmpty)
        XCTAssertTrue(club.submissionDeletionLog.isEmpty)
        XCTAssertTrue(club.pollOverrideLog.isEmpty)
        XCTAssertTrue(club.meetingOverrideLog.isEmpty)
    }

    private enum IDField: CaseIterable {
        case submission, status, details, deletion, rating, note, prompt, promptParent, poll,
             pollWinner, pollCandidates, pollOverride, overrideWinner, vote, rankedSubmissions,
             meeting, meetingBook, meetingOverride, rsvp

        var invalidValues: [String] {
            switch self {
            case .pollWinner, .overrideWinner:
                [" \t\n "]
            case .pollCandidates, .rankedSubmissions:
                [" \t\n ", "book-1,,book-2", "book-1, \t ,book-2"]
            default:
                ["", " \t\n "]
            }
        }
    }

    private let snapshotDate = Date(timeIntervalSince1970: 2_000)

    private func readerSnapshot(
        replacing fields: Set<IDField> = [],
        with replacement: String = "",
        keepingValidRows: Bool = false
    ) -> MemberShareSnapshot {
        func id(_ field: IDField, _ valid: String) -> String {
            fields.contains(field) ? replacement : valid
        }

        let valid = keepingValidRows ? readerSnapshot() : nil
        return MemberShareSnapshot(
            capturedAt: snapshotDate,
            authorMemberID: "reader",
            authorName: "Reader",
            submissions: (valid?.submissions ?? []) + [.init(
                selectionID: id(.submission, "book-1"), title: "The River", author: "A. Writer", isbn: "",
                submittedBy: "Reader", submittedByMemberID: "reader", submittedAt: snapshotDate,
                initialStatusRaw: "proposed", initialPickedAt: nil, initialCompletedAt: nil,
                bookDescription: "", publishedYear: nil, coverURL: "", externalProvider: "", externalID: ""
            )],
            statusOverrides: [.init(
                submissionSelectionID: id(.status, "another-book"), statusRaw: "proposed",
                pickedAt: nil, completedAt: nil, occurredAt: snapshotDate
            )],
            detailsOverrides: [.init(
                submissionSelectionID: id(.details, "another-book"), title: "The Garden", author: "A. Writer",
                isbn: "", bookDescription: "", publishedYear: nil, coverURL: "", externalProvider: "",
                externalID: "", updatedAt: snapshotDate, actorMemberID: "reader"
            )],
            deletedSubmissions: [.init(
                submissionSelectionID: id(.deletion, "another-book"), deletedAt: snapshotDate, actorMemberID: "reader"
            )],
            ratings: [.init(
                submissionSelectionID: id(.rating, "book-1"), memberID: "reader", memberName: "Reader",
                stars: 4, createdAt: snapshotDate
            )],
            notes: [.init(
                submissionSelectionID: id(.note, "book-1"), memberID: "reader", memberName: "Reader",
                text: "Good discussion", createdAt: snapshotDate
            )],
            prompts: (valid?.prompts ?? []) + [.init(
                promptID: id(.prompt, "prompt-1"), submissionSelectionID: id(.promptParent, "book-1"),
                createdByMemberID: "reader", question: "What surprised you?", orderIndex: 0,
                sourceRaw: "custom", createdAt: snapshotDate, isArchived: false
            )],
            polls: (valid?.polls ?? []) + [.init(
                pollID: id(.poll, "poll-1"), createdByMemberID: "reader", title: "Next Read",
                createdAt: snapshotDate, closesAt: nil, statusRaw: "open", isAnonymousResults: false,
                candidateIDsRaw: id(.pollCandidates, ""), winnerSubmissionID: id(.pollWinner, "")
            )],
            pollOverrides: [.init(
                pollID: id(.pollOverride, "poll-1"), statusRaw: "open", winnerSubmissionID: id(.overrideWinner, ""),
                updatedAt: snapshotDate, actorMemberID: "reader"
            )],
            votes: [.init(
                pollID: id(.vote, "poll-1"), memberID: "reader", memberName: "Reader",
                rankedSubmissionIDsRaw: id(.rankedSubmissions, ""), updatedAt: snapshotDate
            )],
            meetings: (valid?.meetings ?? []) + [.init(
                meetingID: id(.meeting, "meeting-1"), title: "Discussion", scheduledAt: snapshotDate,
                hostName: "Reader", hostMemberID: "reader", location: "", meetingURL: "", reminderOffsetsRaw: "",
                agenda: "", createdAt: snapshotDate, completedAt: nil,
                submissionSelectionID: id(.meetingBook, "book-1")
            )],
            meetingOverrides: [.init(
                meetingID: id(.meetingOverride, "meeting-1"), title: "Discussion", scheduledAt: snapshotDate,
                hostName: "Reader", location: "", meetingURL: "", reminderOffsetsRaw: "", agenda: "",
                completedAt: nil, updatedAt: snapshotDate, actorMemberID: "reader"
            )],
            rsvps: [.init(
                meetingID: id(.rsvp, "meeting-1"), memberID: "reader", memberName: "Reader",
                statusRaw: "going", bringingNote: "", updatedAt: snapshotDate
            )]
        )
    }

    private func authorize(_ snapshot: MemberShareSnapshot) -> MemberSnapshotAuthorizationResult {
        let owner = MemberShareSnapshot(
            authorMemberID: "owner",
            authorName: "Owner",
            clubMeta: .init(
                name: "Reading Club", createdAt: snapshotDate, cloudZoneName: "Reading-Club",
                shareParticipantCount: 2, creatorMemberID: "owner", adminMemberIDs: [], removedMemberIDs: [],
                memberIdentityBindings: [
                    .init(memberID: "owner", cloudKitUserRecordName: "cloud-owner"),
                    .init(memberID: "reader", cloudKitUserRecordName: "cloud-reader")
                ],
                inviteURLString: nil,
                nameUpdatedAt: nil
            )
        )
        func envelope(_ snapshot: MemberShareSnapshot, creator: String) -> ProvenancedMemberSnapshot {
            .init(
                snapshot: snapshot,
                provenance: .init(
                    recordName: "MemberSnapshot-\(snapshot.authorMemberID)",
                    creatorUserRecordName: creator,
                    lastModifiedUserRecordName: creator
                )
            )
        }
        return MemberSnapshotAuthorization.authorize(
            .init(
                ownerUserRecordName: "cloud-owner",
                approvedParticipantUserRecordNames: ["cloud-owner", "cloud-reader"],
                snapshots: [envelope(owner, creator: "cloud-owner"), envelope(snapshot, creator: "cloud-reader")]
            ),
            existingBindings: [:],
            isShareOwner: false
        )
    }

    @MainActor
    private func makeContext() throws -> ModelContext {
        let container = try ModelContainer(
            for: BookClub.self, BookSubmission.self, Rating.self, BookNote.self, ClubMeeting.self,
            MeetingRSVP.self, SelectionPoll.self, BookVote.self, DiscussionPrompt.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        return ModelContext(container)
    }
}

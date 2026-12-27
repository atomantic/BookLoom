import Foundation
import SwiftData
import XCTest
@testable import BookLoom

@MainActor
final class MemberShareSnapshotMergeAbortTests: XCTestCase {
    private let previousCapture = Date(timeIntervalSince1970: 8_000)
    private let incomingCapture = Date(timeIntervalSince1970: 9_000)
    private let remoteMemberID = "member-alex"
    private let localMemberID = "member-eve"

    func test_mergeAbortsWhenSubmissionFetchFails() throws {
        try assertMergeAbortsWhenFetching(BookSubmission.self)
    }

    func test_mergeAbortsWhenPromptFetchFails() throws {
        try assertMergeAbortsWhenFetching(DiscussionPrompt.self)
    }

    func test_mergeAbortsWhenPollFetchFails() throws {
        try assertMergeAbortsWhenFetching(SelectionPoll.self)
    }

    func test_mergeAbortsWhenMeetingFetchFails() throws {
        try assertMergeAbortsWhenFetching(ClubMeeting.self)
    }

    func test_mergeAbortsBeforePostSaveEffectsWhenSQLiteSaveFails() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MemberShareSnapshotMergeAbortTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appendingPathComponent("club.store")
        let schema = BookLoomApp.appSchema
        let writable = try ModelContainer(
            for: schema, configurations: [
                ModelConfiguration(schema: schema, url: storeURL, cloudKitDatabase: .none)
            ]
        )
        let seed = ModelContext(writable)
        let seededClub = BookClub(name: "Sunday Pages")
        let zone = "BookClub-MergeAbort-\(UUID().uuidString)"
        seededClub.cloudZoneName = zone
        seededClub.lastSharedSnapshotAt = previousCapture
        seed.insert(seededClub)
        try seed.save()
        addTeardownBlock { @MainActor in ZoneOverrideStores.clearAll(forZone: zone) }

        let revision = incomingCapture.addingTimeInterval(-100)
        let statusOverride = StatusOverrideEntry(
            submissionSelectionID: "sel-incoming", statusRaw: BookSubmissionStatus.proposed.rawValue,
            pickedAt: nil, completedAt: nil, occurredAt: revision, actorMemberID: localMemberID
        )
        let pollOverride = PollOverrideEntry(
            pollID: "poll-incoming", statusRaw: SelectionPollStatus.closed.rawValue,
            winnerSubmissionID: "sel-incoming", updatedAt: revision, actorMemberID: localMemberID
        )
        let meetingOverride = MeetingOverrideEntry(
            meetingID: "meeting-incoming", title: "Book discussion", scheduledAt: previousCapture,
            hostName: "Alex", location: "", meetingURL: "", reminderOffsetsRaw: "", agenda: "",
            completedAt: revision, updatedAt: revision, actorMemberID: localMemberID, completionUpdatedAt: revision
        )
        seededClub.recordStatusOverride(statusOverride)
        seededClub.recordPollOverride(pollOverride)
        seededClub.recordMeetingOverride(meetingOverride)

        let remote = MemberShareSnapshot(
            capturedAt: incomingCapture, authorMemberID: remoteMemberID, authorName: "Alex",
            submissions: [remoteSubmission(id: statusOverride.submissionSelectionID)],
            polls: [
                .init(
                    pollID: pollOverride.pollID, createdByMemberID: remoteMemberID, title: "Next book",
                    createdAt: previousCapture, closesAt: nil, statusRaw: pollOverride.statusRaw,
                    isAnonymousResults: true, candidateIDsRaw: "sel-incoming,sel-other",
                    winnerSubmissionID: pollOverride.winnerSubmissionID,
                    statusUpdatedAt: incomingCapture, statusUpdatedByMemberID: remoteMemberID
                )
            ],
            meetings: [
                .init(
                    meetingID: meetingOverride.meetingID, title: meetingOverride.title,
                    scheduledAt: meetingOverride.scheduledAt, hostName: meetingOverride.hostName,
                    hostMemberID: remoteMemberID, location: "", meetingURL: "", reminderOffsetsRaw: "",
                    agenda: "", createdAt: previousCapture, completedAt: meetingOverride.completedAt,
                    submissionSelectionID: nil, completionUpdatedAt: incomingCapture,
                    completionUpdatedByMemberID: remoteMemberID
                )
            ]
        )

        let defaults = UserDefaults.standard
        let notificationKey = BookLoomNotificationPreferences.proposalKey
        let previousPreference = defaults.object(forKey: notificationKey)
        defaults.set(true, forKey: notificationKey)
        defer { defaults.set(previousPreference, forKey: notificationKey) }

        let readOnly = try ModelContainer(
            for: schema, configurations: [
                ModelConfiguration(schema: schema, url: storeURL, allowsSave: false, cloudKitDatabase: .none)
            ]
        )
        let context = ModelContext(readOnly)
        let club = try XCTUnwrap(context.fetch(FetchDescriptor<BookClub>()).first)
        XCTAssertThrowsError(try MemberShareSnapshotStore.merge(
            snapshots: [remote], into: club, context: context, localMemberID: localMemberID, now: incomingCapture,
            notify: { _ in XCTFail("A failed save must skip notifications") },
            updateMeetingReminders: { _, _ in XCTFail("A failed save must skip reminder updates") }
        ))
        // Finalization stamps the capture before attempting to save.
        XCTAssertEqual(club.lastSharedSnapshotAt, incomingCapture, "The merge must reach the save phase")
        XCTAssertEqual(club.statusOverrideLog, [statusOverride])
        XCTAssertEqual(club.pollOverrideLog, [pollOverride])
        XCTAssertEqual(club.meetingOverrideLog, [meetingOverride])

        // A writable merge of the same inputs proves the assertions exercise
        // eligible overrides, a notification, and a pending reminder change.
        var notified = false
        var updatedReminders = false
        try MemberShareSnapshotStore.merge(
            snapshots: [remote], into: seededClub, context: seed, localMemberID: localMemberID, now: incomingCapture,
            notify: { events in notified = events.contains { $0.kind == .proposal } },
            updateMeetingReminders: { changes, _ in updatedReminders = !changes.isEmpty }
        )
        XCTAssertTrue(notified)
        XCTAssertTrue(updatedReminders)
        XCTAssertTrue(seededClub.statusOverrideLog.isEmpty)
        XCTAssertTrue(seededClub.pollOverrideLog.isEmpty)
        XCTAssertTrue(seededClub.meetingOverrideLog.isEmpty)
    }

    func test_merge_preservesRemoteRowWhenCanonicalStillContainsIt() throws {
        let context = try makeFullContext()
        let club = BookClub(name: "Sunday Pages")
        club.cloudZoneName = "BookClub-MergeOK"
        club.shareIsActive = true
        context.insert(club)

        // Seed an existing remote-authored submission locally.
        let existing = BookSubmission(
            title: "Remote Book",
            submittedBy: "Alex",
            submittedByMemberID: remoteMemberID,
            status: .proposed
        )
        existing.selectionID = "sel-remote"
        context.insert(existing)
        club.addSubmission(existing)
        try context.save()

        let remote = MemberShareSnapshot(
            capturedAt: incomingCapture, authorMemberID: remoteMemberID, authorName: "Alex",
            submissions: [remoteSubmission(id: existing.selectionID)]
        )

        try MemberShareSnapshotStore.merge(
            snapshots: [remote],
            into: club,
            context: context,
            localMemberID: localMemberID, now: incomingCapture,
            notify: { _ in }, updateMeetingReminders: { _, _ in }
        )

        let surviving = (try context.fetch(FetchDescriptor<BookSubmission>()))
            .filter { $0.bookClub?.persistentModelID == club.persistentModelID }
        XCTAssertEqual(surviving.map(\.selectionID), ["sel-remote"], "A remote row still in canonical must survive merge")
    }

    private func assertMergeAbortsWhenFetching<Model: PersistentModel>(_ model: Model.Type) throws {
        let context = try makeFullContext()
        let club = BookClub(name: "Sunday Pages")
        club.lastSharedSnapshotAt = previousCapture
        context.insert(club)

        let submission = BookSubmission(title: "Remote Book", submittedByMemberID: remoteMemberID, status: .proposed)
        context.insert(submission)
        club.addSubmission(submission)
        let prompt = DiscussionPrompt(question: "What surprised you?")
        prompt.createdByMemberID = remoteMemberID
        context.insert(prompt)
        prompt.submission = submission
        let poll = SelectionPoll(title: "Next Book", candidates: [submission])
        poll.createdByMemberID = remoteMemberID
        context.insert(poll)
        club.addSelectionPoll(poll)
        let meeting = ClubMeeting(title: "Book discussion", hostMemberID: remoteMemberID)
        context.insert(meeting)
        club.addMeeting(meeting)
        try context.save()

        // The snapshot omits all four seeded rows, making them eligible for deletion.
        let remote = MemberShareSnapshot(
            capturedAt: incomingCapture, authorMemberID: remoteMemberID, authorName: "Alex",
            submissions: [remoteSubmission(id: "sel-incoming")]
        )
        XCTAssertThrowsError(try MemberShareSnapshotStore.merge(
            snapshots: [remote], into: club, context: context, localMemberID: localMemberID, now: incomingCapture,
            localFetcher: FailingFetcher(context: context, failedModel: ObjectIdentifier(model)),
            save: { XCTFail("A failed fetch must skip save") },
            notify: { _ in XCTFail("A failed fetch must skip notifications") },
            updateMeetingReminders: { _, _ in XCTFail("A failed fetch must skip reminder updates") }
        )) { error in
            XCTAssertEqual(error as? FetchFailure, .injected)
        }

        XCTAssertTrue(context.deletedModelsArray.isEmpty)
        XCTAssertEqual(
            try context.fetch(FetchDescriptor<BookSubmission>()).map(\.persistentModelID),
            [submission.persistentModelID]
        )
        XCTAssertEqual(
            try context.fetch(FetchDescriptor<DiscussionPrompt>()).map(\.persistentModelID),
            [prompt.persistentModelID]
        )
        XCTAssertEqual(
            try context.fetch(FetchDescriptor<SelectionPoll>()).map(\.persistentModelID),
            [poll.persistentModelID]
        )
        XCTAssertEqual(
            try context.fetch(FetchDescriptor<ClubMeeting>()).map(\.persistentModelID),
            [meeting.persistentModelID]
        )
        XCTAssertEqual(club.lastSharedSnapshotAt, previousCapture)
    }

    private enum FetchFailure: Error {
        case injected
    }

    private struct FailingFetcher: MemberShareLocalFetching {
        let context: ModelContext
        let failedModel: ObjectIdentifier

        func fetch<Model: PersistentModel>(_ descriptor: FetchDescriptor<Model>) throws -> [Model] {
            if ObjectIdentifier(Model.self) == failedModel { throw FetchFailure.injected }
            return try context.fetch(descriptor)
        }
    }

    private func remoteSubmission(id: String) -> MemberShareSnapshot.SubmissionPayload {
        .init(
            selectionID: id, title: "Remote Book", author: "Alex", isbn: "",
            submittedBy: "Alex", submittedByMemberID: remoteMemberID, submittedAt: previousCapture,
            initialStatusRaw: BookSubmissionStatus.proposed.rawValue, initialPickedAt: nil, initialCompletedAt: nil,
            bookDescription: "", publishedYear: nil, coverURL: "", externalProvider: "", externalID: ""
        )
    }

    private func makeFullContext() throws -> ModelContext {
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

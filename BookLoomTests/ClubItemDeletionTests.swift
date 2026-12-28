import SwiftData
import XCTest
@testable import BookLoom

/// Deleting a meeting, poll or prompt, and keeping it deleted across members
/// and across the creator's own devices.
@MainActor
final class ClubItemDeletionTests: XCTestCase {
    private struct Device {
        let memberID: String
        let context: ModelContext
        let club: BookClub
    }

    private let zone = "item-deletion-\(UUID().uuidString)"
    private var containers: [ModelContainer] = []

    override func tearDown() async throws {
        ZoneOverrideStores.clearAll(forZone: zone)
        containers = []
        try await super.tearDown()
    }

    private func makeDevice(_ memberID: String) throws -> Device {
        let container = try ModelContainer(
            for: BookClub.self, BookSubmission.self, Rating.self, BookNote.self, ClubMeeting.self,
            MeetingRSVP.self, SelectionPoll.self, BookVote.self, DiscussionPrompt.self, LibraryBook.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        )
        containers.append(container)
        let context = ModelContext(container)
        let club = BookClub(name: "Tuesday")
        club.cloudZoneName = zone
        // "phone" and "laptop" belong to one iCloud account, "lena" to another.
        club.memberIdentityBindings = ["phone": "maya", "laptop": "maya", "lena": "lena"]
        context.insert(club)
        try context.save()
        return Device(memberID: memberID, context: context, club: club)
    }

    private func snapshot(_ device: Device) -> MemberShareSnapshot {
        MemberShareSnapshotStore.snapshot(
            from: device.club, context: device.context, authorMemberID: device.memberID,
            authorName: device.memberID, includeClubMeta: false
        )
    }

    @discardableResult
    private func merge(_ remote: [MemberShareSnapshot], into device: Device) throws -> [MeetingReminderChange] {
        var changes: [MeetingReminderChange] = []
        try MemberShareSnapshotStore.merge(
            snapshots: remote, localSnapshot: snapshot(device), into: device.club,
            context: device.context, localMemberID: device.memberID,
            notify: { _ in }, updateMeetingReminders: { reminders, _ in changes = reminders }
        )
        return changes
    }

    /// A meeting, a poll and a prompt created on `device`.
    private func addItems(to device: Device) throws -> (ClubMeeting, SelectionPoll, DiscussionPrompt) {
        let book = BookSubmission(title: "Piranesi", submittedByMemberID: device.memberID)
        device.context.insert(book)
        device.club.addSubmission(book)
        let meeting = ClubMeeting(title: "Discussion", hostMemberID: device.memberID)
        device.context.insert(meeting)
        device.club.addMeeting(meeting)
        let poll = SelectionPoll(title: "Next book", candidates: [book])
        poll.createdByMemberID = device.memberID
        device.context.insert(poll)
        device.club.addSelectionPoll(poll)
        let prompt = DiscussionPrompt(question: "A typo?", source: .custom)
        prompt.createdByMemberID = device.memberID
        prompt.submission = book
        device.context.insert(prompt)
        book.discussionPrompts = [prompt]
        try device.context.save()
        return (meeting, poll, prompt)
    }

    private func deleteAll(on device: Device) throws {
        for meeting in try device.context.fetch(FetchDescriptor<ClubMeeting>()) {
            try ClubItemDeletion.delete(
                meeting, in: device.club, context: device.context,
                actorMemberID: device.memberID, actorMemberName: device.memberID,
                publish: { _, _, _, _ in }, updateReminders: { _, _ in }
            )
        }
        for poll in try device.context.fetch(FetchDescriptor<SelectionPoll>()) {
            try ClubItemDeletion.delete(
                poll, in: device.club, context: device.context,
                actorMemberID: device.memberID, actorMemberName: device.memberID, publish: { _, _, _, _ in }
            )
        }
        for prompt in try device.context.fetch(FetchDescriptor<DiscussionPrompt>()) {
            try ClubItemDeletion.delete(
                prompt, in: device.club, context: device.context,
                actorMemberID: device.memberID, actorMemberName: device.memberID, publish: { _, _, _, _ in }
            )
        }
    }

    private func counts(_ device: Device) throws -> [Int] {
        [
            try device.context.fetchCount(FetchDescriptor<ClubMeeting>()),
            try device.context.fetchCount(FetchDescriptor<SelectionPoll>()),
            try device.context.fetchCount(FetchDescriptor<DiscussionPrompt>()),
        ]
    }

    func test_onlyTheCreatorsDevicesMayDelete() throws {
        let phone = try makeDevice("phone")

        XCTAssertTrue(ClubItemDeletion.isCreator("phone", in: phone.club, memberID: "phone"))
        XCTAssertTrue(ClubItemDeletion.isCreator("phone", in: phone.club, memberID: "laptop"))
        XCTAssertFalse(ClubItemDeletion.isCreator("phone", in: phone.club, memberID: "lena"))
        // Starter prompts have no creator.
        XCTAssertFalse(ClubItemDeletion.isCreator("", in: phone.club, memberID: ""))
    }

    func test_deletedItemsStayDeletedForAMemberWhoVotedRSVPedAndEdited() throws {
        let phone = try makeDevice("phone")
        let lena = try makeDevice("lena")
        let (meeting, poll, _) = try addItems(to: phone)
        try merge([snapshot(phone)], into: lena)
        XCTAssertEqual(try counts(lena), [1, 1, 1])

        let theirMeeting = try XCTUnwrap(lena.context.fetch(FetchDescriptor<ClubMeeting>()).first)
        theirMeeting.upsertRSVP(memberID: "lena", memberName: "Lena", status: .attending)
        theirMeeting.title = "Moved"
        ClubMeetingEditor.recordDetailsOverride(theirMeeting, in: lena.club, actorMemberID: "lena")
        let theirPoll = try XCTUnwrap(lena.context.fetch(FetchDescriptor<SelectionPoll>()).first)
        theirPoll.replaceVote(memberID: "lena", memberName: "Lena", rankedSubmissionIDs: poll.candidateIDs)
        try lena.context.save()
        let stale = snapshot(lena)
        let meetingID = meeting.meetingID

        try deleteAll(on: phone)

        let changes = try merge([snapshot(phone), stale], into: lena)
        XCTAssertEqual(try counts(lena), [0, 0, 0])
        XCTAssertEqual(changes.map(\.meetingID), [meetingID])
        try merge([snapshot(phone), snapshot(lena)], into: lena)
        XCTAssertEqual(try counts(lena), [0, 0, 0])
    }

    func test_deletingFromTheCreatorsOtherDeviceBeatsTheFirstDevicesPublishedRecord() throws {
        let phone = try makeDevice("phone")
        let laptop = try makeDevice("laptop")
        let lena = try makeDevice("lena")
        _ = try addItems(to: phone)
        let published = snapshot(phone)
        try merge([published], into: laptop)
        try merge([published], into: lena)

        try deleteAll(on: laptop)

        // The phone has not synced, so its record still lists all three.
        let remote = [published, snapshot(laptop)]
        try merge(remote, into: laptop)
        XCTAssertEqual(try counts(laptop), [0, 0, 0])
        try merge(remote, into: lena)
        XCTAssertEqual(try counts(lena), [0, 0, 0])
        try merge(remote, into: phone)
        XCTAssertEqual(try counts(phone), [0, 0, 0])
        XCTAssertTrue(snapshot(phone).meetings.isEmpty)
    }

    func test_aMarkerFromSomeoneElseIsIgnored() throws {
        let phone = try makeDevice("phone")
        let lena = try makeDevice("lena")
        let (meeting, poll, prompt) = try addItems(to: phone)
        let published = snapshot(phone)
        try merge([published], into: lena)
        for (id, kind) in [(meeting.meetingID, "meeting"), (poll.pollID, "poll"), (prompt.promptID, "prompt")] {
            lena.club.recordItemDeletion(ItemDeletionEntry(itemID: id, kind: kind, deletedAt: .now, actorMemberID: "lena"))
        }
        let forged = snapshot(lena)

        XCTAssertTrue(try merge([published, forged], into: lena).isEmpty)
        XCTAssertEqual(try counts(lena), [1, 1, 1])
        try merge([published, forged], into: phone)
        XCTAssertEqual(try counts(phone), [1, 1, 1])
    }

    func test_remindersAreCancelledWhenTheRowWasRemovedBeforeTheMerge() throws {
        let phone = try makeDevice("phone")
        let lena = try makeDevice("lena")
        let (meeting, _, _) = try addItems(to: phone)
        let meetingID = meeting.meetingID
        try deleteAll(on: phone)

        // Lena's other device removed the row through private iCloud sync.
        let changes = try merge([snapshot(phone)], into: lena)

        guard case let .deleted(id, markers) = try XCTUnwrap(changes.first) else {
            return XCTFail("Expected a cancellation")
        }
        XCTAssertEqual(id, meetingID)
        let live = ClubMeeting(title: "Discussion")
        live.meetingID = meetingID
        lena.context.insert(live)
        lena.club.addMeeting(live)
        let identifiers = MeetingReminderScheduler.identifiers(for: live)
        XCTAssertFalse(identifiers.isEmpty)
        XCTAssertEqual(MeetingReminderScheduler.identifiers(identifiers, matching: markers), identifiers)
    }

    func test_aFailedSaveKeepsTheItemAndPublishesNothing() throws {
        struct SaveFailed: Error {}
        let phone = try makeDevice("phone")
        let (meeting, _, _) = try addItems(to: phone)

        XCTAssertThrowsError(try ClubItemDeletion.delete(
            meeting, in: phone.club, context: phone.context,
            actorMemberID: "phone", actorMemberName: "Maya",
            save: { throw SaveFailed() },
            publish: { _, _, _, _ in XCTFail("Published a failed delete") },
            updateReminders: { _, _ in XCTFail("Cancelled reminders for a kept meeting") }
        ))

        XCTAssertEqual(try counts(phone), [1, 1, 1])
        XCTAssertTrue(phone.club.itemDeletionLog.isEmpty)
    }
}

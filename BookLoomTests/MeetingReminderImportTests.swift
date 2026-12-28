import CoreData
import SwiftData
import UserNotifications
import XCTest
@testable import BookLoom

@MainActor
final class MeetingReminderImportTests: XCTestCase {
    private typealias Reminders = SharedClubSnapshotTests.TestMeetingReminders

    private let zone = "BookClub-Import-\(UUID().uuidString)"
    private let suiteName = "MeetingReminderImportTests.\(UUID().uuidString)"
    private let start = Date.now.addingTimeInterval(7 * 86_400)
    private var defaults: UserDefaults!
    private var container: ModelContainer!
    private var context: ModelContext!
    private var club: BookClub!

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suiteName)
        container = try ModelContainer(
            for: BookLoomApp.appSchema, configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        context = ModelContext(container)
        club = BookClub(name: "Imported")
        club.cloudZoneName = zone
        context.insert(club)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func meeting(_ id: String, offsets: [Int] = [1440, 60], linked: Bool = true) throws -> ClubMeeting {
        let meeting = ClubMeeting(scheduledAt: start, reminderOffsets: offsets)
        meeting.meetingID = id
        context.insert(meeting)
        if linked { club.addMeeting(meeting) }
        try context.save()
        return meeting
    }

    private func reconcile(_ reminders: Reminders, importFinished: Bool = true) async {
        await MeetingReminderScheduler.reconcileReminders(
            in: container, importFinished: importFinished, using: reminders.client, defaults: defaults
        ).value
    }

    private func completionRecords() -> [String: [String]]? {
        defaults.dictionary(forKey: MeetingReminderScheduler.remotelyCompletedKey) as? [String: [String]]
    }

    private func triggerDates(_ reminders: Reminders) -> [DateComponents] {
        reminders.added.compactMap { ($0.trigger as? UNCalendarNotificationTrigger)?.dateComponents }
    }

    private func components(minutesBefore offset: Int, _ date: Date) -> DateComponents {
        Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute], from: date.addingTimeInterval(TimeInterval(-offset * 60))
        )
    }

    func test_importCancelsRemindersOfDeletedAndCompletedMeetings() async throws {
        let open = try meeting("open")
        let done = try meeting("done")
        let gone = try meeting("gone")
        let openIDs = MeetingReminderScheduler.identifiers(for: open)
        let doneIDs = MeetingReminderScheduler.identifiers(for: done)
        let goneIDs = MeetingReminderScheduler.identifiers(for: gone)
        done.completedAt = .now
        context.delete(gone)
        try context.save()
        let unrelated = ["bookloom.wrap.gone.", "bookloom.meeting.unknown.60.0"]
        let reminders = Reminders(pending: openIDs + doneIDs + goneIDs + ["bookloom.meeting.gone.60.0"] + unrelated)
        reminders.delivered = [goneIDs[0]]

        await reconcile(reminders)

        XCTAssertEqual(reminders.pending.sorted(), (openIDs + unrelated).sorted())
        XCTAssertTrue(reminders.delivered.isEmpty)
        XCTAssertEqual(completionRecords(), [zone: ["done"]])
    }

    func test_importMovesRemindersToTheNewTimeAndOffsets() async throws {
        let moved = try meeting("moved")
        let reminders = Reminders(pending: MeetingReminderScheduler.identifiers(for: moved))
        let newStart = start.addingTimeInterval(86_400)
        moved.scheduledAt = newStart
        moved.reminderOffsets = [60, 15]
        try context.save()

        await reconcile(reminders)

        XCTAssertEqual(reminders.pending, MeetingReminderScheduler.identifiers(for: moved))
        XCTAssertEqual(
            triggerDates(reminders),
            [components(minutesBefore: 60, newStart), components(minutesBefore: 15, newStart)]
        )
    }

    func test_reminderThatCannotBeScheduledKeepsTheOldRequestAndIsRetried() async throws {
        let moved = try meeting("moved", offsets: [60])
        let old = MeetingReminderScheduler.identifiers(for: moved)
        let reminders = Reminders(pending: old)
        reminders.allowsScheduling = false
        moved.reminderOffsets = [15]
        try context.save()

        await reconcile(reminders)
        XCTAssertEqual(reminders.pending, old)
        XCTAssertTrue(reminders.added.isEmpty)

        reminders.allowsScheduling = true
        await reconcile(reminders)
        XCTAssertEqual(reminders.pending, MeetingReminderScheduler.identifiers(for: moved))
    }

    func test_meetingWithoutPendingRemindersGainsNone() async throws {
        _ = try meeting("elsewhere")
        let reminders = Reminders(pending: [])

        await reconcile(reminders)

        XCTAssertTrue(reminders.added.isEmpty)
    }

    func test_reopenedMeetingRestoresItsReminders() async throws {
        let reopened = try meeting("reopened")
        let expected = MeetingReminderScheduler.identifiers(for: reopened)
        let reminders = Reminders(pending: expected)
        reopened.completedAt = .now
        try context.save()
        await reconcile(reminders)
        XCTAssertTrue(reminders.pending.isEmpty)

        reopened.completedAt = nil
        try context.save()
        await reconcile(reminders)

        XCTAssertEqual(reminders.pending, expected)
        XCTAssertNil(completionRecords())
    }

    func test_failedMeetingFetchLeavesRemindersUnchanged() async throws {
        let done = try meeting("done")
        let pending = MeetingReminderScheduler.identifiers(for: done)
        done.completedAt = .now
        try context.save()
        let reminders = Reminders(pending: pending)
        struct FetchFailure: Error {}

        await MeetingReminderScheduler.reconcileReminders(
            in: container, importFinished: true, using: reminders.client, defaults: defaults,
            fetchMeetings: { _ in throw FetchFailure() }
        ).value

        XCTAssertEqual(reminders.pending, pending)
        XCTAssertTrue(reminders.added.isEmpty)
        XCTAssertNil(completionRecords())
    }

    func test_missingMeetingKeepsItsRemindersUntilAnImportFinishes() async throws {
        let gone = try meeting("gone")
        let pending = MeetingReminderScheduler.identifiers(for: gone)
        context.delete(gone)
        try context.save()
        let reminders = Reminders(pending: pending)

        await reconcile(reminders, importFinished: false)
        XCTAssertEqual(reminders.pending, pending)

        await reconcile(reminders)
        XCTAssertTrue(reminders.pending.isEmpty)
    }

    func test_meetingStillAwaitingItsClubKeepsItsReminders() async throws {
        let linked = try meeting("late")
        let pending = MeetingReminderScheduler.identifiers(for: linked)
        context.delete(linked)
        _ = try meeting("late", linked: false)
        let reminders = Reminders(pending: pending)

        await reconcile(reminders)

        XCTAssertEqual(reminders.pending, pending)
    }

    func test_duplicateRowsFollowTheLatestEdit() async throws {
        let stale = try meeting("twice")
        let pending = MeetingReminderScheduler.identifiers(for: stale)
        let latest = try meeting("twice")
        latest.completedAt = .now
        latest.completionUpdatedAt = .now.addingTimeInterval(60)
        try context.save()
        let reminders = Reminders(pending: pending)

        await reconcile(reminders)

        XCTAssertTrue(reminders.pending.isEmpty)
        XCTAssertTrue(reminders.added.isEmpty)
    }

    // MARK: - Changes made on this device

    private func saveLocally(
        _ meeting: ClubMeeting,
        _ reminders: Reminders,
        completion: Bool = false,
        save: (() throws -> Void)? = nil
    ) async throws {
        var scheduling: Task<Void, Never>?
        let schedule: @MainActor (ClubMeeting, String) -> Void = {
            scheduling = MeetingReminderScheduler.scheduleReminders(
                for: $0, zoneName: $1, using: reminders.client, defaults: self.defaults
            )
        }
        let edit = completion ? ClubMeetingEditor.saveCompletionToggle : ClubMeetingEditor.saveDetailsEdit
        try edit(meeting, club, context, "maya", "Maya", .now, save, schedule)
        await scheduling?.value
    }

    func test_localEditLeavesOnlyRemindersForTheNewTime() async throws {
        let moved = try meeting("moved")
        let book = BookSubmission(title: "Piranesi")
        context.insert(book)
        club.addSubmission(book)
        moved.bookSubmission = book
        let old = MeetingReminderScheduler.identifiers(for: moved)
        let reminders = Reminders(pending: old + ["unrelated.pending"])
        let newStart = start.addingTimeInterval(86_400)
        moved.scheduledAt = newStart
        moved.reminderOffsets = [60, 15]

        try await saveLocally(moved, reminders)

        XCTAssertEqual(reminders.pending, ["unrelated.pending"] + MeetingReminderScheduler.identifiers(for: moved))
        XCTAssertEqual(
            triggerDates(reminders),
            [components(minutesBefore: 60, newStart), components(minutesBefore: 15, newStart)]
        )
        XCTAssertTrue(reminders.added.allSatisfy { $0.content.body.contains("Piranesi") })
    }

    func test_localCompletionRemovesRemindersAndReopeningRestoresThem() async throws {
        let toggled = try meeting("toggled")
        let expected = MeetingReminderScheduler.identifiers(for: toggled)
        let reminders = Reminders(pending: expected)
        reminders.delivered = [expected[0]]

        toggled.completedAt = .now
        try await saveLocally(toggled, reminders, completion: true)

        XCTAssertTrue(reminders.pending.isEmpty)
        XCTAssertTrue(reminders.delivered.isEmpty)
        XCTAssertEqual(reminders.permissionRequests, 0)

        toggled.completedAt = nil
        try await saveLocally(toggled, reminders, completion: true)

        XCTAssertEqual(reminders.pending, expected)
        XCTAssertEqual(reminders.permissionRequests, 1)
    }

    func test_localEditWithoutRemindersNeverAsksForPermission() async throws {
        let silenced = try meeting("silenced")
        let reminders = Reminders(pending: MeetingReminderScheduler.identifiers(for: silenced))
        silenced.reminderOffsets = []

        try await saveLocally(silenced, reminders)

        XCTAssertTrue(reminders.pending.isEmpty)
        XCTAssertTrue(reminders.added.isEmpty)
        XCTAssertEqual(reminders.permissionRequests, 0)
    }

    func test_refusedPermissionSchedulesNothing() async throws {
        let edited = try meeting("refused")
        let reminders = Reminders(pending: [])
        reminders.allowsPermission = false

        try await saveLocally(edited, reminders)

        XCTAssertEqual(reminders.permissionRequests, 1)
        XCTAssertTrue(reminders.added.isEmpty)
    }

    func test_localEditReplacesAnEarlierFailedSyncUpdate() async throws {
        let moved = try meeting("moved", offsets: [60])
        let reminders = Reminders(pending: MeetingReminderScheduler.identifiers(for: moved))
        func applySync(_ changes: [MeetingReminderChange]) async {
            await MeetingReminderScheduler.enqueue {
                await MeetingReminderScheduler.applyWithRetries(
                    changes, zoneName: self.zone, using: reminders.client, defaults: self.defaults
                )
            }.value
        }
        moved.scheduledAt = start.addingTimeInterval(3_600)
        reminders.allowsScheduling = false
        await applySync([.updated(MeetingReminderScheduler.schedule(for: moved))])
        XCTAssertTrue(reminders.added.isEmpty)

        let newStart = start.addingTimeInterval(86_400)
        moved.scheduledAt = newStart
        try await saveLocally(moved, reminders)
        reminders.allowsScheduling = true
        await applySync([])

        XCTAssertEqual(triggerDates(reminders), [components(minutesBefore: 60, newStart)])
    }

    func test_failedLocalSaveChangesNoReminders() async throws {
        let unsaved = try meeting("unsaved")
        let pending = MeetingReminderScheduler.identifiers(for: unsaved)
        let reminders = Reminders(pending: pending)
        struct SaveFailure: Error {}

        for completion in [false, true] {
            unsaved.completedAt = completion ? .now : nil
            do {
                try await saveLocally(unsaved, reminders, completion: completion, save: { throw SaveFailure() })
                XCTFail("Expected the save to fail")
            } catch is SaveFailure {}
        }

        XCTAssertEqual(reminders.pending, pending)
        XCTAssertTrue(reminders.added.isEmpty)
        XCTAssertEqual(reminders.permissionRequests, 0)
    }

    func test_onlyASuccessfulFinishedImportCounts() {
        let isFinished = MeetingReminderScheduler.isFinishedImport
        XCTAssertTrue(isFinished(.import, .now, true))
        XCTAssertFalse(isFinished(.import, nil, false))
        XCTAssertFalse(isFinished(.import, .now, false))
        XCTAssertFalse(isFinished(.export, .now, true))
        XCTAssertFalse(isFinished(.setup, .now, true))
    }
}

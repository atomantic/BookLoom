import CoreData
import Foundation
import SwiftData
import os

/// A meeting changed through private iCloud mirroring runs no editing or merge
/// code, so this device's pending reminders are checked against the store.
extension MeetingReminderScheduler {
    private static let importLogger = Logger(subsystem: "net.shadowpuppet.BookLoom", category: "MeetingReminders")

    /// Reconciles after every private iCloud import that succeeds.
    @MainActor
    static func reconcileAfterImports(into container: ModelContainer) {
        NotificationCenter.default.addObserver(
            forName: NSPersistentCloudKitContainer.eventChangedNotification, object: nil, queue: nil
        ) { notification in
            guard let event = notification.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey]
                    as? NSPersistentCloudKitContainer.Event,
                  isFinishedImport(event.type, endDate: event.endDate, succeeded: event.succeeded) else { return }
            Task { @MainActor in
                reconcileReminders(in: container, importFinished: true)
            }
        }
    }

    static func isFinishedImport(
        _ type: NSPersistentCloudKitContainer.EventType, endDate: Date?, succeeded: Bool
    ) -> Bool {
        type == .import && endDate != nil && succeeded
    }

    /// Cancels the pending reminders of completed meetings and reschedules those
    /// of open ones, without prompting for permission. A meeting with no row is
    /// cancelled only after a finished import, since until then it may just not
    /// have arrived.
    @MainActor
    @discardableResult
    static func reconcileReminders(
        in container: ModelContainer,
        importFinished: Bool,
        using notifications: MeetingReminderNotifications = .system,
        defaults: UserDefaults = .standard,
        fetchMeetings: @escaping @MainActor (ModelContext) throws -> [ClubMeeting] = {
            try $0.fetch(FetchDescriptor<ClubMeeting>())
        }
    ) -> Task<Void, Never> {
        enqueue {
            // Read before the meetings, so each request's meeting was saved by then.
            let pending = await notifications.pendingIdentifiers()
            // A new context sees what is saved, not rows the UI still holds.
            let context = ModelContext(container)
            let changes: [String: [MeetingReminderChange]]
            do {
                changes = try withExtendedLifetime(context) {
                    storeChanges(
                        for: try fetchMeetings(context), pending: pending,
                        importFinished: importFinished, defaults: defaults
                    )
                }
            } catch {
                importLogger.error("Left meeting reminders unchanged: \(error.localizedDescription, privacy: .private)")
                return
            }
            for (zoneName, zoneChanges) in changes {
                await applyWithRetries(zoneChanges, zoneName: zoneName, using: notifications, defaults: defaults)
            }
        }
    }

    private struct MeetingKey: Hashable {
        let zoneName: String
        let meetingID: String
    }

    /// What the stored meetings mean for the `pending` requests, by zone.
    @MainActor
    private static func storeChanges(
        for meetings: [ClubMeeting], pending: [String], importFinished: Bool, defaults: UserDefaults
    ) -> [String: [MeetingReminderChange]] {
        var stored: [MeetingKey: ClubMeeting] = [:]
        // Mirroring can deliver a meeting before its link to the club.
        var unlinkedIDs: Set<String> = []
        for meeting in meetings {
            guard let zoneName = meeting.bookClub?.cloudZoneName, !zoneName.isEmpty else {
                unlinkedIDs.insert(meeting.meetingID)
                continue
            }
            let key = MeetingKey(zoneName: zoneName, meetingID: meeting.meetingID)
            // Of duplicate rows, the latest edit speaks for the meeting.
            if let other = stored[key], lastEdit(of: other) >= lastEdit(of: meeting) { continue }
            stored[key] = meeting
        }

        var changes: [String: [MeetingReminderChange]] = [:]
        let remotelyCompleted = completionRecords(defaults: defaults)
        for (key, meeting) in stored {
            let markers = cancellationMarkers(for: [meeting])
            let isPending = !identifiers(pending, matching: markers).isEmpty
            if meeting.isCompleted {
                if isPending {
                    changes[key.zoneName, default: []].append(.completed(meetingID: key.meetingID, markers: markers))
                }
            } else if isPending || remotelyCompleted[key.zoneName]?.contains(key.meetingID) == true {
                changes[key.zoneName, default: []].append(.updated(schedule(for: meeting)))
            }
        }

        guard importFinished else { return changes }
        let requested = pending.compactMap(scopedMeeting).map {
            MeetingKey(zoneName: $0.zoneName, meetingID: $0.meetingID)
        }
        for key in Set(requested) where stored[key] == nil && !unlinkedIDs.contains(key.meetingID) {
            changes[key.zoneName, default: []].append(.deleted(
                meetingID: key.meetingID,
                markers: cancellationMarkers(meetingID: key.meetingID, zoneName: key.zoneName)
            ))
        }
        return changes
    }

    private static func lastEdit(of meeting: ClubMeeting) -> Date {
        max(meeting.createdAt, meeting.detailsUpdatedAt ?? .distantPast, meeting.completionUpdatedAt ?? .distantPast)
    }
}

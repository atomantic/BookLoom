import Foundation
import UserNotifications
#if os(iOS)
import UIKit
#endif

enum BookLoomNotificationPreferences {
    static let proposalKey = BookLoomNotificationEvent.Kind.proposal.defaultsKey
    static let selectionKey = BookLoomNotificationEvent.Kind.selection.defaultsKey
    static let wrapKey = BookLoomNotificationEvent.Kind.wrap.defaultsKey
    static let discussionKey = BookLoomNotificationEvent.Kind.discussion.defaultsKey

    static func isEnabled(_ kind: BookLoomNotificationEvent.Kind) -> Bool {
        let defaults = UserDefaults.standard
        // Default ON for fresh installs — onboarding requests system
        // authorization, and Settings lets the user opt out per-kind.
        guard defaults.object(forKey: kind.defaultsKey) != nil else { return true }
        return defaults.bool(forKey: kind.defaultsKey)
    }

    static var anyEnabled: Bool {
        BookLoomNotificationEvent.Kind.allCases.contains { isEnabled($0) }
    }

    static func writeAll(enabled: Bool) {
        let defaults = UserDefaults.standard
        for kind in BookLoomNotificationEvent.Kind.allCases {
            defaults.set(enabled, forKey: kind.defaultsKey)
        }
    }
}

struct BookLoomNotificationEvent {
    enum Kind: CaseIterable {
        case proposal
        case selection
        case discussion
        case wrap

        var defaultsKey: String {
            switch self {
            case .proposal: return "net.shadowpuppet.BookLoom.notifications.proposals"
            case .selection: return "net.shadowpuppet.BookLoom.notifications.selection"
            case .wrap: return "net.shadowpuppet.BookLoom.notifications.wrap"
            case .discussion: return "net.shadowpuppet.BookLoom.notifications.discussion"
            }
        }
    }

    let kind: Kind
    let title: String
    let body: String

    static func wrap(_ wrap: BookLoomWrap) -> Self {
        Self(
            kind: .wrap,
            title: "BookLoom Wrap · \(wrap.year)",
            body: "\(wrap.clubName) shared a year in books. Open the Club tab to read it."
        )
    }

    /// Diff a pre-merge view of the club against the post-merge canonical
    /// payloads to detect surfaceable changes. Notifications fire only for
    /// remote changes — additions authored by `localMemberID` are skipped so
    /// you never get a push for your own action.
    @MainActor
    static func events(
        clubName: String,
        previousSubmissionIDs: Set<String>,
        previousCurrentID: String?,
        previousPromptIDs: Set<String>,
        previousPollIDs: Set<String>,
        previousMeetingIDs: Set<String>,
        canonicalSubmissions: [MemberShareSnapshot.SubmissionPayload],
        canonicalStatusOverrides: [MemberShareSnapshot.StatusOverride],
        canonicalRatings: [MemberShareSnapshot.RatingPayload],
        canonicalNotes: [MemberShareSnapshot.NotePayload],
        canonicalPrompts: [MemberShareSnapshot.PromptPayload],
        canonicalPolls: [MemberShareSnapshot.PollPayload],
        canonicalMeetings: [MemberShareSnapshot.MeetingPayload],
        localMemberID: String,
        localMemberIDs: Set<String>? = nil,
        sinceCapturedAt: Date?
    ) -> [BookLoomNotificationEvent] {
        guard BookLoomNotificationPreferences.anyEnabled else { return [] }

        var ignoredMemberIDs = localMemberIDs ?? []
        ignoredMemberIDs.insert(localMemberID)

        var events: [BookLoomNotificationEvent] = []

        for submission in canonicalSubmissions where BookSubmissionStatus(rawValue: submission.initialStatusRaw) == .proposed {
            guard !previousSubmissionIDs.contains(submission.selectionID) else { continue }
            guard !ignoredMemberIDs.contains(submission.submittedByMemberID) else { continue }
            let title = submission.title.trimmedOrNil ?? "New book proposal"
            events.append(
                BookLoomNotificationEvent(
                    kind: .proposal,
                    title: "New proposal in \(clubName)",
                    body: "\(title) was added to the book list."
                )
            )
        }

        let latestOverridesByID = Dictionary(grouping: canonicalStatusOverrides, by: \.submissionSelectionID)
            .compactMapValues { $0.max(by: { $0.occurredAt < $1.occurredAt }) }
        if let newCurrentID = latestOverridesByID
            .filter({ _, override in override.statusRaw == BookSubmissionStatus.current.rawValue })
            .max(by: { $0.value.occurredAt < $1.value.occurredAt })?
            .key,
           newCurrentID != previousCurrentID,
           let newCurrent = canonicalSubmissions.first(where: { $0.selectionID == newCurrentID }) {
            let title = newCurrent.title.trimmedOrNil ?? "the next book"
            events.append(
                BookLoomNotificationEvent(
                    kind: .selection,
                    title: "\(clubName) picked a book",
                    body: "\(title) is now currently reading."
                )
            )
        }

        for poll in canonicalPolls
        where !previousPollIDs.contains(poll.pollID) && !ignoredMemberIDs.contains(poll.createdByMemberID) {
            let title = poll.title.trimmedOrNil ?? "A new pick poll"
            events.append(
                BookLoomNotificationEvent(
                    kind: .selection,
                    title: "New poll in \(clubName)",
                    body: "\(title) is open for voting."
                )
            )
        }

        for meeting in canonicalMeetings
        where !previousMeetingIDs.contains(meeting.meetingID) && !ignoredMemberIDs.contains(meeting.hostMemberID) {
            let title = meeting.title.trimmedOrNil ?? "A meeting"
            events.append(
                BookLoomNotificationEvent(
                    kind: .discussion,
                    title: "Meeting scheduled in \(clubName)",
                    body: "\(title) is on the calendar."
                )
            )
        }

        let baselineDate = sinceCapturedAt ?? .distantPast
        let recentRatingsBySubmission = Dictionary(grouping: canonicalRatings.filter { !ignoredMemberIDs.contains($0.memberID) && $0.createdAt > baselineDate }, by: \.submissionSelectionID)
        let recentNotesBySubmission = Dictionary(grouping: canonicalNotes.filter { !ignoredMemberIDs.contains($0.memberID) && $0.createdAt > baselineDate }, by: \.submissionSelectionID)
        let active = Set(recentRatingsBySubmission.keys).union(recentNotesBySubmission.keys)
        for submissionID in active {
            let submission = canonicalSubmissions.first { $0.selectionID == submissionID }
            let title = submission?.title.trimmedOrNil ?? "a book"
            events.append(
                BookLoomNotificationEvent(
                    kind: .discussion,
                    title: "New activity in \(clubName)",
                    body: "\(title) has new ratings or notes."
                )
            )
        }

        let newPrompts = canonicalPrompts.filter {
            !previousPromptIDs.contains($0.promptID) && !ignoredMemberIDs.contains($0.createdByMemberID) && !$0.createdByMemberID.isEmpty
        }
        if !newPrompts.isEmpty {
            let body: String
            if newPrompts.count == 1, let only = newPrompts.first?.question.trimmedOrNil {
                body = only
            } else {
                body = "\(newPrompts.count) new discussion prompts were added."
            }
            events.append(
                BookLoomNotificationEvent(
                    kind: .discussion,
                    title: "New prompt in \(clubName)",
                    body: body
                )
            )
        }

        return events
    }
}

enum BookLoomUserNotifications {
    static func authorizationStatus() async -> UNAuthorizationStatus {
        guard !Features.isRunningTests else { return .notDetermined }
        return await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    static func showsSystemSettingsNotice(for status: UNAuthorizationStatus) -> Bool {
        status == .denied
    }

    @MainActor
    static var systemNotificationSettingsURL: URL? {
        #if os(iOS)
        URL(string: UIApplication.openNotificationSettingsURLString)
        #elseif os(macOS)
        URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")
        #else
        nil
        #endif
    }

    static func requestAuthorizationIfNeeded() async -> Bool {
        guard !Features.isRunningTests else { return false }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .denied:
            return false
        case .notDetermined:
            do {
                return try await center.requestAuthorization(options: [.alert, .sound, .badge])
            } catch {
                return false
            }
        @unknown default:
            return false
        }
    }

    static func schedule(_ events: [BookLoomNotificationEvent]) async {
        guard !Features.isRunningTests else { return }
        let eligible = events.filter { BookLoomNotificationPreferences.isEnabled($0.kind) }
        guard !eligible.isEmpty else { return }
        guard await notificationsCanBeDelivered() else { return }

        for event in eligible {
            let content = UNMutableNotificationContent()
            content.title = event.title
            content.body = event.body
            content.sound = .default
            let request = UNNotificationRequest(
                identifier: "bookloom-\(UUID().uuidString)",
                content: content,
                trigger: nil
            )
            try? await UNUserNotificationCenter.current().add(request)
        }
    }

    static func notificationsCanBeDelivered() async -> Bool {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        default:
            return false
        }
    }
}

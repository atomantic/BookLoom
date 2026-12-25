import Foundation
import SwiftData
import UserNotifications

struct SelectionPollCandidateResult: Identifiable, Equatable {
    let id: String
    let score: Int
    let firstPlaceVotes: Int
    let rankedVotes: Int
}

struct SelectionPollTally: Equatable {
    let results: [SelectionPollCandidateResult]

    var leader: SelectionPollCandidateResult? { results.first }

    var winningResults: [SelectionPollCandidateResult] {
        guard let leader else { return [] }
        return results.filter { $0.score == leader.score }
    }

    var hasTie: Bool {
        winningResults.count > 1
    }
}

enum SelectionPollScorer {
    static func tally(votes: [BookVote], candidateIDs: [String]) -> SelectionPollTally {
        let candidates = SelectionPoll.uniqueCandidateIDs(candidateIDs)
        let allowedIDs = Set(candidates)
        var scores: [String: Int] = [:]
        var firstPlaceVotes: [String: Int] = [:]
        var rankedVotes: [String: Int] = [:]

        for vote in votes {
            let rankedIDs = SelectionPoll.uniqueRankedIDs(vote.rankedSubmissionIDs, allowedIDs: allowedIDs)
            for (index, candidateID) in rankedIDs.enumerated() {
                scores[candidateID, default: 0] += max(SelectionPoll.maxRanks - index, 1)
                rankedVotes[candidateID, default: 0] += 1
                if index == 0 {
                    firstPlaceVotes[candidateID, default: 0] += 1
                }
            }
        }

        let results = candidates.map {
            SelectionPollCandidateResult(
                id: $0,
                score: scores[$0, default: 0],
                firstPlaceVotes: firstPlaceVotes[$0, default: 0],
                rankedVotes: rankedVotes[$0, default: 0]
            )
        }
        .sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            // Swift's stable sort preserves candidate order for exact ties.
            return $0.firstPlaceVotes > $1.firstPlaceVotes
        }

        return SelectionPollTally(results: results)
    }
}

enum SelectionPollCoordinator {
    static func promoteWinner(
        _ winner: BookSubmission,
        in club: BookClub,
        pickedAt: Date = .now,
        actorMemberID: String = ""
    ) {
        if let current = club.sections.current, current !== winner {
            current.status = .completed
            current.completedAt = pickedAt
            club.recordStatusOverride(
                StatusOverrideEntry(
                    submissionSelectionID: current.selectionID,
                    statusRaw: BookSubmissionStatus.completed.rawValue,
                    pickedAt: current.pickedAt,
                    completedAt: pickedAt,
                    occurredAt: pickedAt,
                    actorMemberID: actorMemberID
                )
            )
        }
        winner.status = .current
        winner.pickedAt = pickedAt
        winner.completedAt = nil
        club.recordStatusOverride(
            StatusOverrideEntry(
                submissionSelectionID: winner.selectionID,
                statusRaw: BookSubmissionStatus.current.rawValue,
                pickedAt: pickedAt,
                completedAt: nil,
                occurredAt: pickedAt,
                actorMemberID: actorMemberID
            )
        )
    }
}

enum BookSubmissionStatusEditor {
    static func markComplete(
        _ submission: BookSubmission,
        in club: BookClub,
        actorMemberID: String = "",
        now: Date = .now
    ) {
        submission.status = .completed
        submission.completedAt = now
        club.recordStatusOverride(
            StatusOverrideEntry(
                submissionSelectionID: submission.selectionID,
                statusRaw: BookSubmissionStatus.completed.rawValue,
                pickedAt: submission.pickedAt,
                completedAt: now,
                occurredAt: now,
                actorMemberID: actorMemberID
            )
        )
    }

    static func moveToProposals(
        _ submission: BookSubmission,
        in club: BookClub,
        actorMemberID: String = "",
        now: Date = .now
    ) {
        submission.status = .proposed
        submission.pickedAt = nil
        submission.completedAt = nil
        club.recordStatusOverride(
            StatusOverrideEntry(
                submissionSelectionID: submission.selectionID,
                statusRaw: BookSubmissionStatus.proposed.rawValue,
                pickedAt: nil,
                completedAt: nil,
                occurredAt: now,
                actorMemberID: actorMemberID
            )
        )
    }
}

enum BookSubmissionDetailsEditor {
    static func recordDetailsOverride(
        _ submission: BookSubmission,
        in club: BookClub,
        actorMemberID: String = "",
        updatedAt: Date = .now
    ) {
        club.recordSubmissionDetailsOverride(
            SubmissionDetailsOverrideEntry(
                submissionSelectionID: submission.selectionID,
                title: submission.title,
                author: submission.author,
                isbn: submission.isbn,
                bookDescription: submission.bookDescription,
                publishedYear: submission.publishedYear,
                coverURL: submission.coverURL,
                externalProvider: submission.externalProvider,
                externalID: submission.externalID,
                updatedAt: updatedAt,
                actorMemberID: actorMemberID
            )
        )
    }

    static func recordDeletion(
        _ submission: BookSubmission,
        in club: BookClub,
        actorMemberID: String = "",
        deletedAt: Date = .now
    ) {
        club.recordSubmissionDeletion(
            SubmissionDeletionEntry(
                submissionSelectionID: submission.selectionID,
                deletedAt: deletedAt,
                actorMemberID: actorMemberID
            )
        )
    }
}

enum DiscussionPromptLibrary {
    static let starterQuestions: [String] = [
        "What scene or idea stayed with you after finishing?",
        "Which character, argument, or choice changed how you read the book?",
        "Where did the book slow down or lose the group?",
        "What would you ask the author if they joined this meeting?",
        "Who in the group would you recommend this to next?"
    ]

    static func ensureStarterPrompts(for submission: BookSubmission, context: ModelContext) {
        let existingStarterCount = (submission.discussionPrompts ?? [])
            .filter { !$0.isArchived && $0.source == .starter }
            .count
        guard existingStarterCount == 0 else { return }

        var prompts = submission.discussionPrompts ?? []
        for (index, question) in starterQuestions.enumerated() {
            let prompt = DiscussionPrompt(question: question, orderIndex: index, source: .starter)
            prompt.submission = submission
            context.insert(prompt)
            prompts.append(prompt)
        }
        submission.discussionPrompts = prompts
    }
}

struct ClubMemberDigest: Identifiable, Equatable {
    /// Synthetic key used when a contributor was seen by name only and has no
    /// real `MemberIdentity.memberID`. Such digests cannot be tracked across
    /// devices, so admin/removal actions on them are intentionally disabled.
    static let nameOnlyPrefix = "name:"

    let id: String
    let memberIDs: Set<String>
    let name: String
    let activityCount: Int

    var isNameOnly: Bool { memberIDs.isEmpty }
}

enum ClubMemberCollector {
    static func collect(from club: BookClub) -> [ClubMemberDigest] {
        var members: [String: (representativeID: String, memberIDs: Set<String>, name: String, activityCount: Int)] = [:]
        let removedPersonKeys = Set(club.removedMemberIDs.map(club.canonicalMemberKey))

        func insert(memberID: String, memberName: String, activity: Int = 1) {
            let trimmedName = memberName.trimmedOrNil ?? "Unknown member"
            let resolvedMemberID = memberID.trimmedOrNil
            let key = resolvedMemberID.map(club.canonicalMemberKey)
                ?? "\(ClubMemberDigest.nameOnlyPrefix)\(trimmedName.lowercased())"
            guard !removedPersonKeys.contains(key) else { return }
            let existing = members[key]
            var memberIDs = existing?.memberIDs ?? []
            if let resolvedMemberID {
                memberIDs.insert(resolvedMemberID)
            }
            let representativeID: String
            if let resolvedMemberID, resolvedMemberID == club.creatorMemberID {
                representativeID = resolvedMemberID
            } else {
                representativeID = existing?.representativeID
                    ?? resolvedMemberID
                    ?? key
            }
            members[key] = (
                representativeID: representativeID,
                memberIDs: memberIDs,
                name: existing?.name.trimmedOrNil ?? trimmedName,
                activityCount: (existing?.activityCount ?? 0) + activity
            )
        }

        for submission in club.allSubmissions {
            insert(memberID: submission.submittedByMemberID, memberName: submission.submittedBy)
            for rating in submission.ratings ?? [] {
                insert(memberID: rating.memberID, memberName: rating.memberName)
            }
            for note in submission.notes ?? [] {
                insert(memberID: note.memberID, memberName: note.memberName)
            }
        }

        for meeting in club.allMeetings {
            insert(memberID: meeting.hostMemberID, memberName: meeting.hostName)
            for rsvp in meeting.rsvps ?? [] {
                insert(memberID: rsvp.memberID, memberName: rsvp.memberName)
            }
        }

        for poll in club.allSelectionPolls {
            for vote in poll.votes ?? [] {
                insert(memberID: vote.memberID, memberName: vote.memberName)
            }
        }

        for (memberID, name) in club.knownMemberRoster {
            insert(memberID: memberID, memberName: name, activity: 0)
        }

        return members
            .map {
                ClubMemberDigest(
                    id: $0.value.representativeID,
                    memberIDs: $0.value.memberIDs,
                    name: $0.value.name,
                    activityCount: $0.value.activityCount
                )
            }
            .sorted {
                if $0.activityCount != $1.activityCount { return $0.activityCount > $1.activityCount }
                return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
    }
}

enum MeetingReminderPlanner {
    static func reminderDates(scheduledAt: Date, offsetsMinutes: [Int], now: Date = .now) -> [Date] {
        offsetsMinutes
            .filter { $0 >= 0 }
            .map { scheduledAt.addingTimeInterval(TimeInterval(-$0 * 60)) }
            .filter { $0 > now && $0 <= scheduledAt }
            .sorted()
    }
}

struct MeetingReminderSchedule: Sendable {
    let identifiers: [String]
    /// Picks out the meeting's already-pending requests, which this schedule replaces.
    let cancellationMarkers: [String]
    let scheduledAt: Date
    let offsetsMinutes: [Int]
    let title: String
    let bookTitle: String?
}

enum MeetingReminderScheduler {
    static let identifierPrefix = "bookloom.meeting."

    static func schedule(for meeting: ClubMeeting) -> MeetingReminderSchedule {
        MeetingReminderSchedule(
            identifiers: identifiers(for: meeting),
            cancellationMarkers: cancellationMarkers(for: [meeting]),
            scheduledAt: meeting.scheduledAt,
            offsetsMinutes: meeting.isCompleted ? [] : meeting.reminderOffsets,
            title: meeting.displayTitle,
            bookTitle: meeting.bookSubmission?.displayTitle.trimmedOrNil
        )
    }

    /// Tail of the reminder operations, which run strictly in the order requested.
    @MainActor private static var lastOperation: Task<Void, Never>?

    /// Keeps a schedule that is still awaiting permission from adding requests
    /// after a later cancellation has already run.
    @MainActor
    @discardableResult
    static func enqueue(_ operation: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        let previous = lastOperation
        let task = Task {
            await previous?.value
            await operation()
        }
        lastOperation = task
        return task
    }

    @MainActor
    static func scheduleReminders(_ schedule: MeetingReminderSchedule) {
        enqueue { await replaceReminders(with: schedule) }
    }

    private static func replaceReminders(with schedule: MeetingReminderSchedule) async {
        await removeReminders(matching: schedule.cancellationMarkers)
        // A completed meeting, or one without reminders, must not prompt for permission.
        guard !schedule.offsetsMinutes.isEmpty else { return }
        let center = UNUserNotificationCenter.current()
        let activeIdentifiers = schedule.identifiers

        do {
            let granted = try await center.requestAuthorization(options: [.alert, .badge, .sound])
            guard granted else { return }

            let reminderDates = MeetingReminderPlanner.reminderDates(
                scheduledAt: schedule.scheduledAt,
                offsetsMinutes: schedule.offsetsMinutes
            )

            for (index, reminderDate) in reminderDates.enumerated() {
                let content = UNMutableNotificationContent()
                content.title = schedule.title
                content.body = reminderBody(for: schedule)
                content.sound = .default

                let trigger = UNCalendarNotificationTrigger(
                    dateMatching: Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: reminderDate),
                    repeats: false
                )
                let request = UNNotificationRequest(
                    identifier: activeIdentifiers[safe: index] ?? "bookloom.meeting.\(index)",
                    content: content,
                    trigger: trigger
                )
                try await center.add(request)
            }
        } catch {
            // Notification permissions are user-controlled; scheduling failure should not block saving a meeting.
        }
    }

    static func identifiers(for meeting: ClubMeeting) -> [String] {
        meeting.reminderOffsets.enumerated().map { index, offset in
            "\(identifierPrefix)\(meeting.meetingID).\(offset).\(index)"
        }
    }

    /// Substrings of the pending request identifiers that belong to `meetings`.
    /// Read these while the rows are still live, before deleting them.
    static func cancellationMarkers(for meetings: [ClubMeeting]) -> [String] {
        meetings.flatMap { meeting in
            var markers: [String] = []
            if !meeting.meetingID.isEmpty {
                markers.append("\(identifierPrefix)\(meeting.meetingID).")
            }
            // Older builds keyed requests on the description of `persistentModelID`.
            // It embeds a per-launch memory address, so it can't be rebuilt; only
            // the store URL inside it is stable.
            let legacy = String(describing: meeting.persistentModelID)
            if let url = legacy.range(of: "<x-coredata://[^>]+>", options: .regularExpression) {
                markers.append(String(legacy[url]))
            }
            return markers
        }
    }

    static func identifiers(_ pending: [String], matching markers: [String]) -> [String] {
        pending.filter { identifier in
            identifier.hasPrefix(identifierPrefix) && markers.contains { marker in
                // Store URLs sit inside a legacy identifier; everything else starts one.
                marker.hasPrefix("<") ? identifier.contains(marker) : identifier.hasPrefix(marker)
            }
        }
    }

    /// Fire-and-forget removal for deleted or completed meetings.
    @MainActor
    static func cancelReminders(matching markers: [String]) {
        // Tests must not touch the machine's real notification center.
        guard !markers.isEmpty, !Features.isRunningTests else { return }
        enqueue { await removeReminders(matching: markers) }
    }

    private static func removeReminders(matching markers: [String]) async {
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests().map(\.identifier)
        center.removePendingNotificationRequests(withIdentifiers: identifiers(pending, matching: markers))
    }

    private static func reminderBody(for schedule: MeetingReminderSchedule) -> String {
        if let title = schedule.bookTitle {
            return "Your book club is meeting about \(title)."
        }
        return "Your book club meeting is coming up."
    }
}

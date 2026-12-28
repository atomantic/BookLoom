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

    /// The top result once it has points; a poll with no votes has no leader and no tie.
    var leader: SelectionPollCandidateResult? { results.first.flatMap { $0.score > 0 ? $0 : nil } }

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
        let primaryCurrent = club.sections.current
        if let primaryCurrent, primaryCurrent !== winner {
            BookSubmissionStatusEditor.markComplete(primaryCurrent, in: club, actorMemberID: actorMemberID, now: pickedAt)
        }
        for submission in club.allSubmissions
        where submission.status == .current && submission !== winner && submission !== primaryCurrent {
            BookSubmissionStatusEditor.moveToProposals(submission, in: club, actorMemberID: actorMemberID, now: pickedAt)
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

    /// Closes every open poll that offered `winner`, so picking a book never
    /// leaves its vote open. Any member may close a poll, including another
    /// member's: the change is published as the actor's override.
    static func closePolls(picking winner: BookSubmission, in club: BookClub, actorMemberID: String) {
        for poll in club.selectionPolls ?? [] where poll.isOpen && poll.candidateIDs.contains(winner.selectionID) {
            poll.status = .closed
            poll.winnerSubmissionID = winner.selectionID
            recordPollOverride(poll, in: club, actorMemberID: actorMemberID)
        }
    }

    static func recordPollOverride(
        _ poll: SelectionPoll,
        in club: BookClub,
        actorMemberID: String = "",
        updatedAt: Date = .now
    ) {
        if poll.pollID.isEmpty {
            poll.pollID = UUID().uuidString
        }
        poll.statusUpdatedAt = updatedAt
        poll.statusUpdatedByMemberID = actorMemberID
        club.recordPollOverride(
            PollOverrideEntry(
                pollID: poll.pollID,
                statusRaw: poll.statusRaw,
                winnerSubmissionID: poll.winnerSubmissionID,
                updatedAt: updatedAt,
                actorMemberID: actorMemberID
            )
        )
    }
}

@MainActor
private enum OverrideSaveTransaction {
    static func perform(
        in club: BookClub,
        context: ModelContext,
        actorMemberID: String,
        actorMemberName: String,
        save: (() throws -> Void)?,
        mutation: () -> Void,
        restorePersistedFields: () -> Void
    ) throws {
        let checkpoint = OverrideLogCheckpoint(zone: club.cloudZoneName)
        mutation()
        CoverDataCleanup.clearPersistedCoverData(in: club)
        do {
            try (save ?? { try context.save() })()
        } catch {
            restorePersistedFields()
            context.rollbackFailedSave()
            checkpoint.restore()
            throw error
        }
        SharedClubSync.publishIfNeeded(
            club,
            context: context,
            localMemberID: actorMemberID,
            localMemberName: actorMemberName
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
        // Preserve the ordering of legacy picks that use submittedAt as their pick date.
        if submission.status == .current && submission.pickedAt == nil {
            submission.pickedAt = submission.submittedAt
        }
        // A future pick date (fast member clock) is not a real pick; publish none.
        if let pickedAt = submission.pickedAt, pickedAt > now {
            submission.pickedAt = nil
        }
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

    @MainActor
    static func moveSubmissionToImports(
        _ submission: BookSubmission,
        inbox: GoodreadsImportInbox,
        in club: BookClub,
        context: ModelContext,
        actorMemberID: String,
        actorMemberName: String,
        deletedAt: Date = .now,
        save: (() throws -> Void)? = nil,
        publish: @MainActor (BookClub, ModelContext, String, String) -> Void = LibraryMutationService.publishClub
    ) throws -> Bool {
        guard let staged = GoodreadsImportInbox.stageSubmissionForShelf(submission) else { return false }
        let selectionID = submission.selectionID
        let previousPendingImport = inbox.existingPendingImport(for: staged.url)
        let wasSkippedThisSession = inbox.isSkippedThisSession(staged.url)
        let entry = SubmissionDeletionEntry(
            submissionSelectionID: selectionID,
            deletedAt: deletedAt,
            actorMemberID: actorMemberID
        )
        // Commit the staged import to UserDefaults BEFORE deleting from
        // SwiftData so an exit right after SwiftData commits never loses the
        // book. Record the deletion tombstone only AFTER SwiftData commits so
        // a crash before save never propagates an uncommitted deletion.
        inbox.commitStagedShelfImport(staged)

        let isolated = save == nil
            ? context.makeIsolatedContextIfSafe(persistedModels: [submission, club])
            : nil

        do {
            if let isolated {
                if let isolatedSubmission = try isolated.fetchModel(BookSubmission.self, id: submission.persistentModelID) {
                    isolated.delete(isolatedSubmission)
                }
                if let isolatedClub = try isolated.fetchModel(BookClub.self, id: club.persistentModelID) {
                    CoverDataCleanup.clearPersistedCoverData(in: isolatedClub)
                }
                try isolated.save()
            } else {
                context.delete(submission)
                CoverDataCleanup.clearPersistedCoverData(in: club)
                try (save ?? { try context.save() })()
            }
        } catch {
            if isolated == nil {
                context.rollbackFailedSave()
            }
            inbox.restorePendingImport(
                url: staged.url,
                previous: previousPendingImport,
                wasSkippedThisSession: wasSkippedThisSession
            )
            throw error
        }
        if club.modelContext != nil {
            club.recordSubmissionDeletion(entry)
            publish(club, context, actorMemberID, actorMemberName)
        }
        return true
    }
}

/// Deletes a meeting, poll or prompt on behalf of the member who created it.
@MainActor
enum ClubItemDeletion {
    typealias Publish = @MainActor (BookClub, ModelContext, String, String) -> Void

    static func isCreator(_ creatorMemberID: String, in club: BookClub?, memberID: String) -> Bool {
        guard let club, club.isAttachedToContext, !creatorMemberID.isEmpty else { return false }
        return club.relatedMemberIDs(to: memberID).contains(creatorMemberID)
    }

    static func delete(
        _ meeting: ClubMeeting,
        in club: BookClub,
        context: ModelContext,
        actorMemberID: String,
        actorMemberName: String,
        save: (() throws -> Void)? = nil,
        publish: Publish = LibraryMutationService.publishClub,
        updateReminders: @MainActor ([MeetingReminderChange], String) -> Void = MeetingReminderScheduler.updateAfterMerge
    ) throws {
        // Both are unreadable once the row is gone.
        let meetingID = meeting.meetingID
        let markers = MeetingReminderScheduler.cancellationMarkers(for: [meeting], discardingAmbiguousLegacy: true)
        try delete(
            meeting, itemID: meetingID, kind: ItemDeletionEntry.meetingKind, in: club, context: context,
            actorMemberID: actorMemberID, actorMemberName: actorMemberName, save: save, publish: publish
        )
        updateReminders([.deleted(meetingID: meetingID, markers: markers)], club.cloudZoneName)
    }

    static func delete(
        _ poll: SelectionPoll,
        in club: BookClub,
        context: ModelContext,
        actorMemberID: String,
        actorMemberName: String,
        save: (() throws -> Void)? = nil,
        publish: Publish = LibraryMutationService.publishClub
    ) throws {
        try delete(
            poll, itemID: poll.pollID, kind: ItemDeletionEntry.pollKind, in: club, context: context,
            actorMemberID: actorMemberID, actorMemberName: actorMemberName, save: save, publish: publish
        )
    }

    static func delete(
        _ prompt: DiscussionPrompt,
        in club: BookClub,
        context: ModelContext,
        actorMemberID: String,
        actorMemberName: String,
        save: (() throws -> Void)? = nil,
        publish: Publish = LibraryMutationService.publishClub
    ) throws {
        try delete(
            prompt, itemID: prompt.promptID, kind: ItemDeletionEntry.promptKind, in: club, context: context,
            actorMemberID: actorMemberID, actorMemberName: actorMemberName, save: save, publish: publish
        )
    }

    private static func delete(
        _ item: some PersistentModel,
        itemID: String,
        kind: String,
        in club: BookClub,
        context: ModelContext,
        actorMemberID: String,
        actorMemberName: String,
        save: (() throws -> Void)?,
        publish: Publish
    ) throws {
        CoverDataCleanup.clearPersistedCoverData(in: club)
        context.delete(item)
        try context.saveOrRollback(save)
        // Recorded only after the save, so a failed delete is never published.
        // A row without an ID was never published.
        if !itemID.isEmpty {
            club.recordItemDeletion(ItemDeletionEntry(
                itemID: itemID, kind: kind, deletedAt: .now, actorMemberID: actorMemberID
            ))
        }
        publish(club, context, actorMemberID, actorMemberName)
    }
}

/// Creates a meeting, poll or prompt. Each is stamped with its creator's ID:
/// sync publishes only a member's own items, and drops meetings and polls that
/// no member's record lists.
@MainActor
enum ClubItemCreation {
    typealias Publish = ClubItemDeletion.Publish

    @discardableResult
    static func scheduleMeeting(
        _ draft: MeetingFormDraft,
        currentSubmission: BookSubmission?,
        in club: BookClub,
        context: ModelContext,
        actorMemberID: String,
        actorMemberName: String,
        save: (() throws -> Void)? = nil,
        publish: Publish = LibraryMutationService.publishClub,
        scheduleReminders: @MainActor (ClubMeeting, String) -> Void = {
            MeetingReminderScheduler.scheduleReminders(for: $0, zoneName: $1)
        }
    ) throws -> ClubMeeting {
        let meeting = ClubMeeting(hostMemberID: actorMemberID)
        draft.write(to: meeting, fallbackHostName: actorMemberName)
        CoverDataCleanup.clearPersistedCoverData(in: club)
        context.insert(meeting)
        club.addMeeting(meeting)
        meeting.upsertRSVP(memberID: actorMemberID, memberName: actorMemberName, status: .attending)
        if let currentSubmission, currentSubmission.isAttachedToContext {
            meeting.bookSubmission = currentSubmission
            DiscussionPromptLibrary.ensureStarterPrompts(for: currentSubmission, context: context)
        }
        try context.saveOrRollback(save)
        publish(club, context, actorMemberID, actorMemberName)
        scheduleReminders(meeting, club.cloudZoneName)
        return meeting
    }

    @discardableResult
    static func startPoll(
        title: String = "",
        candidates: [BookSubmission],
        isAnonymousResults: Bool = true,
        in club: BookClub,
        context: ModelContext,
        actorMemberID: String,
        actorMemberName: String,
        save: (() throws -> Void)? = nil,
        publish: Publish = LibraryMutationService.publishClub
    ) throws -> SelectionPoll {
        let poll = SelectionPoll(
            title: title.trimmedOrNil ?? "Next Book Vote",
            candidates: candidates,
            isAnonymousResults: isAnonymousResults
        )
        poll.createdByMemberID = actorMemberID
        CoverDataCleanup.clearPersistedCoverData(in: club)
        context.insert(poll)
        club.addSelectionPoll(poll)
        try context.saveOrRollback(save)
        publish(club, context, actorMemberID, actorMemberName)
        return poll
    }

    /// Adds a member's own discussion question to a book.
    static func addPrompt(
        _ question: String,
        to submission: BookSubmission,
        context: ModelContext,
        actorMemberID: String,
        actorMemberName: String,
        save: (() throws -> Void)? = nil,
        publish: Publish = LibraryMutationService.publishClub
    ) throws {
        let club = submission.bookClub
        var prompts = submission.discussionPrompts ?? []
        let prompt = DiscussionPrompt(question: question, orderIndex: prompts.count, source: .custom)
        prompt.submission = submission
        prompt.createdByMemberID = actorMemberID
        if let club {
            CoverDataCleanup.clearPersistedCoverData(in: club)
        }
        context.insert(prompt)
        prompts.append(prompt)
        submission.discussionPrompts = prompts
        try context.saveOrRollback(save)
        if let club {
            publish(club, context, actorMemberID, actorMemberName)
        }
    }
}

enum ClubMeetingEditor {
    static func recordDetailsOverride(
        _ meeting: ClubMeeting,
        in club: BookClub,
        actorMemberID: String = "",
        updatedAt: Date = .now
    ) {
        if meeting.meetingID.isEmpty {
            meeting.meetingID = UUID().uuidString
        }
        meeting.detailsUpdatedAt = updatedAt
        meeting.detailsUpdatedByMemberID = actorMemberID
        let existing = club.meetingOverrideLog.first {
            $0.meetingID == meeting.meetingID && $0.actorMemberID == actorMemberID
        }
        let preservedCompletionAt = existing?.effectiveCompletionUpdatedAt
        let preservedCompletedAt = preservedCompletionAt != nil ? existing?.completedAt : meeting.completedAt
        club.recordMeetingOverride(
            MeetingOverrideEntry(
                meetingID: meeting.meetingID,
                title: meeting.title,
                scheduledAt: meeting.scheduledAt,
                hostName: meeting.hostName,
                location: meeting.location,
                meetingURL: meeting.meetingURL,
                reminderOffsetsRaw: ClubMeeting.sanitizedReminderOffsetsRaw(meeting.reminderOffsetsRaw),
                agenda: meeting.agenda,
                completedAt: preservedCompletedAt,
                updatedAt: max(existing?.updatedAt ?? .distantPast, updatedAt),
                actorMemberID: actorMemberID,
                detailsUpdatedAt: updatedAt,
                completionUpdatedAt: preservedCompletionAt
            )
        )
    }

    static func recordCompletionOverride(
        _ meeting: ClubMeeting,
        in club: BookClub,
        actorMemberID: String = "",
        updatedAt: Date = .now
    ) {
        if meeting.meetingID.isEmpty {
            meeting.meetingID = UUID().uuidString
        }
        meeting.completionUpdatedAt = updatedAt
        meeting.completionUpdatedByMemberID = actorMemberID
        let existing = club.meetingOverrideLog.first {
            $0.meetingID == meeting.meetingID && $0.actorMemberID == actorMemberID
        }
        let preservedDetailsAt = existing?.effectiveDetailsUpdatedAt
        let preservedDetails = preservedDetailsAt != nil ? existing : nil
        club.recordMeetingOverride(
            MeetingOverrideEntry(
                meetingID: meeting.meetingID,
                title: preservedDetails?.title ?? meeting.title,
                scheduledAt: preservedDetails?.scheduledAt ?? meeting.scheduledAt,
                hostName: preservedDetails?.hostName ?? meeting.hostName,
                location: preservedDetails?.location ?? meeting.location,
                meetingURL: preservedDetails?.meetingURL ?? meeting.meetingURL,
                reminderOffsetsRaw: ClubMeeting.sanitizedReminderOffsetsRaw(preservedDetails?.reminderOffsetsRaw ?? meeting.reminderOffsetsRaw),
                agenda: preservedDetails?.agenda ?? meeting.agenda,
                completedAt: meeting.completedAt,
                updatedAt: max(existing?.updatedAt ?? .distantPast, updatedAt),
                actorMemberID: actorMemberID,
                detailsUpdatedAt: preservedDetailsAt,
                completionUpdatedAt: updatedAt
            )
        )
    }

    @MainActor
    static func saveDetailsEdit(
        _ meeting: ClubMeeting,
        in club: BookClub,
        context: ModelContext,
        actorMemberID: String,
        actorMemberName: String,
        updatedAt: Date = .now,
        save: (() throws -> Void)? = nil
    ) throws {
        let previousDetailsAt = meeting.detailsUpdatedAt
        let previousDetailsBy = meeting.detailsUpdatedByMemberID
        try OverrideSaveTransaction.perform(
            in: club,
            context: context,
            actorMemberID: actorMemberID,
            actorMemberName: actorMemberName,
            save: save,
            mutation: { recordDetailsOverride(meeting, in: club, actorMemberID: actorMemberID, updatedAt: updatedAt) },
            restorePersistedFields: {
                if meeting.persistentModelID.storeIdentifier != nil {
                    if let persisted = try? ModelContext(context.container).fetchModel(ClubMeeting.self, id: meeting.persistentModelID) {
                        meeting.title = persisted.title
                        meeting.scheduledAt = persisted.scheduledAt
                        meeting.hostName = persisted.hostName
                        meeting.location = persisted.location
                        meeting.meetingURL = persisted.meetingURL
                        meeting.reminderOffsetsRaw = persisted.reminderOffsetsRaw
                        meeting.agenda = persisted.agenda
                    }
                }
                meeting.detailsUpdatedAt = previousDetailsAt
                meeting.detailsUpdatedByMemberID = previousDetailsBy
            }
        )
    }

    @MainActor
    static func saveCompletionToggle(
        _ meeting: ClubMeeting,
        in club: BookClub,
        context: ModelContext,
        actorMemberID: String,
        actorMemberName: String,
        updatedAt: Date = .now,
        save: (() throws -> Void)? = nil
    ) throws {
        let previousCompletionAt = meeting.completionUpdatedAt
        let previousCompletionBy = meeting.completionUpdatedByMemberID
        try OverrideSaveTransaction.perform(
            in: club,
            context: context,
            actorMemberID: actorMemberID,
            actorMemberName: actorMemberName,
            save: save,
            mutation: { recordCompletionOverride(meeting, in: club, actorMemberID: actorMemberID, updatedAt: updatedAt) },
            restorePersistedFields: {
                if meeting.persistentModelID.storeIdentifier != nil {
                    if let persisted = try? ModelContext(context.container).fetchModel(ClubMeeting.self, id: meeting.persistentModelID) {
                        meeting.completedAt = persisted.completedAt
                    }
                }
                meeting.completionUpdatedAt = previousCompletionAt
                meeting.completionUpdatedByMemberID = previousCompletionBy
            }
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
    private struct Accumulator {
        var representativeID: String
        var memberIDs: Set<String>
        var rosterName: String?
        var activityName: String?
        var activityCount: Int
    }

    static func collect(from club: BookClub) -> [ClubMemberDigest] {
        var members: [String: Accumulator] = [:]
        let removedPersonKeys = Set(club.removedMemberIDs.map(club.canonicalMemberKey))

        /// `memberName` is nil when the row's name belongs to someone else (a meeting's typed host).
        /// Such rows still count as activity for `memberID`, but never supply its name.
        func insert(memberID: String, memberName: String?, activity: Int = 1, isRoster: Bool = false) {
            let trimmedName = memberName?.trimmedOrNil
            let resolvedMemberID = memberID.trimmedOrNil
            let key = resolvedMemberID.map(club.canonicalMemberKey)
                ?? "\(ClubMemberDigest.nameOnlyPrefix)\((trimmedName ?? "Unknown member").lowercased())"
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
            members[key] = Accumulator(
                representativeID: representativeID,
                memberIDs: memberIDs,
                rosterName: isRoster ? (existing?.rosterName ?? trimmedName) : existing?.rosterName,
                activityName: isRoster ? existing?.activityName : (existing?.activityName ?? trimmedName),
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
            // The typed host name is free text. Only the scheduler's ID identifies a person.
            let hasHostID = meeting.hostMemberID.trimmedOrNil != nil
            insert(memberID: meeting.hostMemberID, memberName: hasHostID ? nil : meeting.hostName)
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
            insert(memberID: memberID, memberName: name, activity: 0, isRoster: true)
        }

        return members
            .map {
                ClubMemberDigest(
                    id: $0.value.representativeID,
                    memberIDs: $0.value.memberIDs,
                    name: $0.value.rosterName ?? $0.value.activityName ?? "Unknown member",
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
            .map { scheduledAt.addingTimeInterval(TimeInterval($0) * -60) }
            .filter { $0 > now && $0 <= scheduledAt }
            .sorted()
    }
}

struct MeetingReminderDetails: Equatable, Sendable {
    let isCompleted: Bool
    let scheduledAt: Date
    let offsetsMinutes: [Int]
    let title: String
    let bookSelectionID: String?
    let bookTitle: String?
}

struct MeetingReminderSchedule: Sendable {
    let meetingID: String
    let details: MeetingReminderDetails
    let identifiers: [String]
    /// Picks out the meeting's already-pending requests, which this schedule replaces.
    let cancellationMarkers: [String]
}

enum MeetingReminderChange: Sendable {
    case deleted(meetingID: String, markers: [String])
    case completed(meetingID: String, markers: [String])
    case updated(MeetingReminderSchedule)

    var meetingID: String {
        switch self {
        case let .deleted(id, _), let .completed(id, _): id
        case let .updated(schedule): schedule.meetingID
        }
    }
}

@MainActor
struct MeetingReminderNotifications {
    let pendingIdentifiers: () async -> [String]
    let removePending: ([String]) -> Void
    let deliveredIdentifiers: () async -> [String]
    let removeDelivered: ([String]) -> Void
    let canSchedule: () async -> Bool
    let add: (UNNotificationRequest) async throws -> Void

    static var system: Self {
        let center = UNUserNotificationCenter.current()
        return Self(
            pendingIdentifiers: { await center.pendingNotificationRequests().map(\.identifier) },
            removePending: center.removePendingNotificationRequests(withIdentifiers:),
            deliveredIdentifiers: { await center.deliveredNotifications().map(\.request.identifier) },
            removeDelivered: center.removeDeliveredNotifications(withIdentifiers:),
            canSchedule: BookLoomUserNotifications.notificationsCanBeDelivered,
            add: { try await center.add($0) }
        )
    }
}

enum MeetingReminderScheduler {
    static let identifierPrefix = "bookloom.club-meeting."
    private static let legacyIdentifierPrefix = "bookloom.meeting."
    static let remotelyCompletedKey = "net.shadowpuppet.BookLoom.remotelyCompletedMeetingReminders"

    static func schedule(for meeting: ClubMeeting) -> MeetingReminderSchedule {
        MeetingReminderSchedule(
            meetingID: meeting.meetingID,
            details: reminderDetails(for: meeting),
            identifiers: identifiers(for: meeting),
            cancellationMarkers: cancellationMarkers(for: [meeting])
        )
    }

    static func reminderDetails(for meeting: ClubMeeting) -> MeetingReminderDetails {
        MeetingReminderDetails(
            isCompleted: meeting.isCompleted,
            scheduledAt: meeting.scheduledAt,
            offsetsMinutes: meeting.isCompleted ? [] : supportedOffsets(for: meeting),
            title: meeting.displayTitle,
            bookSelectionID: meeting.bookSubmission?.selectionID,
            bookTitle: meeting.bookSubmission?.displayTitle.trimmedOrNil
        )
    }

    /// Tail of the reminder operations, which run strictly in the order requested.
    @MainActor private static var lastOperation: Task<Void, Never>?
    @MainActor private static var pendingUpdates: [String: [MeetingReminderChange]] = [:]

    /// Keeps a schedule that is still awaiting permission from adding requests
    /// after a later cancellation has already run.
    @MainActor
    @discardableResult
    static func enqueue(_ operation: @escaping @MainActor @Sendable () async -> Void) -> Task<Void, Never> {
        let previous = lastOperation
        let task = Task {
            await previous?.value
            await operation()
        }
        lastOperation = task
        return task
    }

    @MainActor
    static func scheduleReminders(for meeting: ClubMeeting, zoneName: String) {
        let schedule = schedule(for: meeting)
        enqueue {
            pendingUpdates[zoneName]?.removeAll { $0.meetingID == schedule.meetingID }
            updateCompletionRecord(zoneName: zoneName, meetingID: schedule.meetingID, restoreOnReopen: false)
            let notifications = MeetingReminderNotifications.system
            await removeReminders(matching: schedule.cancellationMarkers, using: notifications)
            // A completed meeting, or one without reminders, must not prompt for permission.
            guard !schedule.identifiers.isEmpty else { return }
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.alert, .badge, .sound])) == true else { return }
            _ = await addReminders(for: schedule, using: notifications)
        }
    }

    @MainActor
    private static func addReminders(
        for schedule: MeetingReminderSchedule,
        using notifications: MeetingReminderNotifications,
        preserving pending: [String]? = nil
    ) async -> [String]? {
        var added: [String] = []
        do {
            let reminderDates = MeetingReminderPlanner.reminderDates(
                scheduledAt: schedule.details.scheduledAt,
                offsetsMinutes: schedule.details.offsetsMinutes
            )

            for (identifier, reminderDate) in zip(schedule.identifiers.suffix(reminderDates.count), reminderDates) {
                let content = UNMutableNotificationContent()
                content.title = schedule.details.title
                content.body = reminderBody(for: schedule.details)
                content.sound = .default

                let trigger = UNCalendarNotificationTrigger(
                    dateMatching: Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: reminderDate),
                    repeats: false
                )
                let request = UNNotificationRequest(
                    identifier: identifier,
                    content: content,
                    trigger: trigger
                )
                try await notifications.add(request)
                added.append(identifier)
            }
            return added
        } catch {
            if let pending {
                let newRequests = added.filter { !pending.contains($0) }
                if !newRequests.isEmpty { notifications.removePending(newRequests) }
            }
            return nil
        }
    }

    static func identifiers(for meeting: ClubMeeting) -> [String] {
        guard !meeting.isCompleted, let marker = scopedMarker(for: meeting) else { return [] }
        return supportedOffsets(for: meeting).enumerated().map { index, offset in
            "\(marker)\(offset).\(index)"
        }
    }

    private static func scopedMarker(for meeting: ClubMeeting) -> String? {
        scopedMarker(meetingID: meeting.meetingID, zoneName: meeting.bookClub?.cloudZoneName ?? "")
    }

    private static func scopedMarker(meetingID: String, zoneName: String) -> String? {
        guard !zoneName.isEmpty, !meetingID.isEmpty else { return nil }
        // Base64 components cannot contain the separator, even when remotely supplied IDs do.
        let zone = Data(zoneName.utf8).base64EncodedString()
        let encodedID = Data(meetingID.utf8).base64EncodedString()
        return "\(identifierPrefix)\(zone).\(encodedID)."
    }

    /// The meeting a scoped identifier belongs to. Legacy identifiers name no zone.
    static func scopedMeeting(of identifier: String) -> (zoneName: String, meetingID: String)? {
        guard identifier.hasPrefix(identifierPrefix) else { return nil }
        let names = identifier.dropFirst(identifierPrefix.count).split(separator: ".").prefix(2).compactMap {
            Data(base64Encoded: String($0)).flatMap { String(data: $0, encoding: .utf8) }
        }
        return names.count == 2 ? (names[0], names[1]) : nil
    }

    private static func supportedOffsets(for meeting: ClubMeeting) -> [Int] {
        // Offsets from a shared snapshot are untrusted, including values that
        // would overflow when the planner converts minutes to seconds.
        let selected = Set(meeting.reminderOffsets)
        return MeetingReminderOffset.allCases.map(\.rawValue).filter(selected.contains).sorted(by: >)
    }

    /// Matching keys for pending requests that belong to `meetings`.
    /// Read these while the rows are still live, before deleting them.
    static func cancellationMarkers(
        for meetings: [ClubMeeting],
        discardingAmbiguousLegacy: Bool = false
    ) -> [String] {
        meetings.flatMap { meeting in
            var markers: [String] = []
            if let marker = scopedMarker(for: meeting) { markers.append(marker) }
            let meetingID = meeting.meetingID
            // On deletion, discard ambiguous legacy requests before a surviving
            // duplicate can become their sole apparent owner.
            if !meetingID.isEmpty, discardingAmbiguousLegacy || canAdoptLegacyReminder(for: meeting) {
                markers.append("\(legacyIdentifierPrefix)\(meetingID).")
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

    /// Matching keys for a deleted meeting whose row is already gone.
    static func cancellationMarkers(meetingID: String, zoneName: String) -> [String] {
        guard let marker = scopedMarker(meetingID: meetingID, zoneName: zoneName) else { return [] }
        return [marker, "\(legacyIdentifierPrefix)\(meetingID)."]
    }

    private static func canAdoptLegacyReminder(for meeting: ClubMeeting) -> Bool {
        guard let context = meeting.modelContext else { return false }
        let meetingID = meeting.meetingID
        let descriptor = FetchDescriptor<ClubMeeting>(predicate: #Predicate { $0.meetingID == meetingID })
        return (try? context.fetchCount(descriptor)) == 1
    }

    static func identifiers(_ pending: [String], matching markers: [String]) -> [String] {
        pending.filter { identifier in
            let isLegacy = identifier.hasPrefix(legacyIdentifierPrefix)
            guard isLegacy || identifier.hasPrefix(identifierPrefix) else { return false }
            let meetingMarker = identifier.split(separator: ".", omittingEmptySubsequences: false)
                .dropLast(2).joined(separator: ".") + "."
            return markers.contains { marker in
                if marker == identifierPrefix || marker == legacyIdentifierPrefix {
                    return identifier.hasPrefix(marker)
                }
                if marker.hasPrefix("<") { return isLegacy && identifier.contains(marker) }
                return meetingMarker == marker
            }
        }
    }

    @MainActor
    static func updateAfterMerge(_ changes: [MeetingReminderChange], zoneName: String) {
        _ = enqueueMergeUpdate(changes, zoneName: zoneName)
    }

    @MainActor
    static func enqueueMergeUpdate(_ changes: [MeetingReminderChange], zoneName: String) -> Task<Void, Never>? {
        guard !Features.isRunningTests else { return nil }
        return enqueue { await applyWithRetries(changes, zoneName: zoneName, using: .system) }
    }

    /// Applies `changes` with the zone's earlier failures, and keeps what fails
    /// this time. Run it inside `enqueue`.
    @MainActor
    static func applyWithRetries(
        _ changes: [MeetingReminderChange],
        zoneName: String,
        using notifications: MeetingReminderNotifications,
        defaults: UserDefaults = .standard
    ) async {
        let retries = pendingUpdates.removeValue(forKey: zoneName) ?? []
        guard !changes.isEmpty || !retries.isEmpty else { return }
        let failed = await apply(
            changes, retrying: retries, zoneName: zoneName, using: notifications, defaults: defaults
        )
        if !failed.isEmpty { pendingUpdates[zoneName] = failed }
    }

    @MainActor
    @discardableResult
    static func apply(
        _ changes: [MeetingReminderChange],
        retrying retries: [MeetingReminderChange] = [],
        zoneName: String,
        using notifications: MeetingReminderNotifications,
        defaults: UserDefaults = .standard
    ) async -> [MeetingReminderChange] {
        let changedIDs = Set(changes.map(\.meetingID))
        var failed: [MeetingReminderChange] = []
        for change in changes + retries.filter({ !changedIDs.contains($0.meetingID) }) {
            switch change {
            case let .deleted(meetingID, markers):
                updateCompletionRecord(zoneName: zoneName, meetingID: meetingID, restoreOnReopen: false, defaults: defaults)
                await removeReminders(matching: markers, using: notifications)
            case let .completed(meetingID, markers):
                let pending = identifiers(await notifications.pendingIdentifiers(), matching: markers)
                if !pending.isEmpty {
                    updateCompletionRecord(zoneName: zoneName, meetingID: meetingID, restoreOnReopen: true, defaults: defaults)
                    notifications.removePending(pending)
                }
            case let .updated(schedule):
                let pending = identifiers(await notifications.pendingIdentifiers(), matching: schedule.cancellationMarkers)
                let restore = completionRecords(defaults: defaults)[zoneName]?.contains(schedule.meetingID) == true
                guard !pending.isEmpty || restore else { continue }
                // Keep old requests or the reopen record until the replacement is scheduled.
                var added: [String] = []
                if !schedule.identifiers.isEmpty {
                    guard await notifications.canSchedule(),
                          let replacement = await addReminders(
                              for: schedule, using: notifications, preserving: pending
                          ) else {
                        failed.append(change)
                        continue
                    }
                    added = replacement
                }
                let obsolete = pending.filter { !added.contains($0) }
                if !obsolete.isEmpty { notifications.removePending(obsolete) }
                if restore {
                    updateCompletionRecord(
                        zoneName: zoneName, meetingID: schedule.meetingID, restoreOnReopen: false, defaults: defaults
                    )
                }
            }
        }
        return failed
    }

    @MainActor
    static func removeClubReminders(zoneName: String, matching markers: [String]) {
        guard !Features.isRunningTests else { return }
        enqueue {
            pendingUpdates.removeValue(forKey: zoneName)
            var records = completionRecords(defaults: .standard)
            if records.removeValue(forKey: zoneName) != nil {
                saveCompletionRecords(records, defaults: .standard)
            }
            await removeReminders(matching: markers, using: .system)
        }
    }

    @MainActor
    static func resetReminders() {
        guard !Features.isRunningTests else { return }
        enqueue {
            // A previously queued completion may run after clearOwnedDefaults().
            UserDefaults.standard.removeObject(forKey: remotelyCompletedKey)
            pendingUpdates.removeAll()
            await removeReminders(matching: [identifierPrefix, legacyIdentifierPrefix], using: .system)
        }
    }

    /// Removes reminders and completion records of zones outside `localZones`.
    /// Legacy identifiers name no zone, so they are left alone.
    @MainActor
    static func removeOrphanedReminders(
        keepingZones localZones: Set<String>,
        using notifications: MeetingReminderNotifications,
        defaults: UserDefaults = .standard
    ) -> Task<Void, Never> {
        enqueue {
            func isOrphaned(_ identifier: String) -> Bool {
                guard let zoneName = scopedMeeting(of: identifier)?.zoneName else { return false }
                return !localZones.contains(zoneName)
            }
            let pending = await notifications.pendingIdentifiers().filter(isOrphaned)
            if !pending.isEmpty { notifications.removePending(pending) }
            let delivered = await notifications.deliveredIdentifiers().filter(isOrphaned)
            if !delivered.isEmpty { notifications.removeDelivered(delivered) }
            let records = completionRecords(defaults: defaults)
            let kept = records.filter { localZones.contains($0.key) }
            if kept.count != records.count { saveCompletionRecords(kept, defaults: defaults) }
        }
    }

    @MainActor
    static func removeReminders(matching markers: [String], using notifications: MeetingReminderNotifications) async {
        guard !markers.isEmpty else { return }
        let pending = identifiers(await notifications.pendingIdentifiers(), matching: markers)
        if !pending.isEmpty { notifications.removePending(pending) }
        let delivered = identifiers(await notifications.deliveredIdentifiers(), matching: markers)
        if !delivered.isEmpty { notifications.removeDelivered(delivered) }
    }

    @discardableResult
    private static func updateCompletionRecord(
        zoneName: String,
        meetingID: String,
        restoreOnReopen: Bool,
        defaults: UserDefaults = .standard
    ) -> Bool {
        var records = completionRecords(defaults: defaults)
        var meetings = Set(records[zoneName] ?? [])
        if restoreOnReopen {
            guard meetings.insert(meetingID).inserted else { return false }
        } else {
            guard meetings.remove(meetingID) != nil else { return false }
        }
        records[zoneName] = meetings.isEmpty ? nil : meetings.sorted()
        saveCompletionRecords(records, defaults: defaults)
        return true
    }

    static func completionRecords(defaults: UserDefaults) -> [String: [String]] {
        defaults.dictionary(forKey: remotelyCompletedKey) as? [String: [String]] ?? [:]
    }

    private static func saveCompletionRecords(_ records: [String: [String]], defaults: UserDefaults) {
        if records.isEmpty {
            defaults.removeObject(forKey: remotelyCompletedKey)
        } else {
            defaults.set(records, forKey: remotelyCompletedKey)
        }
    }

    private static func reminderBody(for details: MeetingReminderDetails) -> String {
        if let title = details.bookTitle {
            return "Your book club is meeting about \(title)."
        }
        return "Your book club meeting is coming up."
    }
}

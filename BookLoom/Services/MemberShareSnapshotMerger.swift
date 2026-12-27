import Foundation
import SwiftData

extension MemberShareSnapshotStore {
    /// Additive merge. Reconciles SwiftData rows with the union of all member
    /// snapshots. Local items authored by `localMemberID` are preserved as-is
    /// — they may carry unpublished updates that haven't reached CloudKit yet.
    /// Contributions from `preservingMemberIDs` are likewise retained when a
    /// bound member's remote record is temporarily absent from a complete query.
    /// `localSnapshot` is this device's current state. It is merged last but
    /// never counts as acknowledgement of a pending override or deletion.
    static func merge(
        snapshots incomingRemoteSnapshots: [MemberShareSnapshot],
        localSnapshot incomingLocalSnapshot: MemberShareSnapshot? = nil,
        into club: BookClub,
        context: ModelContext,
        localMemberID: String,
        now: Date = .now,
        reactivatedMemberIDs: Set<String> = [],
        retiredAdminMemberIDs: Set<String> = [],
        preservingMemberIDs: Set<String> = [],
        notify: ([BookLoomNotificationEvent]) -> Void = { events in
            Task { await BookLoomUserNotifications.schedule(events) }
        },
        updateMeetingReminders: @MainActor ([MeetingReminderChange], String) -> Void = MeetingReminderScheduler.updateAfterMerge
    ) throws {
        let remoteSnapshots = incomingRemoteSnapshots.map { $0.droppingObjectsWithBlankIDs() }
        let localSnapshot = incomingLocalSnapshot?.droppingObjectsWithBlankIDs()
        let allSnapshots = localSnapshot.map { remoteSnapshots + [$0] } ?? remoteSnapshots

        // 1. Apply club meta from the snapshot that carries it (the owner's).
        let previousOwnerVersion = club.ownerPublishedNameUpdatedAt
        let previousName = club.name
        let previousNameUpdatedAt = club.nameUpdatedAt
        let metaSnapshots = allSnapshots.filter { $0.clubMeta != nil }
        if let nameMeta = metaSnapshots
            .max(by: { lhs, rhs in
                let lhsNameVersion = lhs.clubMeta?.nameUpdatedAt ?? .distantPast
                let rhsNameVersion = rhs.clubMeta?.nameUpdatedAt ?? .distantPast
                if lhsNameVersion != rhsNameVersion {
                    return lhsNameVersion < rhsNameVersion
                }
                return clubMetaVersion(lhs) < clubMetaVersion(rhs)
            })?
            .clubMeta {
            let nextNameUpdatedAt = nameMeta.nameUpdatedAt ?? .distantPast
            let knownOwnerVersion = club.isOwner ? (previousOwnerVersion ?? club.nameUpdatedAt) : previousOwnerVersion
            let isStaleOwnerNameVersion = knownOwnerVersion.map { nextNameUpdatedAt < $0 } ?? false
            if !isStaleOwnerNameVersion {
                if previousOwnerVersion == nil,
                   !club.isOwner,
                   club.pendingNameProposalName == nil,
                   !localMemberID.isEmpty,
                   club.isAdmin(memberID: localMemberID),
                   previousNameUpdatedAt > nextNameUpdatedAt,
                   let trimmedPreviousName = previousName.trimmedOrNil,
                   trimmedPreviousName != nameMeta.name {
                    let matchesRemoteProposal = remoteSnapshots.contains { snapshot in
                        guard let proposal = snapshot.nameProposal,
                              snapshot.authorMemberID != localMemberID else { return false }
                        return proposal.name == trimmedPreviousName && proposal.updatedAt == previousNameUpdatedAt
                    }
                    if !matchesRemoteProposal {
                        club.pendingNameProposalName = trimmedPreviousName
                        club.pendingNameProposalUpdatedAt = previousNameUpdatedAt
                        club.pendingNameProposalBaseUpdatedAt = nil
                    }
                }
                if club.name != nameMeta.name { club.name = nameMeta.name }
                club.ownerPublishedNameUpdatedAt = nextNameUpdatedAt
                if club.nameUpdatedAt != nextNameUpdatedAt { club.nameUpdatedAt = nextNameUpdatedAt }
                if club.isOwner {
                    club.lastAdoptedNameProposalProposerID = nameMeta.adoptedNameProposal?.proposerMemberID
                    club.lastAdoptedNameProposalUpdatedAt = nameMeta.adoptedNameProposal?.updatedAt
                    club.lastAdoptedNameProposalBaseUpdatedAt = nameMeta.adoptedNameProposal?.baseNameUpdatedAt
                }
                if club.pendingNameProposalName != nil,
                   let proposalBase = club.pendingNameProposalBaseUpdatedAt,
                   proposalBase != nextNameUpdatedAt {
                    if let adopted = nameMeta.adoptedNameProposal {
                        if adopted.baseNameUpdatedAt == proposalBase,
                           let pendingUpdatedAt = club.pendingNameProposalUpdatedAt,
                           !localMemberID.isEmpty,
                           club.canonicalMemberKey(for: adopted.proposerMemberID) == club.canonicalMemberKey(for: localMemberID),
                           pendingUpdatedAt > adopted.updatedAt {
                            club.pendingNameProposalBaseUpdatedAt = nextNameUpdatedAt
                        } else {
                            club.clearPendingNameProposal()
                        }
                    } else if club.pendingNameProposalName == nameMeta.name {
                        club.clearPendingNameProposal()
                    } else {
                        // Older owner client published a new name version without an
                        // adoption receipt. Preserve the draft for explicit confirmation
                        // while clearing its base so it cannot auto-publish.
                        club.pendingNameProposalBaseUpdatedAt = nil
                    }
                }
            }
        }
        if let metaSnapshot = metaSnapshots
            .max(by: { clubMetaVersion($0) < clubMetaVersion($1) }),
           let meta = metaSnapshot.clubMeta {
            if club.createdAt != meta.createdAt { club.createdAt = meta.createdAt }
            if club.cloudZoneName.isEmpty {
                club.cloudZoneName = meta.cloudZoneName
            }
            let participants = max(1, meta.shareParticipantCount)
            if club.shareParticipantCount != participants { club.shareParticipantCount = participants }
            if let creator = meta.creatorMemberID?.trimmedOrNil, club.creatorMemberID != creator {
                club.creatorMemberID = creator
            }
            if let admins = meta.adminMemberIDs {
                let nextAdmins = Set(admins.filter { !$0.isEmpty })
                if club.adminMemberIDs != nextAdmins { club.adminMemberIDs = nextAdmins }
            }
            if let removed = meta.removedMemberIDs {
                let nextRemoved = Set(removed.filter { !$0.isEmpty })
                if club.removedMemberIDs != nextRemoved { club.removedMemberIDs = nextRemoved }
            }
            let nextMetaUpdatedAt = meta.metadataUpdatedAt ?? metaSnapshot.capturedAt
            if club.clubMetaUpdatedAt != nextMetaUpdatedAt { club.clubMetaUpdatedAt = nextMetaUpdatedAt }
            // Identity bindings are applied only by
            // `MemberSnapshotAuthorization`, after CloudKit provenance has
            // authenticated this metadata. Applying decoded values here would
            // also overwrite bindings the owner just enrolled during legacy
            // migration before they can be republished.
        }

        // Only owner-side authorization can supply these IDs, after proving
        // that an accepted CloudKit participant matches the removed identity.
        // Apply this after remote ClubMeta so a stale owner snapshot carrying
        // the old tombstones cannot immediately overwrite the reactivation.
        if club.isShareOwner, !reactivatedMemberIDs.isEmpty {
            var nextRemoved = club.removedMemberIDs
            nextRemoved.subtract(reactivatedMemberIDs)
            club.removedMemberIDs = nextRemoved
        }

        // Only owner-side authorization can prune admin designations for
        // participants who left the share. Apply this after remote ClubMeta so
        // the owner's previous snapshot cannot immediately restore the departed
        // admin before the pruned metadata is republished.
        if club.isShareOwner, !retiredAdminMemberIDs.isEmpty {
            var nextAdmins = club.adminMemberIDs
            nextAdmins.subtract(retiredAdminMemberIDs)
            club.adminMemberIDs = nextAdmins
        }

        // Removed members' snapshots must be filtered before selecting name
        // proposals or building canonical sets — otherwise a removed account's
        // sibling device could rename the club or step 5's delete pass would
        // re-import their rows on every merge.
        let memberKey: (String) -> String = { club.canonicalMemberKey(for: $0) }
        let localPersonKey = localMemberID.isEmpty ? nil : memberKey(localMemberID)
        let preservedPersonKeys = Set(preservingMemberIDs.filter { !$0.isEmpty }.map(memberKey))
        let removedAuthors = club.removedMemberIDs
        let removedPersonKeys = Set(removedAuthors.map(memberKey))
        let activeSnapshots = removedPersonKeys.isEmpty
            ? allSnapshots
            : allSnapshots.filter { !removedPersonKeys.contains(memberKey($0.authorMemberID)) }
        let activeRemoteSnapshots = removedPersonKeys.isEmpty
            ? remoteSnapshots
            : remoteSnapshots.filter { !removedPersonKeys.contains(memberKey($0.authorMemberID)) }

        // Versioned proposals carry the owner's `ClubMeta.nameUpdatedAt` they
        // were based on (`baseNameUpdatedAt`). Accept them only when that base
        // matches the owner-published name version, preferring non-future
        // timestamps over future-skewed clocks, then choosing stably by
        // `updatedAt` and `proposerMemberID`. Older app versions omit
        // `baseNameUpdatedAt` and keep the date-based rule, ignoring
        // future-dated proposals so they can neither win nor mask a valid
        // proposal.
        let currentNameVersion = club.ownerPublishedNameUpdatedAt ?? club.nameUpdatedAt
        var candidateProposals: [MemberShareSnapshot.NameProposal] = activeSnapshots.compactMap { snapshot in
            guard let proposal = snapshot.nameProposal,
                  memberKey(snapshot.authorMemberID) == memberKey(proposal.proposerMemberID) else {
                return nil
            }
            return proposal
        }
        if !club.isOwner,
           !localMemberID.isEmpty,
           let pendingName = club.pendingNameProposalName?.trimmedOrNil,
           let pendingUpdatedAt = club.pendingNameProposalUpdatedAt,
           let pendingBase = club.pendingNameProposalBaseUpdatedAt {
            candidateProposals.append(
                MemberShareSnapshot.NameProposal(
                    name: pendingName,
                    updatedAt: pendingUpdatedAt,
                    proposerMemberID: localMemberID,
                    baseNameUpdatedAt: pendingBase
                )
            )
        }
        let eligibleProposals = candidateProposals.filter {
            !removedPersonKeys.contains(memberKey($0.proposerMemberID))
                && club.isAdmin(memberID: $0.proposerMemberID)
                && !$0.name.isEmpty
        }
        let bestVersionedProposal = eligibleProposals
            .filter { $0.baseNameUpdatedAt == currentNameVersion }
            .max { isEarlierNameProposal($0, $1, now: now) }
        let bestLegacyProposal = bestVersionedProposal == nil
            ? eligibleProposals
                .filter { $0.baseNameUpdatedAt == nil && $0.updatedAt <= now && $0.updatedAt > currentNameVersion }
                .max { isEarlierNameProposal($0, $1, now: now) }
            : nil

        if let proposal = bestVersionedProposal {
            club.name = proposal.name
            if club.isOwner {
                club.lastAdoptedNameProposalProposerID = proposal.proposerMemberID
                club.lastAdoptedNameProposalUpdatedAt = proposal.updatedAt
                club.lastAdoptedNameProposalBaseUpdatedAt = proposal.baseNameUpdatedAt
                club.advanceNameUpdatedAt(now: now)
                club.advanceClubMetaUpdatedAt(now: now)
            }
        } else if let proposal = bestLegacyProposal {
            club.name = proposal.name
            club.nameUpdatedAt = proposal.updatedAt
            if club.isOwner {
                club.lastAdoptedNameProposalProposerID = proposal.proposerMemberID
                club.lastAdoptedNameProposalUpdatedAt = proposal.updatedAt
                club.lastAdoptedNameProposalBaseUpdatedAt = nil
                club.ownerPublishedNameUpdatedAt = proposal.updatedAt
                club.advanceClubMetaUpdatedAt(now: now)
            }
        }
        club.shareIsActive = true
        let isPreservedAuthor: (String) -> Bool = { recordedMemberID in
            guard !recordedMemberID.isEmpty else { return false }
            if isAuthor(localMemberID, of: recordedMemberID) { return true }
            let key = memberKey(recordedMemberID)
            guard !removedPersonKeys.contains(key) else { return false }
            return key == localPersonKey || preservedPersonKeys.contains(key)
        }

        // 2. Index existing local rows by stable ID for upsert.
        //
        // Predicate-scope each fetch to this club so SQLite filters server-side
        // instead of loading every row and filtering in memory (these run on
        // every CloudKit sync tick). The fetches use `try` rather than `try?`:
        // a failing/migrating store must propagate out of the throwing `merge()`
        // — swallowing it would hand the delete passes below (steps 5/6/7/8) an
        // empty "existing" index against a full canonical set, mass-deleting
        // remote-authored rows on a transient read failure.
        let clubID = club.persistentModelID
        let submissionPredicate = #Predicate<BookSubmission> { $0.bookClub?.persistentModelID == clubID }
        let localSubmissions = try context.fetch(FetchDescriptor<BookSubmission>(predicate: submissionPredicate))
        var submissionsByID: [String: BookSubmission] = [:]
        for sub in localSubmissions where !sub.selectionID.isEmpty {
            submissionsByID[sub.selectionID] = sub
        }
        // SwiftData objects are mutated in place below. Capture values, not references.
        let previousSubmissionIDs = Set(submissionsByID.keys)
        let previousCurrentID = localSubmissions.filter { $0.status == .current }
            .max { ($0.pickedAt ?? $0.submittedAt) < ($1.pickedAt ?? $1.submittedAt) }?.selectionID
        let promptPredicate = #Predicate<DiscussionPrompt> { $0.submission?.bookClub?.persistentModelID == clubID }
        let localPrompts = try context.fetch(FetchDescriptor<DiscussionPrompt>(predicate: promptPredicate))
        var promptsByID: [String: DiscussionPrompt] = [:]
        for prompt in localPrompts where !prompt.promptID.isEmpty {
            promptsByID[prompt.promptID] = prompt
        }
        let preMergePromptIDs = Set(promptsByID.keys)
        let pollPredicate = #Predicate<SelectionPoll> { $0.bookClub?.persistentModelID == clubID }
        let localPolls = try context.fetch(FetchDescriptor<SelectionPoll>(predicate: pollPredicate))
        var pollsByID: [String: SelectionPoll] = [:]
        for poll in localPolls where !poll.pollID.isEmpty {
            pollsByID[poll.pollID] = poll
        }
        let preMergePollIDs = Set(pollsByID.keys)
        let meetingPredicate = #Predicate<ClubMeeting> { $0.bookClub?.persistentModelID == clubID }
        let localMeetings = try context.fetch(FetchDescriptor<ClubMeeting>(predicate: meetingPredicate))
        var meetingsByID: [String: ClubMeeting] = [:]
        for meeting in localMeetings where !meeting.meetingID.isEmpty {
            meetingsByID[meeting.meetingID] = meeting
        }
        let preMergeMeetingIDs = Set(meetingsByID.keys)
        // Capture the old values before submission updates can change a meeting's book title.
        let previousReminderDetails = meetingsByID.mapValues(MeetingReminderScheduler.reminderDetails)

        // 3. Compute canonical sets from snapshots.
        let maxOverrideRevisionDate = now.addingTimeInterval(300)
        var canonicalSubmissions: [String: MemberShareSnapshot.SubmissionPayload] = [:]
        var latestStatusOverridesByID: [String: MemberShareSnapshot.StatusOverride] = [:]
        var latestDetailsOverridesByID: [String: MemberShareSnapshot.SubmissionDetailsOverride] = [:]
        var deletionsByID: [String: [MemberShareSnapshot.SubmissionDeletion]] = [:]
        var canonicalPrompts: [String: MemberShareSnapshot.PromptPayload] = [:]
        var canonicalPolls: [String: MemberShareSnapshot.PollPayload] = [:]
        var pollOverridesByID: [String: [MemberShareSnapshot.PollOverride]] = [:]
        var canonicalMeetings: [String: MemberShareSnapshot.MeetingPayload] = [:]
        var meetingOverridesByID: [String: [MemberShareSnapshot.MeetingOverride]] = [:]
        var meetingsBySubmissionID: [String: String] = [:]
        var ratingsByKey: [String: MemberShareSnapshot.RatingPayload] = [:] // "<submissionID>|<person>"
        var notesByKey: [String: MemberShareSnapshot.NotePayload] = [:] // "<submissionID>|<memberID>|<createdAt>"
        var votesByKey: [String: MemberShareSnapshot.VotePayload] = [:] // "<pollID>|<person>"
        var rsvpsByKey: [String: MemberShareSnapshot.RSVPPayload] = [:] // "<meetingID>|<person>"

        for snap in activeSnapshots {
            for sub in snap.submissions {
                canonicalSubmissions[sub.selectionID] = sub
            }
            for override in snap.statusOverrides where override.occurredAt <= maxOverrideRevisionDate {
                let selectionID = override.submissionSelectionID
                if let existing = latestStatusOverridesByID[selectionID],
                   !statusOverridePrecedes(existing, override) { continue }
                latestStatusOverridesByID[selectionID] = override
            }
            for override in snap.detailsOverrides ?? [] where override.updatedAt <= maxOverrideRevisionDate {
                let selectionID = override.submissionSelectionID
                if let existing = latestDetailsOverridesByID[selectionID],
                   !detailsOverridePrecedes(existing, override) { continue }
                latestDetailsOverridesByID[selectionID] = override
            }
            for deletion in snap.deletedSubmissions ?? [] {
                deletionsByID[deletion.submissionSelectionID, default: []].append(deletion)
            }
            for prompt in snap.prompts {
                canonicalPrompts[prompt.promptID] = prompt
            }
            for poll in snap.polls {
                canonicalPolls[poll.pollID] = poll
            }
            for override in snap.pollOverrides ?? [] {
                pollOverridesByID[override.pollID, default: []].append(override)
            }
            for meeting in snap.meetings {
                canonicalMeetings[meeting.meetingID] = meeting
                if let submissionID = meeting.submissionSelectionID {
                    meetingsBySubmissionID[meeting.meetingID] = submissionID
                }
            }
            for override in snap.meetingOverrides ?? [] {
                meetingOverridesByID[override.meetingID, default: []].append(override)
            }
            for rating in snap.ratings where Rating.validStars.contains(rating.stars) {
                let key = "\(rating.submissionSelectionID)|\(memberKey(rating.memberID))"
                if let existing = ratingsByKey[key], existing.createdAt >= rating.createdAt { continue }
                ratingsByKey[key] = rating
            }
            for note in snap.notes {
                let key = "\(note.submissionSelectionID)|\(memberKey(note.memberID))|\(note.createdAt.timeIntervalSince1970)"
                notesByKey[key] = note
            }
            for vote in snap.votes {
                let key = "\(vote.pollID)|\(memberKey(vote.memberID))"
                if let existing = votesByKey[key], existing.updatedAt >= vote.updatedAt { continue }
                votesByKey[key] = vote
            }
            for rsvp in snap.rsvps {
                let key = "\(rsvp.meetingID)|\(memberKey(rsvp.memberID))"
                if let existing = rsvpsByKey[key], existing.updatedAt >= rsvp.updatedAt { continue }
                rsvpsByKey[key] = rsvp
            }
        }

        let previousCaptureAt = club.lastSharedSnapshotAt
        let previousValidCaptureAt = previousCaptureAt.flatMap { $0 <= now ? $0 : nil }
        var newRatings: [MemberShareSnapshot.RatingPayload] = []
        var newNotes: [MemberShareSnapshot.NotePayload] = []
        if previousCaptureAt != nil {
            // Existing rows suppress repeat alerts while recovering from a
            // previously persisted future capture that cannot serve as a cutoff.
            var previousRatingDatesByKey: [String: Date] = [:]
            var previousNoteKeys = Set<String>()
            for submission in localSubmissions {
                for rating in submission.ratings ?? [] {
                    let key = "\(submission.selectionID)|\(memberKey(rating.memberID))"
                    previousRatingDatesByKey[key] = max(previousRatingDatesByKey[key] ?? .distantPast, rating.createdAt)
                }
                for note in submission.notes ?? [] {
                    let key = "\(submission.selectionID)|\(memberKey(note.memberID))|\(note.createdAt.timeIntervalSince1970)"
                    previousNoteKeys.insert(key)
                }
            }
            newRatings = ratingsByKey.compactMap { key, rating in
                if let previousDate = previousRatingDatesByKey[key], previousDate >= rating.createdAt { return nil }
                return rating
            }
            newNotes = notesByKey.compactMap { key, note in previousNoteKeys.contains(key) ? nil : note }
        }

        let deletedSubmissionIDs = Set(deletionsByID.keys)
        var deletedCoverURLs: [String] = []
        for selectionID in deletedSubmissionIDs {
            if let sub = submissionsByID.removeValue(forKey: selectionID) {
                deletedCoverURLs.append(sub.coverURL)
                context.delete(sub)
            }
        }

        // 4. Upsert submissions.
        for (selectionID, payload) in canonicalSubmissions {
            if deletedSubmissionIDs.contains(selectionID) { continue }
            let submission: BookSubmission
            if let existing = submissionsByID[selectionID] {
                submission = existing
            } else {
                submission = BookSubmission()
                context.insert(submission)
                club.addSubmission(submission)
                submissionsByID[selectionID] = submission
            }
            submission.selectionID = payload.selectionID
            submission.title = payload.title
            submission.author = payload.author
            submission.isbn = payload.isbn
            submission.submittedBy = payload.submittedBy
            submission.submittedByMemberID = payload.submittedByMemberID
            submission.submittedAt = payload.submittedAt
            submission.bookDescription = payload.bookDescription
            submission.publishedYear = payload.publishedYear
            submission.coverURL = payload.coverURL
            submission.externalProvider = payload.externalProvider
            submission.externalID = payload.externalID
            submission.coverData = nil

            if let latestDetails = latestDetailsOverridesByID[selectionID] {
                submission.title = latestDetails.title
                submission.author = latestDetails.author
                submission.isbn = latestDetails.isbn
                submission.bookDescription = latestDetails.bookDescription
                submission.publishedYear = latestDetails.publishedYear
                submission.coverURL = latestDetails.coverURL
                submission.externalProvider = latestDetails.externalProvider
                submission.externalID = latestDetails.externalID
                submission.coverData = nil
            }

            if let latest = latestStatusOverridesByID[selectionID] {
                submission.statusRaw = latest.statusRaw
                submission.pickedAt = latest.pickedAt
                submission.completedAt = latest.completedAt
            } else {
                submission.statusRaw = payload.initialStatusRaw
                submission.pickedAt = payload.initialPickedAt
                submission.completedAt = payload.initialCompletedAt
            }
            if submission.bookClub?.persistentModelID != clubID {
                club.addSubmission(submission)
            }
        }

        // 5. Delete local submissions not in canonical, except those authored
        //    locally (might be unpublished new additions).
        for (selectionID, sub) in submissionsByID where canonicalSubmissions[selectionID] == nil {
            if isPreservedAuthor(sub.submittedByMemberID) { continue }
            deletedCoverURLs.append(sub.coverURL)
            context.delete(sub)
        }

        // 6. Upsert prompts.
        for (promptID, payload) in canonicalPrompts {
            guard let parent = submissionsByID[payload.submissionSelectionID] else { continue }
            let prompt: DiscussionPrompt
            if let existing = promptsByID[promptID] {
                prompt = existing
            } else {
                prompt = DiscussionPrompt()
                context.insert(prompt)
                promptsByID[promptID] = prompt
            }
            prompt.promptID = payload.promptID
            prompt.question = payload.question
            prompt.orderIndex = payload.orderIndex
            prompt.sourceRaw = payload.sourceRaw
            prompt.createdAt = payload.createdAt
            prompt.isArchived = payload.isArchived
            prompt.createdByMemberID = payload.createdByMemberID
            prompt.submission = parent
        }
        for (promptID, prompt) in promptsByID where canonicalPrompts[promptID] == nil {
            if isPreservedAuthor(prompt.createdByMemberID) { continue }
            // Starter prompts (empty createdByMemberID) are auto-generated locally
            // and not synced — leave them in place.
            if prompt.createdByMemberID.isEmpty { continue }
            context.delete(prompt)
        }

        // 7. Upsert polls.
        for (pollID, payload) in canonicalPolls {
            let poll: SelectionPoll
            let isNewPoll: Bool
            if let existing = pollsByID[pollID] {
                poll = existing
                isNewPoll = false
            } else {
                poll = SelectionPoll()
                context.insert(poll)
                club.addSelectionPoll(poll)
                pollsByID[pollID] = poll
                isNewPoll = true
            }
            let existingRevision = isNewPoll ? nil : poll.statusUpdatedAt.flatMap { at -> OverrideRevision? in
                guard at <= maxOverrideRevisionDate else { return nil }
                return OverrideRevision(
                    updatedAt: at,
                    actorMemberID: poll.statusUpdatedByMemberID ?? poll.createdByMemberID
                )
            }
            let payloadHasFutureRevision = (payload.statusUpdatedAt ?? .distantPast) > maxOverrideRevisionDate
            let payloadStateIsValid = BookClub.isValidPollState(
                statusRaw: payload.statusRaw,
                winnerSubmissionID: payload.winnerSubmissionID,
                candidateIDsRaw: payload.candidateIDsRaw
            )
            // Preserve original revision ordering for canonical echoes backed
            // by authenticated remote override evidence; otherwise attribute to
            // the canonical creator.
            let payloadRevision = BookClub.canonicalPollRevision(
                for: payload,
                remoteOverrides: pollOverridesByID[pollID] ?? [],
                maxRevisionDate: maxOverrideRevisionDate
            )
            poll.pollID = payload.pollID
            poll.createdByMemberID = payload.createdByMemberID
            poll.title = payload.title
            poll.createdAt = payload.createdAt
            poll.closesAt = payload.closesAt
            poll.isAnonymousResults = payload.isAnonymousResults
            // Preserve accepted versioned state over unversioned legacy payloads
            // or rejected future-dated/invalid canonical states. When retaining
            // a newer closed state, only update candidateIDsRaw if the incoming
            // candidate list still contains the retained winner.
            let shouldApplyCanonicalPoll: Bool = {
                guard !payloadHasFutureRevision && payloadStateIsValid else { return false }
                guard let existingRevision else { return true }
                guard let payloadRevision else { return false }
                if payloadRevision != existingRevision {
                    return payloadRevision > existingRevision
                }
                return BookClub.pollValueKey(statusRaw: payload.statusRaw, winnerSubmissionID: payload.winnerSubmissionID)
                    >= BookClub.pollValueKey(statusRaw: poll.statusRaw, winnerSubmissionID: poll.winnerSubmissionID)
            }()
            if shouldApplyCanonicalPoll {
                poll.candidateIDsRaw = payload.candidateIDsRaw
                poll.statusRaw = payload.statusRaw
                poll.winnerSubmissionID = payload.winnerSubmissionID
                poll.statusUpdatedAt = payloadRevision?.updatedAt
                poll.statusUpdatedByMemberID = payloadRevision?.actorMemberID
            } else if isNewPoll {
                poll.candidateIDsRaw = payload.candidateIDsRaw
                poll.statusRaw = SelectionPollStatus.open.rawValue
                poll.winnerSubmissionID = ""
                poll.statusUpdatedAt = nil
                poll.statusUpdatedByMemberID = nil
            } else if BookClub.isValidPollState(
                statusRaw: poll.statusRaw,
                winnerSubmissionID: poll.winnerSubmissionID,
                candidateIDsRaw: payload.candidateIDsRaw
            ) {
                poll.candidateIDsRaw = payload.candidateIDsRaw
            }
            if poll.bookClub?.persistentModelID != clubID {
                club.addSelectionPoll(poll)
            }
        }
        for (pollID, poll) in pollsByID where canonicalPolls[pollID] == nil {
            if isPreservedAuthor(poll.createdByMemberID) { continue }
            pollsByID.removeValue(forKey: pollID)
            context.delete(poll)
        }
        var validRemotePollOverridesByID: [String: [MemberShareSnapshot.PollOverride]] = [:]
        for (pollID, overrides) in pollOverridesByID {
            guard let poll = pollsByID[pollID] else { continue }
            let valid = overrides.filter {
                $0.updatedAt <= maxOverrideRevisionDate && isValidPollOverride($0, for: poll)
            }
            if !valid.isEmpty {
                validRemotePollOverridesByID[pollID] = valid
            }
        }
        var effectivePollOverridesByID = validRemotePollOverridesByID
        for entry in club.pollOverrideLog where isAuthor(localMemberID, of: entry.actorMemberID) {
            guard let poll = pollsByID[entry.pollID] else { continue }
            let override = MemberShareSnapshot.PollOverride(
                pollID: entry.pollID,
                statusRaw: entry.statusRaw,
                winnerSubmissionID: entry.winnerSubmissionID,
                updatedAt: entry.updatedAt,
                actorMemberID: entry.actorMemberID
            )
            if override.updatedAt <= maxOverrideRevisionDate && isValidPollOverride(override, for: poll) {
                effectivePollOverridesByID[entry.pollID, default: []].append(override)
            }
        }
        for (pollID, poll) in pollsByID {
            let canonicalRevision = poll.statusUpdatedAt.flatMap { at -> OverrideRevision? in
                guard at <= maxOverrideRevisionDate else { return nil }
                return OverrideRevision(
                    updatedAt: at,
                    actorMemberID: poll.statusUpdatedByMemberID ?? poll.createdByMemberID
                )
            }
            if let latestOverride = effectivePollOverridesByID[pollID]?.max(by: { lhs, rhs in
                let lhsRev = OverrideRevision(updatedAt: lhs.updatedAt, actorMemberID: lhs.actorMemberID)
                let rhsRev = OverrideRevision(updatedAt: rhs.updatedAt, actorMemberID: rhs.actorMemberID)
                if lhsRev != rhsRev { return lhsRev < rhsRev }
                return "\(lhs.statusRaw)|\(lhs.winnerSubmissionID)" < "\(rhs.statusRaw)|\(rhs.winnerSubmissionID)"
            }) {
                let overrideRevision = OverrideRevision(
                    updatedAt: latestOverride.updatedAt,
                    actorMemberID: latestOverride.actorMemberID
                )
                let shouldApply: Bool = {
                    guard let canonicalRevision else { return true }
                    if overrideRevision != canonicalRevision {
                        return overrideRevision > canonicalRevision
                    }
                    return "\(latestOverride.statusRaw)|\(latestOverride.winnerSubmissionID)"
                        > "\(poll.statusRaw)|\(poll.winnerSubmissionID)"
                }()
                if shouldApply {
                    poll.statusRaw = latestOverride.statusRaw
                    poll.winnerSubmissionID = latestOverride.winnerSubmissionID
                    poll.statusUpdatedAt = latestOverride.updatedAt
                    poll.statusUpdatedByMemberID = latestOverride.actorMemberID
                }
            }
        }

        // 8. Upsert meetings and capture cancellation markers before deleting rows.
        var reminderChanges: [MeetingReminderChange] = []
        var effectiveMeetingOverridesByID = meetingOverridesByID
        for entry in club.meetingOverrideLog where isAuthor(localMemberID, of: entry.actorMemberID) {
            effectiveMeetingOverridesByID[entry.meetingID, default: []].append(
                MemberShareSnapshot.MeetingOverride(
                    meetingID: entry.meetingID,
                    title: entry.title,
                    scheduledAt: entry.scheduledAt,
                    hostName: entry.hostName,
                    location: entry.location,
                    meetingURL: entry.meetingURL,
                    reminderOffsetsRaw: entry.reminderOffsetsRaw,
                    agenda: entry.agenda,
                    completedAt: entry.completedAt,
                    updatedAt: entry.updatedAt,
                    actorMemberID: entry.actorMemberID,
                    detailsUpdatedAt: entry.detailsUpdatedAt,
                    completionUpdatedAt: entry.completionUpdatedAt
                )
            )
        }
        for (meetingID, payload) in canonicalMeetings {
            let payloadHasFutureDetails = (payload.detailsUpdatedAt ?? .distantPast) > maxOverrideRevisionDate
            let hasValidDetailsOverride = (effectiveMeetingOverridesByID[meetingID] ?? []).contains {
                guard let at = $0.effectiveDetailsUpdatedAt else { return false }
                return at <= maxOverrideRevisionDate
            }
            if meetingsByID[meetingID] == nil && payloadHasFutureDetails && !hasValidDetailsOverride {
                // Defer materializing a new meeting whose canonical details
                // revision exceeds the allowed clock skew until valid details
                // are available.
                continue
            }
            let meeting: ClubMeeting
            let isNewMeeting: Bool
            if let existing = meetingsByID[meetingID] {
                meeting = existing
                isNewMeeting = false
            } else {
                meeting = ClubMeeting()
                context.insert(meeting)
                club.addMeeting(meeting)
                meetingsByID[meetingID] = meeting
                isNewMeeting = true
            }
            let existingDetailsRevision = isNewMeeting ? nil : meeting.detailsUpdatedAt.flatMap { at -> OverrideRevision? in
                guard at <= maxOverrideRevisionDate else { return nil }
                return OverrideRevision(
                    updatedAt: at,
                    actorMemberID: meeting.detailsUpdatedByMemberID ?? meeting.hostMemberID
                )
            }
            let remoteMeetingOverrides = meetingOverridesByID[meetingID] ?? []
            let payloadDetailsRevision = BookClub.canonicalMeetingDetailsRevision(
                for: payload,
                remoteOverrides: remoteMeetingOverrides,
                maxRevisionDate: maxOverrideRevisionDate
            )
            let existingCompletionRevision = isNewMeeting ? nil : meeting.completionUpdatedAt.flatMap { at -> OverrideRevision? in
                guard at <= maxOverrideRevisionDate else { return nil }
                return OverrideRevision(
                    updatedAt: at,
                    actorMemberID: meeting.completionUpdatedByMemberID ?? meeting.hostMemberID
                )
            }
            let payloadHasFutureCompletion = (payload.completionUpdatedAt ?? .distantPast) > maxOverrideRevisionDate
            let payloadCompletionRevision = BookClub.canonicalMeetingCompletionRevision(
                for: payload,
                remoteOverrides: remoteMeetingOverrides,
                maxRevisionDate: maxOverrideRevisionDate
            )
            meeting.meetingID = payload.meetingID
            meeting.hostMemberID = payload.hostMemberID
            meeting.createdAt = payload.createdAt
            let reminderOffsetsRaw = ClubMeeting.sanitizedReminderOffsetsRaw(payload.reminderOffsetsRaw)
            let shouldApplyCanonicalDetails: Bool = {
                guard !payloadHasFutureDetails else { return false }
                guard let existingDetailsRevision else { return true }
                guard let payloadDetailsRevision else { return false }
                if payloadDetailsRevision != existingDetailsRevision {
                    return payloadDetailsRevision > existingDetailsRevision
                }
                let payloadKey = BookClub.MeetingDetailsSortKey(
                    title: payload.title,
                    scheduledAt: payload.scheduledAt.timeIntervalSinceReferenceDate,
                    hostName: payload.hostName,
                    location: payload.location,
                    meetingURL: ClubMeeting.sanitizedMeetingURLString(payload.meetingURL),
                    reminderOffsetsRaw: reminderOffsetsRaw,
                    agenda: payload.agenda
                )
                return payloadKey >= Self.meetingDetailsTieBreaker(meeting)
            }()
            if shouldApplyCanonicalDetails {
                meeting.title = payload.title
                meeting.scheduledAt = payload.scheduledAt
                meeting.hostName = payload.hostName
                meeting.location = payload.location
                meeting.meetingURL = ClubMeeting.sanitizedMeetingURLString(payload.meetingURL)
                meeting.reminderOffsetsRaw = reminderOffsetsRaw
                meeting.agenda = payload.agenda
                meeting.detailsUpdatedAt = payloadDetailsRevision?.updatedAt
                meeting.detailsUpdatedByMemberID = payloadDetailsRevision?.actorMemberID
            } else if isNewMeeting {
                meeting.detailsUpdatedAt = nil
                meeting.detailsUpdatedByMemberID = nil
            }
            let shouldApplyCanonicalCompletion: Bool = {
                guard !payloadHasFutureCompletion else { return false }
                guard let existingCompletionRevision else { return true }
                guard let payloadCompletionRevision else { return false }
                if payloadCompletionRevision != existingCompletionRevision {
                    return payloadCompletionRevision > existingCompletionRevision
                }
                return (payload.completedAt?.timeIntervalSinceReferenceDate ?? -Double.infinity)
                    >= (meeting.completedAt?.timeIntervalSinceReferenceDate ?? -Double.infinity)
            }()
            if shouldApplyCanonicalCompletion {
                meeting.completedAt = payload.completedAt
                meeting.completionUpdatedAt = payloadCompletionRevision?.updatedAt
                meeting.completionUpdatedByMemberID = payloadCompletionRevision?.actorMemberID
            } else if isNewMeeting {
                meeting.completedAt = nil
                meeting.completionUpdatedAt = nil
                meeting.completionUpdatedByMemberID = nil
            }
            meeting.bookSubmission = payload.submissionSelectionID.flatMap { submissionsByID[$0] }
            if meeting.bookClub?.persistentModelID != clubID {
                club.addMeeting(meeting)
            }
        }
        for (meetingID, meeting) in meetingsByID where canonicalMeetings[meetingID] == nil {
            if isPreservedAuthor(meeting.hostMemberID) { continue }
            reminderChanges.append(.deleted(
                meetingID: meetingID,
                markers: MeetingReminderScheduler.cancellationMarkers(for: [meeting], discardingAmbiguousLegacy: true)
            ))
            meetingsByID.removeValue(forKey: meetingID)
            context.delete(meeting)
        }
        for (meetingID, meeting) in meetingsByID {
            let overrides = effectiveMeetingOverridesByID[meetingID] ?? []

            let canonicalDetailsRevision = meeting.detailsUpdatedAt.flatMap { at -> OverrideRevision? in
                guard at <= maxOverrideRevisionDate else { return nil }
                return OverrideRevision(
                    updatedAt: at,
                    actorMemberID: meeting.detailsUpdatedByMemberID ?? meeting.hostMemberID
                )
            }
            if let latestDetails = overrides
                .compactMap({ override -> (MemberShareSnapshot.MeetingOverride, OverrideRevision)? in
                    guard let at = override.effectiveDetailsUpdatedAt, at <= maxOverrideRevisionDate else { return nil }
                    return (override, OverrideRevision(updatedAt: at, actorMemberID: override.actorMemberID))
                })
                .max(by: { lhs, rhs in
                    if lhs.1 != rhs.1 { return lhs.1 < rhs.1 }
                    return Self.meetingDetailsTieBreaker(lhs.0) < Self.meetingDetailsTieBreaker(rhs.0)
                }) {
                let shouldApplyDetails: Bool = {
                    guard let canonicalDetailsRevision else { return true }
                    if latestDetails.1 != canonicalDetailsRevision {
                        return latestDetails.1 > canonicalDetailsRevision
                    }
                    return Self.meetingDetailsTieBreaker(latestDetails.0) > Self.meetingDetailsTieBreaker(meeting)
                }()
                if shouldApplyDetails {
                    let override = latestDetails.0
                    meeting.title = override.title
                    meeting.scheduledAt = override.scheduledAt
                    meeting.hostName = override.hostName
                    meeting.location = override.location
                    meeting.meetingURL = ClubMeeting.sanitizedMeetingURLString(override.meetingURL)
                    meeting.reminderOffsetsRaw = ClubMeeting.sanitizedReminderOffsetsRaw(override.reminderOffsetsRaw)
                    meeting.agenda = override.agenda
                    meeting.detailsUpdatedAt = latestDetails.1.updatedAt
                    meeting.detailsUpdatedByMemberID = latestDetails.1.actorMemberID
                }
            }

            let canonicalCompletionRevision = meeting.completionUpdatedAt.flatMap { at -> OverrideRevision? in
                guard at <= maxOverrideRevisionDate else { return nil }
                return OverrideRevision(
                    updatedAt: at,
                    actorMemberID: meeting.completionUpdatedByMemberID ?? meeting.hostMemberID
                )
            }
            if let latestCompletion = overrides
                .compactMap({ override -> (MemberShareSnapshot.MeetingOverride, OverrideRevision)? in
                    guard let at = override.effectiveCompletionUpdatedAt, at <= maxOverrideRevisionDate else { return nil }
                    return (override, OverrideRevision(updatedAt: at, actorMemberID: override.actorMemberID))
                })
                .max(by: { lhs, rhs in
                    if lhs.1 != rhs.1 { return lhs.1 < rhs.1 }
                    return (lhs.0.completedAt?.timeIntervalSinceReferenceDate ?? -Double.infinity)
                        < (rhs.0.completedAt?.timeIntervalSinceReferenceDate ?? -Double.infinity)
                }) {
                let shouldApplyCompletion: Bool = {
                    guard let canonicalCompletionRevision else { return true }
                    if latestCompletion.1 != canonicalCompletionRevision {
                        return latestCompletion.1 > canonicalCompletionRevision
                    }
                    return (latestCompletion.0.completedAt?.timeIntervalSinceReferenceDate ?? -Double.infinity)
                        > (meeting.completedAt?.timeIntervalSinceReferenceDate ?? -Double.infinity)
                }()
                if shouldApplyCompletion {
                    meeting.completedAt = latestCompletion.0.completedAt
                    meeting.completionUpdatedAt = latestCompletion.1.updatedAt
                    meeting.completionUpdatedByMemberID = latestCompletion.1.actorMemberID
                }
            }
            meeting.meetingURL = ClubMeeting.sanitizedMeetingURLString(meeting.meetingURL)
        }
        // 9. Reconcile per-submission ratings/notes (own ratings/notes are
        //    preserved verbatim; remote authors' are upserted/pruned to match
        //    canonical).
        applyRatings(
            canonical: ratingsByKey,
            submissionsByID: submissionsByID,
            localMemberID: localMemberID,
            isPreservedAuthor: isPreservedAuthor,
            memberKey: memberKey,
            context: context
        )
        applyNotes(
            canonical: notesByKey,
            submissionsByID: submissionsByID,
            localMemberID: localMemberID,
            isPreservedAuthor: isPreservedAuthor,
            memberKey: memberKey,
            context: context
        )

        // 10. Reconcile votes per poll (one canonical vote per (poll, member)).
        applyVotes(
            canonical: votesByKey,
            pollsByID: pollsByID,
            localMemberID: localMemberID,
            isPreservedAuthor: isPreservedAuthor,
            memberKey: memberKey,
            context: context
        )

        // 11. Reconcile RSVPs per meeting (one canonical RSVP per (meeting, member)).
        applyRSVPs(
            canonical: rsvpsByKey,
            meetingsByID: meetingsByID,
            localMemberID: localMemberID,
            isPreservedAuthor: isPreservedAuthor,
            memberKey: memberKey,
            context: context
        )

        // 12. Notification events (only after we have a baseline snapshot —
        //     never on first import or we'd flood the user).
        var notificationEvents: [BookLoomNotificationEvent]
        if previousCaptureAt != nil {
            notificationEvents = BookLoomNotificationEvent.events(
                clubName: club.name,
                previousSubmissionIDs: previousSubmissionIDs,
                previousCurrentID: previousCurrentID,
                previousPromptIDs: preMergePromptIDs,
                previousPollIDs: preMergePollIDs,
                previousMeetingIDs: preMergeMeetingIDs,
                canonicalSubmissions: Array(canonicalSubmissions.values),
                canonicalStatusOverrides: Array(latestStatusOverridesByID.values),
                canonicalRatings: newRatings,
                canonicalNotes: newNotes,
                canonicalPrompts: Array(canonicalPrompts.values),
                canonicalPolls: Array(canonicalPolls.values),
                canonicalMeetings: Array(canonicalMeetings.values),
                localMemberID: localMemberID,
                localMemberIDs: club.relatedMemberIDs(to: localMemberID),
                sinceCapturedAt: previousValidCaptureAt
            )
        } else {
            notificationEvents = []
        }

        // Only authenticated owner snapshots can carry ClubMeta. Reconcile
        // editions across owner devices independently of membership clocks.
        let previousWrap = club.publishedWrap
        if let edition = activeSnapshots.compactMap({ $0.clubMeta?.publishedWrapData.flatMap(PublishedWrap.decode) })
            .max(by: { $0.publishedAt < $1.publishedAt }),
           edition.publishedAt > (previousWrap?.publishedAt ?? .distantPast) {
            club.publishedWrapData = try JSONEncoder().encode(edition)
            if !club.isOwner, club.lastSharedSnapshotAt != nil, previousWrap?.wrap != edition.wrap {
                notificationEvents.append(.wrap(edition.wrap))
            }
        }

        // Keep a trustworthy cutoff when snapshots arrive out of order or
        // omit activity. Replaying an older snapshot should not notify again.
        let latestCaptureAt = activeSnapshots.lazy.map(\.capturedAt).filter { $0 <= now }.max()
        if let previousValidCaptureAt, let latestCaptureAt {
            club.lastSharedSnapshotAt = max(previousValidCaptureAt, latestCaptureAt)
        } else {
            club.lastSharedSnapshotAt = previousValidCaptureAt ?? latestCaptureAt ?? now
        }

        let activePersonKeys = Set(activeSnapshots.map { memberKey($0.authorMemberID) })
            .union(preservedPersonKeys)
        var roster = club.knownMemberRoster.filter { memberID, _ in
            !removedPersonKeys.contains(memberKey(memberID)) && activePersonKeys.contains(memberKey(memberID))
        }
        for snap in activeSnapshots {
            let trimmedID = snap.authorMemberID.trimmedOrNil
            let trimmedName = snap.authorName.trimmedOrNil
            guard let id = trimmedID, let name = trimmedName else { continue }
            roster[id] = name
        }
        club.knownMemberRoster = roster

        try context.save()
        // Compare the saved result after all overrides, including completion changes.
        for (meetingID, meeting) in meetingsByID {
            let previous = previousReminderDetails[meetingID]
            let current = MeetingReminderScheduler.reminderDetails(for: meeting)
            if current.isCompleted, previous?.isCompleted != true {
                reminderChanges.append(.completed(
                    meetingID: meetingID, markers: MeetingReminderScheduler.cancellationMarkers(for: [meeting])
                ))
            } else if !current.isCompleted, let previous, previous != current {
                reminderChanges.append(.updated(MeetingReminderScheduler.schedule(for: meeting)))
            }
        }
        updateMeetingReminders(reminderChanges, club.cloudZoneName)
        // Carry forward newer same-author remote overrides on every remote
        // merge. A missing remote parent establishes deletion only when every
        // bound participant's snapshot is accounted for and the parent is not
        // pending publication in the local snapshot.
        if !activeRemoteSnapshots.isEmpty || preservingMemberIDs.isEmpty {
            club.reconcileConvergedOverrides(
                remoteSnapshots: activeRemoteSnapshots,
                localSnapshot: localSnapshot,
                localMemberID: localMemberID,
                allowPruning: preservingMemberIDs.isEmpty,
                maxRevisionDate: maxOverrideRevisionDate
            )
            club.adoptUnconvergedLocalRemotePollAndMeetingOverrides(
                from: activeRemoteSnapshots,
                localMemberID: localMemberID,
                canonicalPolls: canonicalPolls,
                remotePollOverridesByID: validRemotePollOverridesByID,
                canonicalMeetings: canonicalMeetings,
                remoteMeetingOverridesByID: meetingOverridesByID,
                maxRevisionDate: maxOverrideRevisionDate
            )
            // A locally overlaid parent or override cannot acknowledge a pending edit.
            let remotePolls = Dictionary(
                activeRemoteSnapshots.flatMap(\.polls).map { ($0.pollID, $0) },
                uniquingKeysWith: { _, latest in latest }
            )
            let remoteMeetings = Dictionary(
                activeRemoteSnapshots.flatMap(\.meetings).map { ($0.meetingID, $0) },
                uniquingKeysWith: { _, latest in latest }
            )
            let remotePollOverrides = activeRemoteSnapshots.flatMap { $0.pollOverrides ?? [] }.filter { override in
                guard let poll = pollsByID[override.pollID] else { return false }
                return override.updatedAt <= maxOverrideRevisionDate && isValidPollOverride(override, for: poll)
            }
            let remoteMeetingOverrides = activeRemoteSnapshots.flatMap { $0.meetingOverrides ?? [] }
            club.pruneConvergedPollOverrides(
                canonicalPolls: remotePolls,
                remoteOverridesByID: Dictionary(grouping: remotePollOverrides, by: \.pollID),
                allowPruning: preservingMemberIDs.isEmpty,
                localPollIDs: Set((localSnapshot?.polls ?? []).map(\.pollID)),
                maxRevisionDate: maxOverrideRevisionDate
            )
            club.pruneConvergedMeetingOverrides(
                canonicalMeetings: remoteMeetings,
                remoteOverridesByID: Dictionary(grouping: remoteMeetingOverrides, by: \.meetingID),
                allowPruning: preservingMemberIDs.isEmpty,
                localMeetingIDs: Set((localSnapshot?.meetings ?? []).map(\.meetingID)),
                maxRevisionDate: maxOverrideRevisionDate
            )
        }
        BookCoverCache.pruneUnreferencedManualCovers(previously: deletedCoverURLs, in: context)

        if !notificationEvents.isEmpty {
            notify(notificationEvents)
        }
    }

    // MARK: - Merge helpers

    private static func statusOverridePrecedes(
        _ lhs: MemberShareSnapshot.StatusOverride,
        _ rhs: MemberShareSnapshot.StatusOverride
    ) -> Bool {
        if lhs.occurredAt != rhs.occurredAt { return lhs.occurredAt < rhs.occurredAt }
        if lhs.statusRaw != rhs.statusRaw { return lhs.statusRaw < rhs.statusRaw }
        if lhs.pickedAt != rhs.pickedAt { return optionalValuePrecedes(lhs.pickedAt, rhs.pickedAt) }
        return optionalValuePrecedes(lhs.completedAt, rhs.completedAt)
    }

    private static func detailsOverridePrecedes(
        _ lhs: MemberShareSnapshot.SubmissionDetailsOverride,
        _ rhs: MemberShareSnapshot.SubmissionDetailsOverride
    ) -> Bool {
        let lhsRevision = OverrideRevision(updatedAt: lhs.updatedAt, actorMemberID: lhs.actorMemberID)
        let rhsRevision = OverrideRevision(updatedAt: rhs.updatedAt, actorMemberID: rhs.actorMemberID)
        if lhsRevision != rhsRevision { return lhsRevision < rhsRevision }
        let lhsFields = [
            lhs.title, lhs.author, lhs.isbn, lhs.bookDescription, lhs.coverURL, lhs.externalProvider, lhs.externalID
        ]
        let rhsFields = [
            rhs.title, rhs.author, rhs.isbn, rhs.bookDescription, rhs.coverURL, rhs.externalProvider, rhs.externalID
        ]
        if lhsFields != rhsFields { return lhsFields.lexicographicallyPrecedes(rhsFields) }
        return optionalValuePrecedes(lhs.publishedYear, rhs.publishedYear)
    }

    private static func optionalValuePrecedes<T: Comparable>(_ lhs: T?, _ rhs: T?) -> Bool {
        guard let rhs else { return false }
        return lhs.map { $0 < rhs } ?? true
    }

    private static func clubMetaVersion(_ snapshot: MemberShareSnapshot) -> Date {
        guard let meta = snapshot.clubMeta else { return .distantPast }
        return meta.metadataUpdatedAt ?? snapshot.capturedAt
    }

    private static func isValidPollOverride(
        _ override: MemberShareSnapshot.PollOverride,
        for poll: SelectionPoll
    ) -> Bool {
        BookClub.isValidPollState(
            statusRaw: override.statusRaw,
            winnerSubmissionID: override.winnerSubmissionID,
            candidateIDsRaw: poll.candidateIDsRaw
        )
    }

    private static func meetingDetailsTieBreaker(_ override: MemberShareSnapshot.MeetingOverride) -> BookClub.MeetingDetailsSortKey {
        BookClub.meetingDetailsTieBreaker(override)
    }

    private static func meetingDetailsTieBreaker(_ meeting: ClubMeeting) -> BookClub.MeetingDetailsSortKey {
        BookClub.meetingDetailsTieBreaker(meeting)
    }

    private static func isEarlierNameProposal(
        _ lhs: MemberShareSnapshot.NameProposal,
        _ rhs: MemberShareSnapshot.NameProposal,
        now: Date
    ) -> Bool {
        let lhsIsFuture = lhs.updatedAt > now
        let rhsIsFuture = rhs.updatedAt > now
        if lhsIsFuture != rhsIsFuture {
            return lhsIsFuture
        }
        if lhs.updatedAt != rhs.updatedAt {
            return lhs.updatedAt < rhs.updatedAt
        }
        return lhs.proposerMemberID < rhs.proposerMemberID
    }

    /// Reconcile a per-parent collection (ratings on submissions, votes on
    /// polls, RSVPs on meetings, etc.) against the canonical payloads. The
    /// generic version pre-builds an index of existing rows keyed by
    /// `existingKey` so the upsert is O(canonical + existing) rather than
    /// quadratic.
    private static func reconcileCollection<Parent, Existing: PersistentModel, Payload>(
        parents: some Collection<Parent>,
        canonical: [String: Payload],
        parentKey: (Parent) -> String,
        canonicalParentKey: (Payload) -> String,
        existingChildren: (Parent) -> [Existing],
        existingKey: (Existing) -> String,
        existingMemberID: (Existing) -> String,
        canonicalKey: (Payload) -> String,
        canonicalMemberID: (Payload) -> String,
        localMemberID: String,
        isPreservedAuthor: (String) -> Bool,
        memberKey: (String) -> String,
        context: ModelContext,
        update: (Existing, Payload, String) -> Void,
        insert: (Parent, Payload, String) -> Void
    ) {
        var canonicalByParent: [String: [Payload]] = [:]
        for payload in canonical.values {
            canonicalByParent[canonicalParentKey(payload), default: []].append(payload)
        }
        let localPersonKey = localMemberID.isEmpty ? nil : memberKey(localMemberID)
        for parent in parents {
            let canonicalForParent = canonicalByParent[parentKey(parent)] ?? []
            let canonicalByKey = Dictionary(
                canonicalForParent.map { (canonicalKey($0), $0) },
                uniquingKeysWith: { _, latest in latest }
            )
            let existing = existingChildren(parent)
            let existingByKey = Dictionary(grouping: existing, by: existingKey)

            for (key, duplicates) in existingByKey {
                let keeper = duplicates.first(where: { existingMemberID($0) == localMemberID })
                    ?? duplicates.last!
                for duplicate in duplicates where duplicate.persistentModelID != keeper.persistentModelID {
                    context.delete(duplicate)
                }

                guard let payload = canonicalByKey[key] else {
                    let keeperMemberID = existingMemberID(keeper)
                    if keeperMemberID != localMemberID,
                       !isPreservedAuthor(keeperMemberID) {
                        context.delete(keeper)
                    }
                    continue
                }
                let payloadMemberID = canonicalMemberID(payload)
                let storedMemberID = memberKey(payloadMemberID) == localPersonKey
                    ? localMemberID
                    : payloadMemberID
                if payloadMemberID == localMemberID,
                   existingMemberID(keeper) == localMemberID {
                    continue
                }
                update(keeper, payload, storedMemberID)
            }

            for payload in canonicalForParent where existingByKey[canonicalKey(payload)] == nil {
                let payloadMemberID = canonicalMemberID(payload)
                let storedMemberID = memberKey(payloadMemberID) == localPersonKey
                    ? localMemberID
                    : payloadMemberID
                insert(parent, payload, storedMemberID)
            }
        }
    }

    private static func applyRatings(
        canonical: [String: MemberShareSnapshot.RatingPayload],
        submissionsByID: [String: BookSubmission],
        localMemberID: String,
        isPreservedAuthor: (String) -> Bool,
        memberKey: @escaping (String) -> String,
        context: ModelContext
    ) {
        reconcileCollection(
            parents: submissionsByID.values,
            canonical: canonical,
            parentKey: \.selectionID,
            canonicalParentKey: \.submissionSelectionID,
            existingChildren: { $0.ratings ?? [] },
            existingKey: { memberKey($0.memberID) },
            existingMemberID: \.memberID,
            canonicalKey: { memberKey($0.memberID) },
            canonicalMemberID: \.memberID,
            localMemberID: localMemberID,
            isPreservedAuthor: isPreservedAuthor,
            memberKey: memberKey,
            context: context,
            update: { rating, payload, storedMemberID in
                rating.memberID = storedMemberID
                rating.memberName = payload.memberName
                rating.stars = payload.stars
                rating.createdAt = payload.createdAt
            },
            insert: { submission, payload, storedMemberID in
                let rating = Rating(
                    memberID: storedMemberID,
                    memberName: payload.memberName,
                    stars: payload.stars,
                    createdAt: payload.createdAt
                )
                rating.submission = submission
                context.insert(rating)
                var ratings = submission.ratings ?? []
                ratings.append(rating)
                submission.ratings = ratings
            }
        )
    }

    private static func applyNotes(
        canonical: [String: MemberShareSnapshot.NotePayload],
        submissionsByID: [String: BookSubmission],
        localMemberID: String,
        isPreservedAuthor: (String) -> Bool,
        memberKey: @escaping (String) -> String,
        context: ModelContext
    ) {
        // Notes are keyed by (memberID, createdAt) so multiple notes per
        // member per submission are preserved.
        let noteKey: (String, Date) -> String = { "\($0)|\($1.timeIntervalSince1970)" }
        reconcileCollection(
            parents: submissionsByID.values,
            canonical: canonical,
            parentKey: \.selectionID,
            canonicalParentKey: \.submissionSelectionID,
            existingChildren: { $0.notes ?? [] },
            existingKey: { noteKey(memberKey($0.memberID), $0.createdAt) },
            existingMemberID: \.memberID,
            canonicalKey: { noteKey(memberKey($0.memberID), $0.createdAt) },
            canonicalMemberID: \.memberID,
            localMemberID: localMemberID,
            isPreservedAuthor: isPreservedAuthor,
            memberKey: memberKey,
            context: context,
            update: { note, payload, storedMemberID in
                note.memberID = storedMemberID
                note.memberName = payload.memberName
                note.text = payload.text
            },
            insert: { submission, payload, storedMemberID in
                let note = BookNote(
                    memberID: storedMemberID,
                    memberName: payload.memberName,
                    text: payload.text,
                    createdAt: payload.createdAt
                )
                note.submission = submission
                context.insert(note)
                var notes = submission.notes ?? []
                notes.append(note)
                submission.notes = notes
            }
        )
    }

    private static func applyVotes(
        canonical: [String: MemberShareSnapshot.VotePayload],
        pollsByID: [String: SelectionPoll],
        localMemberID: String,
        isPreservedAuthor: (String) -> Bool,
        memberKey: @escaping (String) -> String,
        context: ModelContext
    ) {
        reconcileCollection(
            parents: pollsByID.values,
            canonical: canonical,
            parentKey: \.pollID,
            canonicalParentKey: \.pollID,
            existingChildren: { $0.votes ?? [] },
            existingKey: { memberKey($0.memberID) },
            existingMemberID: \.memberID,
            canonicalKey: { memberKey($0.memberID) },
            canonicalMemberID: \.memberID,
            localMemberID: localMemberID,
            isPreservedAuthor: isPreservedAuthor,
            memberKey: memberKey,
            context: context,
            update: { vote, payload, storedMemberID in
                vote.memberID = storedMemberID
                vote.memberName = payload.memberName
                vote.rankedSubmissionIDsRaw = payload.rankedSubmissionIDsRaw
                vote.updatedAt = payload.updatedAt
            },
            insert: { poll, payload, storedMemberID in
                let vote = BookVote(
                    memberID: storedMemberID,
                    memberName: payload.memberName,
                    rankedSubmissionIDs: SelectionPoll.decodeIDs(payload.rankedSubmissionIDsRaw),
                    updatedAt: payload.updatedAt
                )
                vote.poll = poll
                context.insert(vote)
                var votes = poll.votes ?? []
                votes.append(vote)
                poll.votes = votes
            }
        )
    }

    private static func applyRSVPs(
        canonical: [String: MemberShareSnapshot.RSVPPayload],
        meetingsByID: [String: ClubMeeting],
        localMemberID: String,
        isPreservedAuthor: (String) -> Bool,
        memberKey: @escaping (String) -> String,
        context: ModelContext
    ) {
        reconcileCollection(
            parents: meetingsByID.values,
            canonical: canonical,
            parentKey: \.meetingID,
            canonicalParentKey: \.meetingID,
            existingChildren: { $0.rsvps ?? [] },
            existingKey: { memberKey($0.memberID) },
            existingMemberID: \.memberID,
            canonicalKey: { memberKey($0.memberID) },
            canonicalMemberID: \.memberID,
            localMemberID: localMemberID,
            isPreservedAuthor: isPreservedAuthor,
            memberKey: memberKey,
            context: context,
            update: { rsvp, payload, storedMemberID in
                rsvp.memberID = storedMemberID
                rsvp.memberName = payload.memberName
                rsvp.statusRaw = payload.statusRaw
                rsvp.bringingNote = payload.bringingNote
                rsvp.updatedAt = payload.updatedAt
            },
            insert: { meeting, payload, storedMemberID in
                let rsvp = MeetingRSVP(
                    memberID: storedMemberID,
                    memberName: payload.memberName,
                    status: MeetingRSVPStatus(rawValue: payload.statusRaw) ?? .attending,
                    bringingNote: payload.bringingNote,
                    updatedAt: payload.updatedAt
                )
                rsvp.meeting = meeting
                context.insert(rsvp)
                var rsvps = meeting.rsvps ?? []
                rsvps.append(rsvp)
                meeting.rsvps = rsvps
            }
        )
    }
}

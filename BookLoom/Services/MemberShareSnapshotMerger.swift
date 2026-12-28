import Foundation
import SwiftData

@MainActor
protocol MemberShareLocalFetching {
    func fetch<Model: PersistentModel>(_ descriptor: FetchDescriptor<Model>) throws -> [Model]
}

@MainActor
private struct ModelContextMemberShareLocalFetcher: MemberShareLocalFetching {
    let context: ModelContext

    func fetch<Model: PersistentModel>(_ descriptor: FetchDescriptor<Model>) throws -> [Model] {
        try context.fetch(descriptor)
    }
}

private extension PersistentModel {
    /// SwiftData marks a row as changed on every assignment, even of an equal value,
    /// which redraws views and uploads the row again. Pass the final value: writing an
    /// intermediate one and then restoring it still marks the row.
    func update<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<Self, Value>, to value: Value) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }
}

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
        localFetcher: (any MemberShareLocalFetching)? = nil,
        save: (() throws -> Void)? = nil,
        notify: ([BookLoomNotificationEvent]) -> Void = { events in
            Task { await BookLoomUserNotifications.schedule(events) }
        },
        updateMeetingReminders: @MainActor ([MeetingReminderChange], String) -> Void = MeetingReminderScheduler.updateAfterMerge
    ) throws {
        let remoteSnapshots = incomingRemoteSnapshots.map { $0.droppingObjectsWithBlankIDs() }
        let localSnapshot = incomingLocalSnapshot?.droppingObjectsWithBlankIDs()
        let allSnapshots = localSnapshot.map { remoteSnapshots + [$0] } ?? remoteSnapshots
        let publishedName = applyClubMetadata(
            from: allSnapshots, remoteSnapshots: remoteSnapshots, to: club, localMemberID: localMemberID,
            reactivatedMemberIDs: reactivatedMemberIDs, retiredAdminMemberIDs: retiredAdminMemberIDs
        )
        let members = activeMergeMembers(
            for: club, allSnapshots: allSnapshots, remoteSnapshots: remoteSnapshots,
            localMemberID: localMemberID, preservingMemberIDs: preservingMemberIDs
        )
        reconcileClubNameProposals(
            for: club, publishedName: publishedName, members: members, localMemberID: localMemberID, now: now
        )

        var index = try fetchLocalClubIndex(
            for: club, using: localFetcher ?? ModelContextMemberShareLocalFetcher(context: context)
        )
        reclaimRepublishedRows(in: index, from: members.remoteSnapshots)
        let maxOverrideRevisionDate = now.addingTimeInterval(300)
        let canonical = collectCanonicalPayloads(
            from: members.snapshots, activeRemoteSnapshots: members.remoteSnapshots,
            memberKey: members.memberKey, maxOverrideRevisionDate: maxOverrideRevisionDate
        )
        let activity = pendingMergeActivity(
            for: club, localSubmissions: index.localSubmissions, canonical: canonical,
            remoteSnapshots: members.remoteSnapshots, memberKey: members.memberKey, now: now
        )

        let deletedCoverURLs = reconcileSubmissionsAndPrompts(
            into: club, context: context, index: &index,
            canonical: canonical, localMemberID: localMemberID, memberKey: members.memberKey,
            isPreservedAuthor: members.isPreservedAuthor, maxPickDate: maxOverrideRevisionDate
        )
        let validRemotePollOverrides = reconcilePolls(
            into: club, context: context, pollsByID: &index.pollsByID, canonical: canonical,
            localMemberID: localMemberID, isPreservedAuthor: members.isPreservedAuthor,
            maxOverrideRevisionDate: maxOverrideRevisionDate
        )
        let reminderChanges = reconcileMeetings(
            into: club, context: context, index: &index, canonical: canonical,
            localMemberID: localMemberID, isPreservedAuthor: members.isPreservedAuthor,
            maxOverrideRevisionDate: maxOverrideRevisionDate
        )

        applyRatings(
            canonical: canonical.ratingsByKey, submissionsByID: index.submissionsByID, localMemberID: localMemberID,
            isPreservedAuthor: members.isPreservedAuthor, memberKey: members.memberKey, context: context
        )
        applyNotes(
            canonical: canonical.notesByKey, submissionsByID: index.submissionsByID, localMemberID: localMemberID,
            isPreservedAuthor: members.isPreservedAuthor, memberKey: members.memberKey, context: context
        )
        applyVotes(
            canonical: canonical.votesByKey, pollsByID: index.pollsByID, localMemberID: localMemberID,
            isPreservedAuthor: members.isPreservedAuthor, memberKey: members.memberKey, context: context
        )
        applyRSVPs(
            canonical: canonical.rsvpsByKey, meetingsByID: index.meetingsByID, localMemberID: localMemberID,
            isPreservedAuthor: members.isPreservedAuthor, memberKey: members.memberKey, context: context
        )

        let notificationEvents = try finalizeMerge(
            for: club, context: context, index: index, canonical: canonical, activity: activity, members: members,
            reminderChanges: reminderChanges, localMemberID: localMemberID, now: now, save: save,
            updateMeetingReminders: updateMeetingReminders
        )
        if !members.remoteSnapshots.isEmpty || preservingMemberIDs.isEmpty {
            reconcileOverrideLogs(
                for: club, remoteSnapshots: members.remoteSnapshots, localSnapshot: localSnapshot,
                localMemberID: localMemberID, canonical: canonical, validRemotePollOverrides: validRemotePollOverrides,
                preservedLocalSubmissionIDs: Set(index.submissionsByID.values.compactMap { submission in
                    members.isPreservedAuthor(submission.submittedByMemberID) ? submission.selectionID : nil
                }),
                // History rows never publish, so they can't hold pruning back.
                allowPruning: preservingMemberIDs.allSatisfy(FormerMemberID.matches),
                maxOverrideRevisionDate: maxOverrideRevisionDate
            )
        }
        BookCoverCache.pruneUnreferencedManualCovers(previously: deletedCoverURLs, in: context)
        if !notificationEvents.isEmpty {
            notify(notificationEvents)
        }
    }

    private struct MergeMembers {
        let snapshots: [MemberShareSnapshot]
        let remoteSnapshots: [MemberShareSnapshot]
        let preservedPersonKeys: Set<String>
        let removedPersonKeys: Set<String>
        let memberKey: (String) -> String
        let isPreservedAuthor: (String) -> Bool
    }

    private struct LocalClubIndex {
        let localSubmissions: [BookSubmission]
        var submissionsByID: [String: BookSubmission]
        let localPrompts: [DiscussionPrompt]
        var pollsByID: [String: SelectionPoll]
        var meetingsByID: [String: ClubMeeting]
        let previousSubmissionIDs: Set<String>
        let previousCurrentID: String?
        let preMergePromptIDs: Set<String>
        let preMergePollIDs: Set<String>
        let preMergeMeetingIDs: Set<String>
        let previousReminderDetails: [String: MeetingReminderDetails]
    }

    private struct ItemDeletions {
        var actorKeysByID: [String: Set<String>] = [:]
        var meetingIDs: Set<String> = []
        var memberKey: (String) -> String = { $0 }

        /// A marker counts only when it comes from the person who created the item.
        func includes(_ itemID: String, createdBy creatorMemberID: String) -> Bool {
            guard !creatorMemberID.isEmpty, let actors = actorKeysByID[itemID] else { return false }
            return actors.contains(memberKey(creatorMemberID))
        }
    }

    private struct CanonicalPayloads {
        var itemDeletions = ItemDeletions()
        var canonicalSubmissions: [String: MemberShareSnapshot.SubmissionPayload] = [:]
        var latestStatusOverridesByID: [String: MemberShareSnapshot.StatusOverride] = [:]
        /// Author of each entry in `latestStatusOverridesByID`, so notifications can skip the local person's own devices.
        var latestStatusOverrideAuthorsByID: [String: String] = [:]
        var latestDetailsOverridesByID: [String: MemberShareSnapshot.SubmissionDetailsOverride] = [:]
        var deletionsByID: [String: [MemberShareSnapshot.SubmissionDeletion]] = [:]
        var canonicalPrompts: [String: MemberShareSnapshot.PromptPayload] = [:]
        var canonicalPolls: [String: MemberShareSnapshot.PollPayload] = [:]
        var remotePollOverridesByID: [String: [MemberShareSnapshot.PollOverride]] = [:]
        var canonicalMeetings: [String: MemberShareSnapshot.MeetingPayload] = [:]
        var remoteMeetingOverridesByID: [String: [MemberShareSnapshot.MeetingOverride]] = [:]
        var ratingsByKey: [String: MemberShareSnapshot.RatingPayload] = [:] // "<submissionID>|<person>"
        var notesByKey: [String: MemberShareSnapshot.NotePayload] = [:] // "<submissionID>|<memberID>|<createdAt>"
        var votesByKey: [String: MemberShareSnapshot.VotePayload] = [:] // "<pollID>|<person>"
        var rsvpsByKey: [String: MemberShareSnapshot.RSVPPayload] = [:] // "<meetingID>|<person>"
    }

    private struct PendingMergeActivity {
        let hasPreviousCapture: Bool
        let previousValidCaptureAt: Date?
        let newRatings: [MemberShareSnapshot.RatingPayload]
        let newNotes: [MemberShareSnapshot.NotePayload]
    }

    /// The owner-published name and its version, applied together with any admin proposal.
    private struct PublishedName {
        let name: String
        let updatedAt: Date
    }

    private static func applyClubMetadata(
        from allSnapshots: [MemberShareSnapshot],
        remoteSnapshots: [MemberShareSnapshot],
        to club: BookClub,
        localMemberID: String,
        reactivatedMemberIDs: Set<String>,
        retiredAdminMemberIDs: Set<String>
    ) -> PublishedName? {
        let metaSnapshots = allSnapshots.filter { $0.clubMeta != nil }
        let publishedName = applyPublishedClubName(
            from: metaSnapshots, remoteSnapshots: remoteSnapshots, to: club, localMemberID: localMemberID
        )
        var nextAdmins = club.adminMemberIDs
        var nextRemoved = club.removedMemberIDs
        if let metaSnapshot = metaSnapshots
            .max(by: { $0.clubMetaVersion < $1.clubMetaVersion }),
           let meta = metaSnapshot.clubMeta {
            club.update(\.createdAt, to: meta.createdAt)
            if club.cloudZoneName.isEmpty {
                club.update(\.cloudZoneName, to: meta.cloudZoneName)
            }
            club.update(\.shareParticipantCount, to: max(1, meta.shareParticipantCount))
            if let creator = meta.creatorMemberID?.trimmedOrNil {
                club.update(\.creatorMemberID, to: creator)
            }
            if let admins = meta.adminMemberIDs {
                nextAdmins = Set(admins.filter { !$0.isEmpty })
            }
            if let removed = meta.removedMemberIDs {
                nextRemoved = Set(removed.filter { !$0.isEmpty })
            }
            club.update(\.clubMetaUpdatedAt, to: meta.metadataUpdatedAt ?? metaSnapshot.capturedAt)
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
        if club.isShareOwner { nextRemoved.subtract(reactivatedMemberIDs) }

        // Only owner-side authorization can prune admin designations for
        // participants who left the share. Apply this after remote ClubMeta so
        // the owner's previous snapshot cannot immediately restore the departed
        // admin before the pruned metadata is republished.
        if club.isShareOwner { nextAdmins.subtract(retiredAdminMemberIDs) }

        club.update(\.adminMemberIDs, to: nextAdmins)
        club.update(\.removedMemberIDs, to: nextRemoved)
        return publishedName
    }

    private static func applyPublishedClubName(
        from metaSnapshots: [MemberShareSnapshot],
        remoteSnapshots: [MemberShareSnapshot],
        to club: BookClub,
        localMemberID: String
    ) -> PublishedName? {
        let previousOwnerVersion = club.ownerPublishedNameUpdatedAt
        let previousName = club.name
        let previousNameUpdatedAt = club.nameUpdatedAt
        if let nameMeta = metaSnapshots
            .max(by: { lhs, rhs in
                let lhsNameVersion = lhs.clubMeta?.nameUpdatedAt ?? .distantPast
                let rhsNameVersion = rhs.clubMeta?.nameUpdatedAt ?? .distantPast
                if lhsNameVersion != rhsNameVersion {
                    return lhsNameVersion < rhsNameVersion
                }
                return lhs.clubMetaVersion < rhs.clubMetaVersion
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
                club.update(\.ownerPublishedNameUpdatedAt, to: nextNameUpdatedAt)
                if club.isOwner {
                    club.update(\.lastAdoptedNameProposalProposerID, to: nameMeta.adoptedNameProposal?.proposerMemberID)
                    club.update(\.lastAdoptedNameProposalUpdatedAt, to: nameMeta.adoptedNameProposal?.updatedAt)
                    club.update(\.lastAdoptedNameProposalBaseUpdatedAt, to: nameMeta.adoptedNameProposal?.baseNameUpdatedAt)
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
                        club.update(\.pendingNameProposalBaseUpdatedAt, to: nil)
                    }
                }
                return PublishedName(name: nameMeta.name, updatedAt: nextNameUpdatedAt)
            }
        }
        return nil
    }

    private static func activeMergeMembers(
        for club: BookClub,
        allSnapshots: [MemberShareSnapshot],
        remoteSnapshots: [MemberShareSnapshot],
        localMemberID: String,
        preservingMemberIDs: Set<String>
    ) -> MergeMembers {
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
        let isPreservedAuthor: (String) -> Bool = { recordedMemberID in
            guard !recordedMemberID.isEmpty else { return false }
            if isAuthor(localMemberID, of: recordedMemberID) { return true }
            let key = memberKey(recordedMemberID)
            guard !removedPersonKeys.contains(key) else { return false }
            return key == localPersonKey || preservedPersonKeys.contains(key)
        }

        return MergeMembers(
            snapshots: activeSnapshots, remoteSnapshots: activeRemoteSnapshots,
            preservedPersonKeys: preservedPersonKeys, removedPersonKeys: removedPersonKeys,
            memberKey: memberKey, isPreservedAuthor: isPreservedAuthor
        )
    }

    private static func reconcileClubNameProposals(
        for club: BookClub, publishedName: PublishedName?, members: MergeMembers, localMemberID: String, now: Date
    ) {
        // Versioned proposals carry the owner's `ClubMeta.nameUpdatedAt` they
        // were based on (`baseNameUpdatedAt`). Accept them only when that base
        // matches the owner-published name version, preferring non-future
        // timestamps over future-skewed clocks, then choosing stably by
        // `updatedAt` and `proposerMemberID`. Older app versions omit
        // `baseNameUpdatedAt` and keep the date-based rule, ignoring
        // future-dated proposals so they can neither win nor mask a valid
        // proposal.
        let currentNameVersion = club.ownerPublishedNameUpdatedAt ?? club.nameUpdatedAt
        var candidateProposals: [MemberShareSnapshot.NameProposal] = members.snapshots.compactMap { snapshot in
            guard let proposal = snapshot.nameProposal,
                  members.memberKey(snapshot.authorMemberID) == members.memberKey(proposal.proposerMemberID) else {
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
            !members.removedPersonKeys.contains(members.memberKey($0.proposerMemberID))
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

        // A proposal replaces the published name. Choose before writing, so a proposal
        // that is still pending does not rewrite the club on every merge.
        var name = publishedName?.name ?? club.name
        var nameUpdatedAt = publishedName?.updatedAt ?? club.nameUpdatedAt
        if let proposal = bestVersionedProposal {
            name = proposal.name
            if club.isOwner {
                club.lastAdoptedNameProposalProposerID = proposal.proposerMemberID
                club.lastAdoptedNameProposalUpdatedAt = proposal.updatedAt
                club.lastAdoptedNameProposalBaseUpdatedAt = proposal.baseNameUpdatedAt
                // Advance from the published version, which may be ahead of the stored one.
                club.update(\.nameUpdatedAt, to: nameUpdatedAt)
                club.advanceNameUpdatedAt(now: now)
                club.advanceClubMetaUpdatedAt(now: now)
                nameUpdatedAt = club.nameUpdatedAt
            }
        } else if let proposal = bestLegacyProposal {
            name = proposal.name
            nameUpdatedAt = proposal.updatedAt
            if club.isOwner {
                club.lastAdoptedNameProposalProposerID = proposal.proposerMemberID
                club.lastAdoptedNameProposalUpdatedAt = proposal.updatedAt
                club.lastAdoptedNameProposalBaseUpdatedAt = nil
                club.ownerPublishedNameUpdatedAt = proposal.updatedAt
                club.advanceClubMetaUpdatedAt(now: now)
            }
        }
        club.update(\.name, to: name)
        club.update(\.nameUpdatedAt, to: nameUpdatedAt)
        club.update(\.shareIsActive, to: true)
    }

    private static func fetchLocalClubIndex(
        for club: BookClub, using fetcher: any MemberShareLocalFetching
    ) throws -> LocalClubIndex {
        // 2. Index existing local rows by stable ID for upsert.
        //
        // Predicate-scope each fetch to this club so SQLite filters server-side
        // instead of loading every row and filtering in memory (these run on
        // every CloudKit sync tick). Propagate fetch errors so reconciliation
        // cannot delete rows after building an incomplete local index.
        let clubID = club.persistentModelID
        let submissionPredicate = #Predicate<BookSubmission> { $0.bookClub?.persistentModelID == clubID }
        let localSubmissions = try fetcher.fetch(FetchDescriptor<BookSubmission>(predicate: submissionPredicate))
        var submissionsByID: [String: BookSubmission] = [:]
        for sub in localSubmissions where !sub.selectionID.isEmpty {
            submissionsByID[sub.selectionID] = sub
        }
        // SwiftData objects are mutated in place below. Capture values, not references.
        let previousSubmissionIDs = Set(submissionsByID.keys)
        let previousCurrentID = localSubmissions.filter { $0.status == .current }
            .max { $0.currentPickOrder < $1.currentPickOrder }?.selectionID
        // Read prompts through their books: SwiftData returns at most one row for a
        // predicate that crosses two optional relationships.
        let localPrompts = localSubmissions.flatMap { $0.discussionPrompts ?? [] }
        let preMergePromptIDs = Set(localPrompts.map(\.promptID).filter { !$0.isEmpty })
        let pollPredicate = #Predicate<SelectionPoll> { $0.bookClub?.persistentModelID == clubID }
        let localPolls = try fetcher.fetch(FetchDescriptor<SelectionPoll>(predicate: pollPredicate))
        var pollsByID: [String: SelectionPoll] = [:]
        for poll in localPolls where !poll.pollID.isEmpty {
            pollsByID[poll.pollID] = poll
        }
        let preMergePollIDs = Set(pollsByID.keys)
        let meetingPredicate = #Predicate<ClubMeeting> { $0.bookClub?.persistentModelID == clubID }
        let localMeetings = try fetcher.fetch(FetchDescriptor<ClubMeeting>(predicate: meetingPredicate))
        var meetingsByID: [String: ClubMeeting] = [:]
        for meeting in localMeetings where !meeting.meetingID.isEmpty {
            meetingsByID[meeting.meetingID] = meeting
        }
        let preMergeMeetingIDs = Set(meetingsByID.keys)
        // Capture the old values before submission updates can change a meeting's book title.
        let previousReminderDetails = meetingsByID.mapValues(MeetingReminderScheduler.reminderDetails)

        return LocalClubIndex(
            localSubmissions: localSubmissions, submissionsByID: submissionsByID, localPrompts: localPrompts,
            pollsByID: pollsByID, meetingsByID: meetingsByID, previousSubmissionIDs: previousSubmissionIDs,
            previousCurrentID: previousCurrentID, preMergePromptIDs: preMergePromptIDs, preMergePollIDs: preMergePollIDs,
            preMergeMeetingIDs: preMergeMeetingIDs, previousReminderDetails: previousReminderDetails
        )
    }

    private static func collectCanonicalPayloads(
        from activeSnapshots: [MemberShareSnapshot],
        activeRemoteSnapshots: [MemberShareSnapshot],
        memberKey: @escaping (String) -> String,
        maxOverrideRevisionDate: Date
    ) -> CanonicalPayloads {
        var canonical = CanonicalPayloads()
        for snap in activeSnapshots {
            for sub in snap.submissions {
                canonical.canonicalSubmissions[sub.selectionID] = sub
            }
            for override in snap.statusOverrides where override.occurredAt <= maxOverrideRevisionDate {
                let selectionID = override.submissionSelectionID
                if let existing = canonical.latestStatusOverridesByID[selectionID],
                   !statusOverridePrecedes(existing, override) { continue }
                canonical.latestStatusOverridesByID[selectionID] = override
                canonical.latestStatusOverrideAuthorsByID[selectionID] = snap.authorMemberID
            }
            for override in snap.detailsOverrides ?? [] where override.updatedAt <= maxOverrideRevisionDate {
                let selectionID = override.submissionSelectionID
                if let existing = canonical.latestDetailsOverridesByID[selectionID],
                   !detailsOverridePrecedes(existing, override) { continue }
                canonical.latestDetailsOverridesByID[selectionID] = override
            }
            for deletion in snap.deletedSubmissions ?? [] {
                canonical.deletionsByID[deletion.submissionSelectionID, default: []].append(deletion)
            }
            for deletion in snap.deletedItems ?? [] {
                canonical.itemDeletions.actorKeysByID[deletion.itemID, default: []]
                    .insert(memberKey(deletion.actorMemberID))
                if deletion.kind == MemberShareSnapshot.ItemDeletion.meetingKind {
                    canonical.itemDeletions.meetingIDs.insert(deletion.itemID)
                }
            }
            for prompt in snap.prompts {
                canonical.canonicalPrompts[prompt.promptID] = prompt
            }
            for poll in snap.polls {
                canonical.canonicalPolls[poll.pollID] = poll
            }
            for meeting in snap.meetings {
                canonical.canonicalMeetings[meeting.meetingID] = meeting
            }
            for rating in snap.ratings where Rating.validStars.contains(rating.stars) {
                let key = "\(rating.submissionSelectionID)|\(memberKey(rating.memberID))"
                if let existing = canonical.ratingsByKey[key], !ratingPrecedes(existing, rating) { continue }
                canonical.ratingsByKey[key] = rating
            }
            for note in snap.notes {
                let key = "\(note.submissionSelectionID)|\(memberKey(note.memberID))|\(note.createdAt.timeIntervalSince1970)"
                canonical.notesByKey[key] = note
            }
            for vote in snap.votes {
                let key = "\(vote.pollID)|\(memberKey(vote.memberID))"
                if let existing = canonical.votesByKey[key], !votePrecedes(existing, vote) { continue }
                canonical.votesByKey[key] = vote
            }
            for rsvp in snap.rsvps {
                let key = "\(rsvp.meetingID)|\(memberKey(rsvp.memberID))"
                if let existing = canonical.rsvpsByKey[key], !rsvpPrecedes(existing, rsvp) { continue }
                canonical.rsvpsByKey[key] = rsvp
            }
        }
        canonical.itemDeletions.memberKey = memberKey
        let deletions = canonical.itemDeletions
        canonical.canonicalPrompts = canonical.canonicalPrompts.filter {
            !deletions.includes($0.key, createdBy: $0.value.createdByMemberID)
        }
        canonical.canonicalPolls = canonical.canonicalPolls.filter {
            !deletions.includes($0.key, createdBy: $0.value.createdByMemberID)
        }
        canonical.canonicalMeetings = canonical.canonicalMeetings.filter {
            !deletions.includes($0.key, createdBy: $0.value.hostMemberID)
        }
        // The overlay still contributes parent rows and member content. Only published snapshots
        // provide override evidence; pending local edits enter from the logs during evaluation.
        canonical.remotePollOverridesByID = Dictionary(
            grouping: activeRemoteSnapshots.flatMap { $0.pollOverrides ?? [] }, by: \.pollID
        )
        canonical.remoteMeetingOverridesByID = Dictionary(
            grouping: activeRemoteSnapshots.flatMap { $0.meetingOverrides ?? [] }, by: \.meetingID
        )
        return canonical
    }

    // Newest timestamps win. Equal timestamps use a stable lexicographic key,
    // so CloudKit query order cannot change the canonical member contribution.
    private static func ratingPrecedes(
        _ existing: MemberShareSnapshot.RatingPayload,
        _ candidate: MemberShareSnapshot.RatingPayload
    ) -> Bool {
        if existing.createdAt != candidate.createdAt { return existing.createdAt < candidate.createdAt }
        return (existing.memberID, existing.stars, existing.memberName)
            < (candidate.memberID, candidate.stars, candidate.memberName)
    }

    private static func votePrecedes(
        _ existing: MemberShareSnapshot.VotePayload,
        _ candidate: MemberShareSnapshot.VotePayload
    ) -> Bool {
        if existing.updatedAt != candidate.updatedAt { return existing.updatedAt < candidate.updatedAt }
        return (existing.memberID, existing.rankedSubmissionIDsRaw, existing.memberName)
            < (candidate.memberID, candidate.rankedSubmissionIDsRaw, candidate.memberName)
    }

    private static func rsvpPrecedes(
        _ existing: MemberShareSnapshot.RSVPPayload,
        _ candidate: MemberShareSnapshot.RSVPPayload
    ) -> Bool {
        if existing.updatedAt != candidate.updatedAt { return existing.updatedAt < candidate.updatedAt }
        return (existing.memberID, existing.statusRaw, existing.bringingNote, existing.memberName)
            < (candidate.memberID, candidate.statusRaw, candidate.bringingNote, candidate.memberName)
    }

    private static func pendingMergeActivity(
        for club: BookClub, localSubmissions: [BookSubmission], canonical: CanonicalPayloads,
        remoteSnapshots: [MemberShareSnapshot], memberKey: (String) -> String, now: Date
    ) -> PendingMergeActivity {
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
            // Judge recency by when the author's snapshot was captured, not when the
            // item was made: offline activity uploads long after its creation.
            let captureByPerson = Dictionary(
                remoteSnapshots.filter { $0.capturedAt <= now }.map { (memberKey($0.authorMemberID), $0.capturedAt) },
                uniquingKeysWith: max
            )
            let cutoff = previousValidCaptureAt ?? .distantPast
            func arrivedSinceCutoff(_ memberID: String, _ createdAt: Date) -> Bool {
                (captureByPerson[memberKey(memberID)] ?? createdAt) > cutoff
            }
            newRatings = canonical.ratingsByKey.compactMap { key, rating in
                if let previousDate = previousRatingDatesByKey[key], previousDate >= rating.createdAt { return nil }
                return arrivedSinceCutoff(rating.memberID, rating.createdAt) ? rating : nil
            }
            newNotes = canonical.notesByKey.compactMap { key, note in
                !previousNoteKeys.contains(key) && arrivedSinceCutoff(note.memberID, note.createdAt) ? note : nil
            }
        }
        return PendingMergeActivity(
            hasPreviousCapture: previousCaptureAt != nil, previousValidCaptureAt: previousValidCaptureAt,
            newRatings: newRatings, newNotes: newNotes
        )
    }

    private static func reconcileSubmissionsAndPrompts(
        into club: BookClub, context: ModelContext, index: inout LocalClubIndex,
        canonical: CanonicalPayloads, localMemberID: String, memberKey: (String) -> String,
        isPreservedAuthor: (String) -> Bool, maxPickDate: Date
    ) -> [String] {
        let clubID = club.persistentModelID
        let deletedSubmissionIDs = Set(canonical.deletionsByID.keys)
        var deletedCoverURLs: [String] = []
        for selectionID in deletedSubmissionIDs {
            if let sub = index.submissionsByID.removeValue(forKey: selectionID) {
                deletedCoverURLs.append(sub.coverURL)
                context.delete(sub)
            }
        }

        // 4. Upsert submissions.
        var mergedPicks: [PersistentIdentifier: PickState] = [:]
        for (selectionID, payload) in canonical.canonicalSubmissions {
            if deletedSubmissionIDs.contains(selectionID) { continue }
            let submission: BookSubmission
            if let existing = index.submissionsByID[selectionID] {
                submission = existing
            } else {
                submission = BookSubmission()
                submission.mirrorKey = MirrorKey.make()
                context.insert(submission)
                club.addSubmission(submission)
                index.submissionsByID[selectionID] = submission
            }
            submission.update(\.selectionID, to: payload.selectionID)
            submission.update(\.submittedBy, to: payload.submittedBy)
            submission.update(\.submittedByMemberID, to: payload.submittedByMemberID)
            submission.update(\.submittedAt, to: payload.submittedAt)
            let details = canonical.latestDetailsOverridesByID[selectionID]
            submission.update(\.title, to: details?.title ?? payload.title)
            submission.update(\.author, to: details?.author ?? payload.author)
            submission.update(\.isbn, to: details?.isbn ?? payload.isbn)
            submission.update(\.bookDescription, to: details?.bookDescription ?? payload.bookDescription)
            // An edit can clear the year, so a missing value must not fall back to the author's.
            submission.update(\.publishedYear, to: details == nil ? payload.publishedYear : details?.publishedYear)
            submission.update(\.coverURL, to: details?.coverURL ?? payload.coverURL)
            submission.update(\.externalProvider, to: details?.externalProvider ?? payload.externalProvider)
            submission.update(\.externalID, to: details?.externalID ?? payload.externalID)
            submission.update(\.coverData, to: nil)

            if let latest = canonical.latestStatusOverridesByID[selectionID] {
                // A pick cannot postdate the action that recorded it. Drop an impossible date
                // rather than clamping it, which would make it the newest pick on every merge.
                mergedPicks[submission.persistentModelID] = PickState(
                    statusRaw: latest.statusRaw,
                    pickedAt: latest.pickedAt.flatMap { $0 <= latest.occurredAt ? $0 : nil },
                    completedAt: latest.completedAt
                )
            } else {
                mergedPicks[submission.persistentModelID] = PickState(
                    statusRaw: payload.initialStatusRaw,
                    pickedAt: payload.initialPickedAt.flatMap { $0 <= maxPickDate ? $0 : nil },
                    completedAt: payload.initialCompletedAt
                )
            }
            if submission.bookClub?.persistentModelID != clubID {
                club.addSubmission(submission)
            }
        }

        // 5. Delete local submissions not in canonical, except those authored
        //    locally (might be unpublished new additions).
        for (selectionID, sub) in index.submissionsByID where canonical.canonicalSubmissions[selectionID] == nil {
            if isPreservedAuthor(sub.submittedByMemberID) { continue }
            deletedCoverURLs.append(sub.coverURL)
            context.delete(sub)
        }

        applyPickStates(
            mergedPicks, to: club.allSubmissions.filter(\.isAttachedToContext), maxPickDate: maxPickDate
        )

        // 6. Delete prompts that are gone and extra rows sharing a promptID,
        //    then upsert.
        var promptsByID: [String: DiscussionPrompt] = [:]
        for prompt in index.localPrompts where !prompt.promptID.isEmpty {
            let promptID = prompt.promptID
            let author = prompt.createdByMemberID
            // Starter prompts (empty createdByMemberID) are auto-generated locally
            // and not synced — leave them in place.
            if !author.isEmpty, canonical.canonicalPrompts[promptID] == nil,
               !isPreservedAuthor(author) || canonical.itemDeletions.includes(promptID, createdBy: author) {
                context.delete(prompt)
            } else if promptsByID[promptID] == nil {
                promptsByID[promptID] = prompt
            } else if !author.isEmpty,
                      isAuthor(localMemberID, of: author) || memberKey(author) != memberKey(localMemberID) {
                // Copies from this person's other device are left for it to remove:
                // if both cleaned them up, each could delete the row the other kept.
                context.delete(prompt)
            }
        }
        for (promptID, payload) in canonical.canonicalPrompts {
            guard let parent = index.submissionsByID[payload.submissionSelectionID] else { continue }
            let prompt: DiscussionPrompt
            if let existing = promptsByID[promptID] {
                prompt = existing
            } else {
                prompt = DiscussionPrompt()
                prompt.update(\.mirrorKey, to: MirrorKey.make())
                context.insert(prompt)
            }
            prompt.update(\.promptID, to: payload.promptID)
            prompt.update(\.question, to: payload.question)
            prompt.update(\.orderIndex, to: payload.orderIndex)
            prompt.update(\.sourceRaw, to: payload.sourceRaw)
            prompt.update(\.createdAt, to: payload.createdAt)
            prompt.update(\.isArchived, to: payload.isArchived)
            prompt.update(\.createdByMemberID, to: payload.createdByMemberID)
            prompt.update(\.submission, to: parent)
        }
        return deletedCoverURLs
    }

    private struct PickState {
        var statusRaw: String
        var pickedAt: Date?
        var completedAt: Date?

        var status: BookSubmissionStatus { BookSubmissionStatus(rawValue: statusRaw) ?? .proposed }
    }

    /// Writes the merged status of each book, leaving only the newest pick current. A
    /// superseded pick is resolved here, before any write, so it is not set and reverted.
    private static func applyPickStates(
        _ mergedPicks: [PersistentIdentifier: PickState], to submissions: [BookSubmission], maxPickDate: Date
    ) {
        let picks = submissions.map { submission in
            (submission: submission, state: mergedPicks[submission.persistentModelID] ?? PickState(
                statusRaw: submission.statusRaw, pickedAt: submission.pickedAt, completedAt: submission.completedAt
            ))
        }
        // Member-controlled and preserved local dates past the limit must not outrank real picks.
        func pickOrder(_ pick: (submission: BookSubmission, state: PickState)) -> (Date, String) {
            let date = [pick.state.pickedAt, pick.submission.submittedAt].lazy
                .compactMap { $0 }
                .first { $0 <= maxPickDate }
            return (date ?? .distantPast, pick.submission.selectionID)
        }
        // Completing the winning pick preserves its place in the ordering,
        // so replaying a superseded pick cannot make it current again.
        let newestPick = picks.lazy.filter {
            $0.state.status == .current
                || ($0.state.status == .completed && $0.state.pickedAt.map { $0 <= maxPickDate } == true)
        }.max { pickOrder($0) < pickOrder($1) }?.submission
        for (submission, var state) in picks {
            if state.status == .current, submission !== newestPick {
                state = PickState(statusRaw: BookSubmissionStatus.proposed.rawValue)
            }
            submission.update(\.statusRaw, to: state.statusRaw)
            submission.update(\.pickedAt, to: state.pickedAt)
            submission.update(\.completedAt, to: state.completedAt)
        }
    }

    private static func reconcilePolls(
        into club: BookClub, context: ModelContext, pollsByID: inout [String: SelectionPoll],
        canonical: CanonicalPayloads, localMemberID: String, isPreservedAuthor: (String) -> Bool,
        maxOverrideRevisionDate: Date
    ) -> [String: [MemberShareSnapshot.PollOverride]] {
        let clubID = club.persistentModelID
        let canonicalPolls = canonical.canonicalPolls
        let remoteOverridesByID = canonical.remotePollOverridesByID
        for (pollID, payload) in canonicalPolls {
            let poll: SelectionPoll
            let isNewPoll: Bool
            if let existing = pollsByID[pollID] {
                poll = existing
                isNewPoll = false
            } else {
                poll = SelectionPoll()
                poll.mirrorKey = MirrorKey.make()
                context.insert(poll)
                club.addSelectionPoll(poll)
                pollsByID[pollID] = poll
                isNewPoll = true
            }
            applyCanonicalPoll(
                payload, to: poll, isNewPoll: isNewPoll, remoteOverrides: remoteOverridesByID[pollID] ?? [],
                maxOverrideRevisionDate: maxOverrideRevisionDate
            )
            if poll.bookClub?.persistentModelID != clubID {
                club.addSelectionPoll(poll)
            }
        }
        for (pollID, poll) in pollsByID where canonicalPolls[pollID] == nil {
            if isPreservedAuthor(poll.createdByMemberID),
               !canonical.itemDeletions.includes(pollID, createdBy: poll.createdByMemberID) { continue }
            pollsByID.removeValue(forKey: pollID)
            context.delete(poll)
        }
        var validRemotePollOverridesByID: [String: [MemberShareSnapshot.PollOverride]] = [:]
        for (pollID, overrides) in remoteOverridesByID {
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
            if entry.updatedAt <= maxOverrideRevisionDate && isValidPollOverride(entry, for: poll) {
                effectivePollOverridesByID[entry.pollID, default: []].append(entry)
            }
        }
        for (pollID, poll) in pollsByID {
            applyPollOverrides(effectivePollOverridesByID[pollID] ?? [], to: poll, maxOverrideRevisionDate: maxOverrideRevisionDate)
        }
        return validRemotePollOverridesByID
    }

    private static func applyCanonicalPoll(
        _ payload: MemberShareSnapshot.PollPayload, to poll: SelectionPoll, isNewPoll: Bool,
        remoteOverrides: [MemberShareSnapshot.PollOverride], maxOverrideRevisionDate: Date
    ) {
        let existingRevision = isNewPoll ? nil : OverrideRevision.bounded(
            poll.statusUpdatedAt, actorMemberID: poll.statusUpdatedByMemberID ?? poll.createdByMemberID,
            through: maxOverrideRevisionDate
        )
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
            remoteOverrides: remoteOverrides,
            maxRevisionDate: maxOverrideRevisionDate
        )
        poll.update(\.pollID, to: payload.pollID)
        poll.update(\.createdByMemberID, to: payload.createdByMemberID)
        poll.update(\.title, to: payload.title)
        poll.update(\.createdAt, to: payload.createdAt)
        poll.update(\.closesAt, to: payload.closesAt)
        poll.update(\.isAnonymousResults, to: payload.isAnonymousResults)
        // Preserve accepted versioned state over unversioned legacy payloads
        // or rejected future-dated/invalid canonical states. When retaining
        // a newer closed state, only update candidateIDsRaw if the incoming
        // candidate list still contains the retained winner.
        let shouldApplyCanonicalPoll = !payloadHasFutureRevision && payloadStateIsValid && (
            existingRevision == nil || !OverrideRevision.precedes(
                payloadRevision, existingRevision,
                by: BookClub.pollValueKey(statusRaw: payload.statusRaw, winnerSubmissionID: payload.winnerSubmissionID)
                    < BookClub.pollValueKey(statusRaw: poll.statusRaw, winnerSubmissionID: poll.winnerSubmissionID)
            )
        )
        if shouldApplyCanonicalPoll {
            poll.update(\.candidateIDsRaw, to: payload.candidateIDsRaw)
            poll.update(\.statusRaw, to: payload.statusRaw)
            poll.update(\.winnerSubmissionID, to: payload.winnerSubmissionID)
            poll.update(\.statusUpdatedAt, to: payloadRevision?.updatedAt)
            poll.update(\.statusUpdatedByMemberID, to: payloadRevision?.actorMemberID)
        } else if isNewPoll {
            poll.update(\.candidateIDsRaw, to: payload.candidateIDsRaw)
            poll.update(\.statusRaw, to: SelectionPollStatus.open.rawValue)
            poll.update(\.winnerSubmissionID, to: "")
            poll.update(\.statusUpdatedAt, to: nil)
            poll.update(\.statusUpdatedByMemberID, to: nil)
        } else if BookClub.isValidPollState(
            statusRaw: poll.statusRaw,
            winnerSubmissionID: poll.winnerSubmissionID,
            candidateIDsRaw: payload.candidateIDsRaw
        ) {
            poll.update(\.candidateIDsRaw, to: payload.candidateIDsRaw)
        }
    }

    private static func applyPollOverrides(
        _ overrides: [MemberShareSnapshot.PollOverride], to poll: SelectionPoll, maxOverrideRevisionDate: Date
    ) {
        let canonicalRevision = OverrideRevision.bounded(
            poll.statusUpdatedAt, actorMemberID: poll.statusUpdatedByMemberID ?? poll.createdByMemberID,
            through: maxOverrideRevisionDate
        )
        guard let latest = overrides.max(by: { lhs, rhs in
            OverrideRevision.precedes(
                OverrideRevision(updatedAt: lhs.updatedAt, actorMemberID: lhs.actorMemberID),
                OverrideRevision(updatedAt: rhs.updatedAt, actorMemberID: rhs.actorMemberID),
                by: BookClub.pollValueKey(statusRaw: lhs.statusRaw, winnerSubmissionID: lhs.winnerSubmissionID)
                    < BookClub.pollValueKey(statusRaw: rhs.statusRaw, winnerSubmissionID: rhs.winnerSubmissionID)
            )
        }), OverrideRevision.precedes(
            canonicalRevision,
            OverrideRevision(updatedAt: latest.updatedAt, actorMemberID: latest.actorMemberID),
            by: BookClub.pollValueKey(statusRaw: poll.statusRaw, winnerSubmissionID: poll.winnerSubmissionID)
                < BookClub.pollValueKey(statusRaw: latest.statusRaw, winnerSubmissionID: latest.winnerSubmissionID)
        ) else { return }
        poll.update(\.statusRaw, to: latest.statusRaw)
        poll.update(\.winnerSubmissionID, to: latest.winnerSubmissionID)
        poll.update(\.statusUpdatedAt, to: latest.updatedAt)
        poll.update(\.statusUpdatedByMemberID, to: latest.actorMemberID)
    }

    private static func reconcileMeetings(
        into club: BookClub, context: ModelContext, index: inout LocalClubIndex,
        canonical: CanonicalPayloads, localMemberID: String, isPreservedAuthor: (String) -> Bool,
        maxOverrideRevisionDate: Date
    ) -> [MeetingReminderChange] {
        let clubID = club.persistentModelID
        let canonicalMeetings = canonical.canonicalMeetings
        let remoteOverridesByID = canonical.remoteMeetingOverridesByID
        var reminderChanges: [MeetingReminderChange] = []
        var effectiveMeetingOverridesByID = remoteOverridesByID
        for entry in club.meetingOverrideLog where isAuthor(localMemberID, of: entry.actorMemberID) {
            effectiveMeetingOverridesByID[entry.meetingID, default: []].append(entry)
        }
        for (meetingID, payload) in canonicalMeetings {
            let payloadHasFutureDetails = (payload.detailsUpdatedAt ?? .distantPast) > maxOverrideRevisionDate
            let hasValidDetailsOverride = (effectiveMeetingOverridesByID[meetingID] ?? []).contains {
                guard let at = $0.effectiveDetailsUpdatedAt else { return false }
                return at <= maxOverrideRevisionDate
            }
            if index.meetingsByID[meetingID] == nil && payloadHasFutureDetails && !hasValidDetailsOverride {
                // Defer materializing a new meeting whose canonical details
                // revision exceeds the allowed clock skew until valid details
                // are available.
                continue
            }
            let meeting: ClubMeeting
            let isNewMeeting: Bool
            if let existing = index.meetingsByID[meetingID] {
                meeting = existing
                isNewMeeting = false
            } else {
                meeting = ClubMeeting()
                meeting.mirrorKey = MirrorKey.make()
                context.insert(meeting)
                club.addMeeting(meeting)
                index.meetingsByID[meetingID] = meeting
                isNewMeeting = true
            }
            applyCanonicalMeeting(
                payload, to: meeting, isNewMeeting: isNewMeeting, payloadHasFutureDetails: payloadHasFutureDetails,
                remoteOverrides: remoteOverridesByID[meetingID] ?? [], maxOverrideRevisionDate: maxOverrideRevisionDate
            )
            meeting.update(\.bookSubmission, to: payload.submissionSelectionID.flatMap { index.submissionsByID[$0] })
            if meeting.bookClub?.persistentModelID != clubID {
                club.addMeeting(meeting)
            }
        }
        for (meetingID, meeting) in index.meetingsByID where canonicalMeetings[meetingID] == nil {
            if isPreservedAuthor(meeting.hostMemberID),
               !canonical.itemDeletions.includes(meetingID, createdBy: meeting.hostMemberID) { continue }
            reminderChanges.append(.deleted(
                meetingID: meetingID,
                markers: MeetingReminderScheduler.cancellationMarkers(for: [meeting], discardingAmbiguousLegacy: true)
            ))
            index.meetingsByID.removeValue(forKey: meetingID)
            context.delete(meeting)
        }
        // Private iCloud sync can remove the row before this merge sees the
        // marker, leaving this device's reminders behind.
        let alreadyReported = Set(reminderChanges.map(\.meetingID))
        for meetingID in canonical.itemDeletions.meetingIDs.subtracting(alreadyReported)
        where index.meetingsByID[meetingID] == nil && canonicalMeetings[meetingID] == nil {
            reminderChanges.append(.deleted(
                meetingID: meetingID,
                markers: MeetingReminderScheduler.cancellationMarkers(meetingID: meetingID, zoneName: club.cloudZoneName)
            ))
        }
        for (meetingID, meeting) in index.meetingsByID {
            applyMeetingOverrides(
                effectiveMeetingOverridesByID[meetingID] ?? [], to: meeting, maxOverrideRevisionDate: maxOverrideRevisionDate
            )
        }
        return reminderChanges
    }

    private static func applyCanonicalMeeting(
        _ payload: MemberShareSnapshot.MeetingPayload, to meeting: ClubMeeting, isNewMeeting: Bool,
        payloadHasFutureDetails: Bool, remoteOverrides: [MemberShareSnapshot.MeetingOverride],
        maxOverrideRevisionDate: Date
    ) {
        let existingDetailsRevision = isNewMeeting ? nil : OverrideRevision.bounded(
            meeting.detailsUpdatedAt, actorMemberID: meeting.detailsUpdatedByMemberID ?? meeting.hostMemberID,
            through: maxOverrideRevisionDate
        )
        let existingCompletionRevision = isNewMeeting ? nil : OverrideRevision.bounded(
            meeting.completionUpdatedAt, actorMemberID: meeting.completionUpdatedByMemberID ?? meeting.hostMemberID,
            through: maxOverrideRevisionDate
        )
        let payloadDetailsRevision = BookClub.canonicalMeetingDetailsRevision(
            for: payload,
            remoteOverrides: remoteOverrides,
            maxRevisionDate: maxOverrideRevisionDate
        )
        let payloadHasFutureCompletion = (payload.completionUpdatedAt ?? .distantPast) > maxOverrideRevisionDate
        let payloadCompletionRevision = BookClub.canonicalMeetingCompletionRevision(
            for: payload,
            remoteOverrides: remoteOverrides,
            maxRevisionDate: maxOverrideRevisionDate
        )
        meeting.update(\.meetingID, to: payload.meetingID)
        meeting.update(\.hostMemberID, to: payload.hostMemberID)
        meeting.update(\.createdAt, to: payload.createdAt)
        let reminderOffsetsRaw = ClubMeeting.sanitizedReminderOffsetsRaw(payload.reminderOffsetsRaw)
        let shouldApplyCanonicalDetails = !payloadHasFutureDetails && (
            existingDetailsRevision == nil || !OverrideRevision.precedes(
                payloadDetailsRevision, existingDetailsRevision,
                by: BookClub.meetingDetailsTieBreaker(payload) < BookClub.meetingDetailsTieBreaker(meeting)
            )
        )
        if shouldApplyCanonicalDetails {
            meeting.update(\.title, to: payload.title)
            meeting.update(\.scheduledAt, to: payload.scheduledAt)
            meeting.update(\.hostName, to: payload.hostName)
            meeting.update(\.location, to: payload.location)
            meeting.update(\.meetingURL, to: ClubMeeting.sanitizedMeetingURLString(payload.meetingURL))
            meeting.update(\.reminderOffsetsRaw, to: reminderOffsetsRaw)
            meeting.update(\.agenda, to: payload.agenda)
            meeting.update(\.detailsUpdatedAt, to: payloadDetailsRevision?.updatedAt)
            meeting.update(\.detailsUpdatedByMemberID, to: payloadDetailsRevision?.actorMemberID)
        } else if isNewMeeting {
            meeting.update(\.detailsUpdatedAt, to: nil)
            meeting.update(\.detailsUpdatedByMemberID, to: nil)
        }
        let shouldApplyCanonicalCompletion = !payloadHasFutureCompletion && (
            existingCompletionRevision == nil || !OverrideRevision.precedes(
                payloadCompletionRevision, existingCompletionRevision,
                by: optionalDateSortKey(payload.completedAt) < optionalDateSortKey(meeting.completedAt)
            )
        )
        if shouldApplyCanonicalCompletion {
            meeting.update(\.completedAt, to: payload.completedAt)
            meeting.update(\.completionUpdatedAt, to: payloadCompletionRevision?.updatedAt)
            meeting.update(\.completionUpdatedByMemberID, to: payloadCompletionRevision?.actorMemberID)
        } else if isNewMeeting {
            meeting.update(\.completedAt, to: nil)
            meeting.update(\.completionUpdatedAt, to: nil)
            meeting.update(\.completionUpdatedByMemberID, to: nil)
        }
    }

    private static func applyMeetingOverrides(
        _ overrides: [MemberShareSnapshot.MeetingOverride], to meeting: ClubMeeting, maxOverrideRevisionDate: Date
    ) {
        let canonicalDetailsRevision = OverrideRevision.bounded(
            meeting.detailsUpdatedAt, actorMemberID: meeting.detailsUpdatedByMemberID ?? meeting.hostMemberID,
            through: maxOverrideRevisionDate
        )
        if let latest = overrides.compactMap({ override -> (MemberShareSnapshot.MeetingOverride, OverrideRevision)? in
            OverrideRevision.bounded(
                override.effectiveDetailsUpdatedAt, actorMemberID: override.actorMemberID, through: maxOverrideRevisionDate
            ).map { (override, $0) }
        }).max(by: { lhs, rhs in
            OverrideRevision.precedes(lhs.1, rhs.1, by: BookClub.meetingDetailsTieBreaker(lhs.0) < BookClub.meetingDetailsTieBreaker(rhs.0))
        }), OverrideRevision.precedes(
            canonicalDetailsRevision, latest.1,
            by: BookClub.meetingDetailsTieBreaker(meeting) < BookClub.meetingDetailsTieBreaker(latest.0)
        ) {
            let override = latest.0
            meeting.update(\.title, to: override.title)
            meeting.update(\.scheduledAt, to: override.scheduledAt)
            meeting.update(\.hostName, to: override.hostName)
            meeting.update(\.location, to: override.location)
            meeting.update(\.meetingURL, to: ClubMeeting.sanitizedMeetingURLString(override.meetingURL))
            meeting.update(\.reminderOffsetsRaw, to: ClubMeeting.sanitizedReminderOffsetsRaw(override.reminderOffsetsRaw))
            meeting.update(\.agenda, to: override.agenda)
            meeting.update(\.detailsUpdatedAt, to: latest.1.updatedAt)
            meeting.update(\.detailsUpdatedByMemberID, to: latest.1.actorMemberID)
        }

        let canonicalCompletionRevision = OverrideRevision.bounded(
            meeting.completionUpdatedAt, actorMemberID: meeting.completionUpdatedByMemberID ?? meeting.hostMemberID,
            through: maxOverrideRevisionDate
        )
        if let latest = overrides.compactMap({ override -> (MemberShareSnapshot.MeetingOverride, OverrideRevision)? in
            OverrideRevision.bounded(
                override.effectiveCompletionUpdatedAt, actorMemberID: override.actorMemberID, through: maxOverrideRevisionDate
            ).map { (override, $0) }
        }).max(by: { lhs, rhs in
            OverrideRevision.precedes(lhs.1, rhs.1, by: optionalDateSortKey(lhs.0.completedAt) < optionalDateSortKey(rhs.0.completedAt))
        }), OverrideRevision.precedes(
            canonicalCompletionRevision, latest.1,
            by: optionalDateSortKey(meeting.completedAt) < optionalDateSortKey(latest.0.completedAt)
        ) {
            meeting.update(\.completedAt, to: latest.0.completedAt)
            meeting.update(\.completionUpdatedAt, to: latest.1.updatedAt)
            meeting.update(\.completionUpdatedByMemberID, to: latest.1.actorMemberID)
        }
        meeting.update(\.meetingURL, to: ClubMeeting.sanitizedMeetingURLString(meeting.meetingURL))
    }

    /// A member who accepts a new invitation before their device noticed the old
    /// share end publishes the same rows that were kept as their history. Hand
    /// those back, or they'd appear twice. Books, meetings, polls and prompts
    /// have stable IDs, so the merge already does that for them.
    private static func reclaimRepublishedRows(in index: LocalClubIndex, from snapshots: [MemberShareSnapshot]) {
        let ratings = index.localSubmissions.flatMap { $0.ratings ?? [] }
        let notes = index.localSubmissions.flatMap { $0.notes ?? [] }
        let votes = index.pollsByID.values.flatMap { $0.votes ?? [] }
        let rsvps = index.meetingsByID.values.flatMap { $0.rsvps ?? [] }
        for snapshot in snapshots {
            let memberID = snapshot.authorMemberID
            let formerID = FormerMemberID.make(memberID)
            // The timestamp tells a republished row from a new one.
            func reclaim<Row: AnyObject>(
                _ rows: [Row], _ author: ReferenceWritableKeyPath<Row, String>,
                _ timestamp: KeyPath<Row, Date>, published: [Date]
            ) {
                let published = Set(published)
                for row in rows where row[keyPath: author] == formerID && published.contains(row[keyPath: timestamp]) {
                    row[keyPath: author] = memberID
                }
            }
            reclaim(ratings, \.memberID, \.createdAt, published: snapshot.ratings.map(\.createdAt))
            reclaim(notes, \.memberID, \.createdAt, published: snapshot.notes.map(\.createdAt))
            reclaim(votes, \.memberID, \.updatedAt, published: snapshot.votes.map(\.updatedAt))
            reclaim(rsvps, \.memberID, \.updatedAt, published: snapshot.rsvps.map(\.updatedAt))
        }
    }

    private static func finalizeMerge(
        for club: BookClub, context: ModelContext, index: LocalClubIndex, canonical: CanonicalPayloads,
        activity: PendingMergeActivity, members: MergeMembers, reminderChanges deletedMeetingReminders: [MeetingReminderChange],
        localMemberID: String, now: Date, save: (() throws -> Void)?,
        updateMeetingReminders: @MainActor ([MeetingReminderChange], String) -> Void
    ) throws -> [BookLoomNotificationEvent] {
        var reminderChanges = deletedMeetingReminders
        // 12. Notification events (only after we have a baseline snapshot —
        //     never on first import or we'd flood the user).
        var notificationEvents: [BookLoomNotificationEvent]
        if activity.hasPreviousCapture {
            let relatedLocalMemberIDs = club.relatedMemberIDs(to: localMemberID)
            // Activity on a book this merge did not keep has no row to suppress a repeat alert.
            let isKeptBook: (String) -> Bool = { index.submissionsByID[$0]?.isAttachedToContext == true }
            notificationEvents = BookLoomNotificationEvent.events(
                clubName: club.name,
                previousSubmissionIDs: index.previousSubmissionIDs,
                previousCurrentID: index.previousCurrentID,
                previousPromptIDs: index.preMergePromptIDs,
                previousPollIDs: index.preMergePollIDs,
                previousMeetingIDs: index.preMergeMeetingIDs,
                canonicalSubmissions: Array(canonical.canonicalSubmissions.values),
                // Drop picks recorded by the local person's other devices. Only the notification input
                // is filtered; the merged submission status still comes from the full canonical set.
                canonicalStatusOverrides: canonical.latestStatusOverridesByID.compactMap { selectionID, override -> MemberShareSnapshot.StatusOverride? in
                    if let author = canonical.latestStatusOverrideAuthorsByID[selectionID],
                       relatedLocalMemberIDs.contains(author) { return nil }
                    return override
                }.filter { override in
                    let submission = index.submissionsByID[override.submissionSelectionID]
                    return submission?.isAttachedToContext == true && submission?.status == .current
                },
                canonicalRatings: activity.newRatings.filter { isKeptBook($0.submissionSelectionID) },
                canonicalNotes: activity.newNotes.filter { isKeptBook($0.submissionSelectionID) },
                canonicalPrompts: Array(canonical.canonicalPrompts.values),
                canonicalPolls: Array(canonical.canonicalPolls.values),
                canonicalMeetings: Array(canonical.canonicalMeetings.values),
                localMemberID: localMemberID,
                localMemberIDs: relatedLocalMemberIDs
            )
        } else {
            notificationEvents = []
        }

        // Only authenticated owner snapshots can carry ClubMeta. Reconcile
        // editions across owner devices independently of membership clocks.
        let previousWrap = club.publishedWrap
        if let edition = members.snapshots.compactMap({ $0.clubMeta?.publishedWrapData.flatMap(PublishedWrap.decode) })
            .max(by: { $0.publishedAt < $1.publishedAt }),
           edition.publishedAt > (previousWrap?.publishedAt ?? .distantPast) {
            club.publishedWrapData = try JSONEncoder().encode(edition)
            if !club.isOwner, club.lastSharedSnapshotAt != nil, previousWrap?.wrap != edition.wrap {
                notificationEvents.append(.wrap(edition.wrap))
            }
        }

        // Keep a trustworthy cutoff when snapshots arrive out of order or
        // omit activity. Replaying an older snapshot should not notify again.
        // Only other people's uploads move it: our own capture, freshly taken or
        // published, could pass an upload that has not reached us yet.
        let localPersonKey = members.memberKey(localMemberID)
        let latestCaptureAt = members.remoteSnapshots.lazy
            .filter { members.memberKey($0.authorMemberID) != localPersonKey }
            .map(\.capturedAt).filter { $0 <= now }.max()
        let nextCaptureAt: Date
        if let previousValidCaptureAt = activity.previousValidCaptureAt, let latestCaptureAt {
            nextCaptureAt = max(previousValidCaptureAt, latestCaptureAt)
        } else {
            nextCaptureAt = activity.previousValidCaptureAt ?? latestCaptureAt ?? now
        }
        club.update(\.lastSharedSnapshotAt, to: nextCaptureAt)

        let activePersonKeys = Set(members.snapshots.map { members.memberKey($0.authorMemberID) })
            .union(members.preservedPersonKeys)
        var roster = club.knownMemberRoster.filter { memberID, _ in
            !members.removedPersonKeys.contains(members.memberKey(memberID)) && activePersonKeys.contains(members.memberKey(memberID))
        }
        for snap in members.snapshots {
            let trimmedID = snap.authorMemberID.trimmedOrNil
            let trimmedName = snap.authorName.trimmedOrNil
            guard let id = trimmedID, let name = trimmedName else { continue }
            roster[id] = name
        }
        club.update(\.knownMemberRoster, to: roster)

        try (save ?? { if context.hasChanges { try context.save() } })()
        // Compare the saved result after all overrides, including completion changes.
        for (meetingID, meeting) in index.meetingsByID {
            let previous = index.previousReminderDetails[meetingID]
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
        return notificationEvents
    }

    private static func reconcileOverrideLogs(
        for club: BookClub, remoteSnapshots: [MemberShareSnapshot], localSnapshot: MemberShareSnapshot?,
        localMemberID: String, canonical: CanonicalPayloads, validRemotePollOverrides: [String: [MemberShareSnapshot.PollOverride]],
        preservedLocalSubmissionIDs: Set<String>,
        allowPruning: Bool, maxOverrideRevisionDate: Date
    ) {
        // Carry forward newer same-author remote overrides on every remote
        // merge. A missing remote parent establishes deletion only when every
        // bound participant's snapshot is accounted for and the parent is not
        // pending publication in the local snapshot.
        club.reconcileConvergedOverrides(
            remoteSnapshots: remoteSnapshots,
            localSnapshot: localSnapshot,
            preservedLocalSubmissionIDs: preservedLocalSubmissionIDs,
            localMemberID: localMemberID,
            allowPruning: allowPruning,
            maxRevisionDate: maxOverrideRevisionDate
        )
        club.adoptUnconvergedLocalRemotePollAndMeetingOverrides(
            from: remoteSnapshots,
            localMemberID: localMemberID,
            canonicalPolls: canonical.canonicalPolls,
            remotePollOverridesByID: validRemotePollOverrides,
            canonicalMeetings: canonical.canonicalMeetings,
            remoteMeetingOverridesByID: canonical.remoteMeetingOverridesByID,
            maxRevisionDate: maxOverrideRevisionDate
        )
        // A locally overlaid parent or override cannot acknowledge a pending edit.
        let remotePolls = Dictionary(
            remoteSnapshots.flatMap(\.polls).map { ($0.pollID, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        let remoteMeetings = Dictionary(
            remoteSnapshots.flatMap(\.meetings).map { ($0.meetingID, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        club.pruneConvergedPollOverrides(
            canonicalPolls: remotePolls,
            remoteOverridesByID: validRemotePollOverrides,
            allowPruning: allowPruning,
            localPollIDs: Set((localSnapshot?.polls ?? []).map(\.pollID)),
            maxRevisionDate: maxOverrideRevisionDate
        )
        club.pruneConvergedMeetingOverrides(
            canonicalMeetings: remoteMeetings,
            remoteOverridesByID: canonical.remoteMeetingOverridesByID,
            allowPruning: allowPruning,
            localMeetingIDs: Set((localSnapshot?.meetings ?? []).map(\.meetingID)),
            maxRevisionDate: maxOverrideRevisionDate
        )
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
        existingTimestamp: (Existing) -> Date,
        canonicalTimestamp: (Payload) -> Date,
        canonicalKey: (Payload) -> String,
        canonicalMemberID: (Payload) -> String,
        localMemberID: String,
        isPreservedAuthor: (String) -> Bool,
        context: ModelContext,
        update: (Existing, Payload) -> Void,
        insert: (Parent, Payload) -> Void
    ) {
        var canonicalByParent: [String: [Payload]] = [:]
        for payload in canonical.values {
            canonicalByParent[canonicalParentKey(payload), default: []].append(payload)
        }
        for parent in parents {
            let canonicalForParent = canonicalByParent[parentKey(parent)] ?? []
            let canonicalByKey = Dictionary(
                canonicalForParent.map { (canonicalKey($0), $0) },
                uniquingKeysWith: { _, latest in latest }
            )
            let existing = existingChildren(parent)
            let existingByKey = Dictionary(grouping: existing, by: existingKey)

            for (key, duplicates) in existingByKey {
                guard let keeper = duplicates.max(by: { lhs, rhs in
                    let left = existingTimestamp(lhs), right = existingTimestamp(rhs)
                    if left != right { return left < right }
                    return existingMemberID(lhs) != localMemberID && existingMemberID(rhs) == localMemberID
                }) else { continue }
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
                let keeperID = existingMemberID(keeper)
                if keeperID == localMemberID, canonicalMemberID(payload) == localMemberID { continue }
                // A private-sync edit on a bound device may be newer than its
                // published snapshot. Keep that row and its author until publication.
                if isPreservedAuthor(keeperID) {
                    let stored = existingTimestamp(keeper), published = canonicalTimestamp(payload)
                    if stored > published || (stored == published && keeperID == localMemberID) { continue }
                }
                update(keeper, payload)
            }

            for payload in canonicalForParent where existingByKey[canonicalKey(payload)] == nil {
                insert(parent, payload)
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
            existingTimestamp: \.createdAt,
            canonicalTimestamp: \.createdAt,
            canonicalKey: { memberKey($0.memberID) },
            canonicalMemberID: \.memberID,
            localMemberID: localMemberID,
            isPreservedAuthor: isPreservedAuthor,
            context: context,
            update: { rating, payload in
                rating.update(\.memberID, to: payload.memberID)
                rating.update(\.memberName, to: payload.memberName)
                rating.update(\.stars, to: payload.stars)
                rating.update(\.createdAt, to: payload.createdAt)
            },
            insert: { submission, payload in
                let rating = Rating(
                    memberID: payload.memberID,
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
            existingTimestamp: \.createdAt,
            canonicalTimestamp: \.createdAt,
            canonicalKey: { noteKey(memberKey($0.memberID), $0.createdAt) },
            canonicalMemberID: \.memberID,
            localMemberID: localMemberID,
            isPreservedAuthor: isPreservedAuthor,
            context: context,
            update: { note, payload in
                note.update(\.memberID, to: payload.memberID)
                note.update(\.memberName, to: payload.memberName)
                note.update(\.text, to: payload.text)
            },
            insert: { submission, payload in
                let note = BookNote(
                    memberID: payload.memberID,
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
            existingTimestamp: \.updatedAt,
            canonicalTimestamp: \.updatedAt,
            canonicalKey: { memberKey($0.memberID) },
            canonicalMemberID: \.memberID,
            localMemberID: localMemberID,
            isPreservedAuthor: isPreservedAuthor,
            context: context,
            update: { vote, payload in
                vote.update(\.memberID, to: payload.memberID)
                vote.update(\.memberName, to: payload.memberName)
                vote.update(\.rankedSubmissionIDsRaw, to: payload.rankedSubmissionIDsRaw)
                vote.update(\.updatedAt, to: payload.updatedAt)
            },
            insert: { poll, payload in
                let vote = BookVote(
                    memberID: payload.memberID,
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
            existingTimestamp: \.updatedAt,
            canonicalTimestamp: \.updatedAt,
            canonicalKey: { memberKey($0.memberID) },
            canonicalMemberID: \.memberID,
            localMemberID: localMemberID,
            isPreservedAuthor: isPreservedAuthor,
            context: context,
            update: { rsvp, payload in
                rsvp.update(\.memberID, to: payload.memberID)
                rsvp.update(\.memberName, to: payload.memberName)
                rsvp.update(\.statusRaw, to: payload.statusRaw)
                rsvp.update(\.bringingNote, to: payload.bringingNote)
                rsvp.update(\.updatedAt, to: payload.updatedAt)
            },
            insert: { meeting, payload in
                let rsvp = MeetingRSVP(
                    memberID: payload.memberID,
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

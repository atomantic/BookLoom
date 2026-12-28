import Foundation
import SwiftData

@MainActor
enum MemberShareSnapshotStore {
    /// Build a per-author snapshot from the local SwiftData state. Only
    /// includes items where the local member is the author/contributor.
    /// `includeClubMeta` should be true for the club owner so they publish
    /// canonical club metadata; non-owner participants pass false.
    static func snapshot(
        from club: BookClub,
        context: ModelContext,
        authorMemberID: String,
        authorName: String,
        includeClubMeta: Bool,
        capturedAt: Date = .now,
        shareParticipantCount: Int? = nil
    ) -> MemberShareSnapshot {
        let (submissions, meetings, polls) = clubChildren(of: club, context: context)

        // Backfill stable IDs for legacy rows whose property may have been
        // migrated in as the empty string. Without this every export of a
        // poll/meeting/prompt would key on "" and collide on merge.
        backfillStableIDs(submissions: submissions, meetings: meetings, polls: polls)

        var submissionPayloads: [MemberShareSnapshot.SubmissionPayload] = []
        var ratingPayloads: [MemberShareSnapshot.RatingPayload] = []
        var notePayloads: [MemberShareSnapshot.NotePayload] = []
        var promptPayloads: [MemberShareSnapshot.PromptPayload] = []

        for submission in submissions.sorted(by: { $0.submittedAt < $1.submittedAt }) {
            if isAuthor(authorMemberID, of: submission.submittedByMemberID) {
                submissionPayloads.append(submissionPayload(submission, authorFallback: authorMemberID))
            }
            for rating in (submission.ratings ?? []) where isAuthor(authorMemberID, of: rating.memberID) {
                ratingPayloads.append(
                    MemberShareSnapshot.RatingPayload(
                        submissionSelectionID: submission.selectionID,
                        memberID: rating.memberID.trimmedOrNil ?? authorMemberID,
                        memberName: rating.memberName.trimmedOrNil ?? authorName,
                        stars: rating.stars,
                        createdAt: rating.createdAt
                    )
                )
            }
            for note in (submission.notes ?? []) where isAuthor(authorMemberID, of: note.memberID) {
                notePayloads.append(
                    MemberShareSnapshot.NotePayload(
                        submissionSelectionID: submission.selectionID,
                        memberID: note.memberID.trimmedOrNil ?? authorMemberID,
                        memberName: note.memberName.trimmedOrNil ?? authorName,
                        text: note.text,
                        createdAt: note.createdAt
                    )
                )
            }
            for prompt in (submission.discussionPrompts ?? []) where isAuthor(authorMemberID, of: prompt.createdByMemberID) {
                promptPayloads.append(
                    MemberShareSnapshot.PromptPayload(
                        promptID: prompt.promptID,
                        submissionSelectionID: submission.selectionID,
                        createdByMemberID: prompt.createdByMemberID.trimmedOrNil ?? authorMemberID,
                        question: prompt.question,
                        orderIndex: prompt.orderIndex,
                        sourceRaw: prompt.sourceRaw,
                        createdAt: prompt.createdAt,
                        isArchived: prompt.isArchived
                    )
                )
            }
        }

        var meetingPayloads: [MemberShareSnapshot.MeetingPayload] = []
        var rsvpPayloads: [MemberShareSnapshot.RSVPPayload] = []
        for meeting in meetings.sorted(by: { $0.scheduledAt < $1.scheduledAt }) {
            if isAuthor(authorMemberID, of: meeting.hostMemberID) {
                meetingPayloads.append(meetingPayload(meeting))
            }
            for rsvp in (meeting.rsvps ?? []) where isAuthor(authorMemberID, of: rsvp.memberID) {
                rsvpPayloads.append(
                    MemberShareSnapshot.RSVPPayload(
                        meetingID: meeting.meetingID,
                        memberID: rsvp.memberID.trimmedOrNil ?? authorMemberID,
                        memberName: rsvp.memberName.trimmedOrNil ?? authorName,
                        statusRaw: rsvp.statusRaw,
                        bringingNote: rsvp.bringingNote,
                        updatedAt: rsvp.updatedAt
                    )
                )
            }
        }

        var pollPayloads: [MemberShareSnapshot.PollPayload] = []
        var votePayloads: [MemberShareSnapshot.VotePayload] = []
        for poll in polls.sorted(by: { $0.createdAt < $1.createdAt }) {
            if isAuthor(authorMemberID, of: poll.createdByMemberID) {
                pollPayloads.append(
                    MemberShareSnapshot.PollPayload(
                        pollID: poll.pollID,
                        createdByMemberID: poll.createdByMemberID.trimmedOrNil ?? authorMemberID,
                        title: poll.title,
                        createdAt: poll.createdAt,
                        closesAt: poll.closesAt,
                        statusRaw: poll.statusRaw,
                        isAnonymousResults: poll.isAnonymousResults,
                        candidateIDsRaw: poll.candidateIDsRaw,
                        winnerSubmissionID: poll.winnerSubmissionID,
                        statusUpdatedAt: poll.statusUpdatedAt,
                        statusUpdatedByMemberID: poll.statusUpdatedByMemberID
                    )
                )
            }
            for vote in (poll.votes ?? []) where isAuthor(authorMemberID, of: vote.memberID) {
                votePayloads.append(
                    MemberShareSnapshot.VotePayload(
                        pollID: poll.pollID,
                        memberID: vote.memberID.trimmedOrNil ?? authorMemberID,
                        memberName: vote.memberName.trimmedOrNil ?? authorName,
                        rankedSubmissionIDsRaw: vote.rankedSubmissionIDsRaw,
                        updatedAt: vote.updatedAt
                    )
                )
            }
        }

        let adoptedNameProposal: MemberShareSnapshot.AdoptedNameProposal? = {
            guard let proposerID = club.lastAdoptedNameProposalProposerID?.trimmedOrNil,
                  let updatedAt = club.lastAdoptedNameProposalUpdatedAt else { return nil }
            return MemberShareSnapshot.AdoptedNameProposal(
                proposerMemberID: proposerID,
                updatedAt: updatedAt,
                baseNameUpdatedAt: club.lastAdoptedNameProposalBaseUpdatedAt
            )
        }()

        let clubMeta: MemberShareSnapshot.ClubMeta? = includeClubMeta
            ? MemberShareSnapshot.ClubMeta(
                name: club.name,
                createdAt: club.createdAt,
                cloudZoneName: club.cloudZoneName,
                shareParticipantCount: shareParticipantCount ?? club.shareParticipantCount,
                creatorMemberID: club.creatorMemberID.trimmedOrNil,
                adminMemberIDs: club.adminMemberIDs.sorted(),
                removedMemberIDs: club.removedMemberIDs.sorted(),
                memberIdentityBindings: club.memberIdentityBindings
                    .map { MemberShareSnapshot.MemberIdentityBinding(memberID: $0.key, cloudKitUserRecordName: $0.value) }
                    .sorted { $0.memberID < $1.memberID },
                metadataUpdatedAt: club.clubMetaUpdatedAt > .distantPast
                    ? club.clubMetaUpdatedAt
                    : club.createdAt,
                inviteURLString: nil,
                nameUpdatedAt: club.nameUpdatedAt > .distantPast ? club.nameUpdatedAt : nil,
                adoptedNameProposal: adoptedNameProposal,
                publishedWrapData: club.publishedWrapData
            )
            : nil

        let nameProposal: MemberShareSnapshot.NameProposal? = {
            guard !includeClubMeta else { return nil }
            guard club.isAdmin(memberID: authorMemberID) else { return nil }
            if let draftName = club.pendingNameProposalName?.trimmedOrNil,
               let draftUpdatedAt = club.pendingNameProposalUpdatedAt {
                guard let baseNameUpdatedAt = club.pendingNameProposalBaseUpdatedAt else { return nil }
                return MemberShareSnapshot.NameProposal(
                    name: draftName,
                    updatedAt: draftUpdatedAt,
                    proposerMemberID: authorMemberID,
                    baseNameUpdatedAt: baseNameUpdatedAt
                )
            }
            // Pre-upgrade compatibility: before the first post-upgrade owner
            // metadata merge populates `ownerPublishedNameUpdatedAt`, emit any
            // existing rename as a legacy proposal so an unpublished edit made
            // prior to upgrading is not silently dropped.
            guard club.ownerPublishedNameUpdatedAt == nil,
                  club.nameUpdatedAt > .distantPast,
                  !club.name.isEmpty else { return nil }
            return MemberShareSnapshot.NameProposal(
                name: club.name,
                updatedAt: club.nameUpdatedAt,
                proposerMemberID: authorMemberID,
                baseNameUpdatedAt: nil
            )
        }()

        let statusOverrides = club.statusOverrideLog
            .filter { isAuthor(authorMemberID, of: $0.actorMemberID) }
            .map {
                MemberShareSnapshot.StatusOverride(
                    submissionSelectionID: $0.submissionSelectionID,
                    statusRaw: $0.statusRaw,
                    pickedAt: $0.pickedAt,
                    completedAt: $0.completedAt,
                    occurredAt: $0.occurredAt
                )
            }
        let detailsOverrides = club.submissionDetailsOverrideLog
            .filter { isAuthor(authorMemberID, of: $0.actorMemberID) }
        let deletedSubmissions = club.submissionDeletionLog
            .filter { isAuthor(authorMemberID, of: $0.actorMemberID) }
        let deletedItems = club.itemDeletionLog
            .filter { isAuthor(authorMemberID, of: $0.actorMemberID) }
        let pollOverrides = club.pollOverrideLog
            .filter { isAuthor(authorMemberID, of: $0.actorMemberID) }
        let meetingOverrides = club.meetingOverrideLog
            .filter { isAuthor(authorMemberID, of: $0.actorMemberID) }

        return MemberShareSnapshot(
            capturedAt: capturedAt,
            authorMemberID: authorMemberID,
            authorName: authorName,
            clubMeta: clubMeta,
            nameProposal: nameProposal,
            submissions: submissionPayloads,
            statusOverrides: statusOverrides,
            detailsOverrides: detailsOverrides,
            deletedSubmissions: deletedSubmissions,
            deletedItems: deletedItems,
            ratings: ratingPayloads,
            notes: notePayloads,
            prompts: promptPayloads,
            polls: pollPayloads,
            pollOverrides: pollOverrides,
            votes: votePayloads,
            meetings: meetingPayloads,
            meetingOverrides: meetingOverrides,
            rsvps: rsvpPayloads
        )
    }

    // MARK: - Row authorship

    /// Authors of the club's rows that no binding has named. Such an ID belongs
    /// to a device that hasn't published yet, such as this person's other one, so
    /// a merge must keep its rows. Call this before replacing the club's bindings:
    /// the previous ones still name departed members.
    static func unlinkedAuthorIDs(
        in club: BookClub,
        context: ModelContext,
        authorizedBindings: [String: String],
        localMemberID: String
    ) -> Set<String> {
        Set(authorFields(in: club, context: context).map(\.memberID))
            .subtracting(club.memberIdentityBindings.keys)
            .subtracting(authorizedBindings.keys)
            .subtracting(club.removedMemberIDs)
            .subtracting([localMemberID])
    }

    /// A club that has never been shared holds only its owner's rows, whichever
    /// device or install wrote them. Attribute them to the sharing device so its
    /// first snapshot publishes them. Only safe before any snapshot exists:
    /// rewriting published rows makes devices delete each other's.
    static func claimRowsForFirstShare(
        of club: BookClub,
        context: ModelContext,
        ownerMemberID: String,
        save: (() throws -> Void)? = nil
    ) throws {
        // Bindings outlive Stop Sharing. The active flag also covers a share
        // that has no bindings yet, including one older than bindings.
        guard club.isOwner, !club.shareIsActive, club.memberIdentityBindings.isEmpty,
              !ownerMemberID.isEmpty else { return }
        let removed = club.removedMemberIDs
        let claimed = authorFields(in: club, context: context)
            .filter { $0.memberID != ownerMemberID && !removed.contains($0.memberID) }
        let creatorMemberID = club.creatorMemberID
        let clubMetaUpdatedAt = club.clubMetaUpdatedAt
        let claimsCreator = !creatorMemberID.isEmpty && creatorMemberID != ownerMemberID
        guard claimsCreator || !claimed.isEmpty else { return }

        for field in claimed { field.assign(ownerMemberID) }
        if claimsCreator {
            club.creatorMemberID = ownerMemberID
            club.advanceClubMetaUpdatedAt()
        }
        do {
            try (save ?? { try context.save() })()
        } catch {
            // On OS 26 a rolled-back context keeps unsaved values in memory.
            for field in claimed { field.assign(field.memberID) }
            if claimsCreator {
                club.creatorMemberID = creatorMemberID
                club.clubMetaUpdatedAt = clubMetaUpdatedAt
            }
            context.rollbackFailedSave()
            throw error
        }
    }

    /// Keeps other people's rows as history once their share has ended. Their
    /// devices drop their copies, so after a new invitation their empty (or
    /// missing) snapshots would otherwise delete the only ones left. Call when
    /// sharing stops and again before a new share is created. Doesn't save.
    static func keepFormerMemberRows(in club: BookClub, context: ModelContext, localMemberID: String) {
        guard club.isOwner else { return }
        let bindings = club.memberIdentityBindings
        // Every ID on the owner's Apple ID stays as it is. Without one to
        // recognise that account by, nobody can be told apart from the owner.
        let ownerUsers = Set([club.creatorMemberID, localMemberID].compactMap { bindings[$0] })
        guard !ownerUsers.isEmpty else { return }
        // Removed members' rows are meant to go.
        let removed = club.removedMemberIDs
        let formerIDs = Set(bindings.filter { !ownerUsers.contains($0.value) && !removed.contains($0.key) }.keys)
        guard !formerIDs.isEmpty else { return }

        let roster = club.knownMemberRoster
        var keptRoster = roster.filter { !formerIDs.contains($0.key) }
        for field in authorFields(in: club, context: context) where formerIDs.contains(field.memberID) {
            let formerID = FormerMemberID.make(field.memberID)
            field.assign(formerID)
            keptRoster[formerID] = roster[field.memberID]
        }
        if keptRoster != roster { club.knownMemberRoster = keptRoster }
    }

    private struct AuthorField {
        let memberID: String
        let assign: (String) -> Void

        init<Row: AnyObject>(_ row: Row, _ path: ReferenceWritableKeyPath<Row, String>) {
            memberID = row[keyPath: path]
            assign = { row[keyPath: path] = $0 }
        }
    }

    /// Every row a snapshot can publish that names its author.
    private static func authorFields(in club: BookClub, context: ModelContext) -> [AuthorField] {
        let (submissions, meetings, polls) = clubChildren(of: club, context: context)
        var fields: [AuthorField] = []
        for submission in submissions {
            fields.append(AuthorField(submission, \.submittedByMemberID))
            fields += (submission.ratings ?? []).map { AuthorField($0, \.memberID) }
            fields += (submission.notes ?? []).map { AuthorField($0, \.memberID) }
            fields += (submission.discussionPrompts ?? []).map { AuthorField($0, \.createdByMemberID) }
        }
        for meeting in meetings {
            fields.append(AuthorField(meeting, \.hostMemberID))
            fields += (meeting.rsvps ?? []).map { AuthorField($0, \.memberID) }
        }
        for poll in polls {
            fields.append(AuthorField(poll, \.createdByMemberID))
            fields += (poll.votes ?? []).map { AuthorField($0, \.memberID) }
        }
        // Starter prompts and some legacy rows name no one.
        return fields.filter { !$0.memberID.isEmpty }
    }

    // MARK: - Builder helpers

    private static func clubChildren(
        of club: BookClub,
        context: ModelContext
    ) -> (submissions: [BookSubmission], meetings: [ClubMeeting], polls: [SelectionPoll]) {
        let clubID = club.persistentModelID
        let submissions = fetchedClubChildren(
            predicate: #Predicate<BookSubmission> { $0.bookClub?.persistentModelID == clubID },
            fallback: club.submissions ?? [],
            context: context
        )
        let meetings = fetchedClubChildren(
            predicate: #Predicate<ClubMeeting> { $0.bookClub?.persistentModelID == clubID },
            fallback: club.meetings ?? [],
            context: context
        )
        let polls = fetchedClubChildren(
            predicate: #Predicate<SelectionPoll> { $0.bookClub?.persistentModelID == clubID },
            fallback: club.selectionPolls ?? [],
            context: context
        )
        return (submissions, meetings, polls)
    }

    private static func submissionPayload(_ submission: BookSubmission, authorFallback: String) -> MemberShareSnapshot.SubmissionPayload {
        MemberShareSnapshot.SubmissionPayload(
            selectionID: submission.selectionID,
            title: submission.title,
            author: submission.author,
            isbn: submission.isbn,
            submittedBy: submission.submittedBy,
            submittedByMemberID: submission.submittedByMemberID.trimmedOrNil ?? authorFallback,
            submittedAt: submission.submittedAt,
            initialStatusRaw: submission.statusRaw,
            initialPickedAt: submission.pickedAt,
            initialCompletedAt: submission.completedAt,
            bookDescription: submission.bookDescription,
            publishedYear: submission.publishedYear,
            coverURL: submission.coverURL,
            externalProvider: submission.externalProvider,
            externalID: submission.externalID
        )
    }

    private static func meetingPayload(_ meeting: ClubMeeting) -> MemberShareSnapshot.MeetingPayload {
        MemberShareSnapshot.MeetingPayload(
            meetingID: meeting.meetingID,
            title: meeting.title,
            scheduledAt: meeting.scheduledAt,
            hostName: meeting.hostName,
            hostMemberID: meeting.hostMemberID,
            location: meeting.location,
            meetingURL: meeting.meetingURL,
            reminderOffsetsRaw: meeting.reminderOffsetsRaw,
            agenda: meeting.agenda,
            createdAt: meeting.createdAt,
            completedAt: meeting.completedAt,
            submissionSelectionID: meeting.bookSubmission?.selectionID,
            detailsUpdatedAt: meeting.detailsUpdatedAt,
            detailsUpdatedByMemberID: meeting.detailsUpdatedByMemberID,
            completionUpdatedAt: meeting.completionUpdatedAt,
            completionUpdatedByMemberID: meeting.completionUpdatedByMemberID
        )
    }

    private static func backfillStableIDs(
        submissions: [BookSubmission],
        meetings: [ClubMeeting],
        polls: [SelectionPoll]
    ) {
        for submission in submissions {
            if submission.selectionID.isEmpty {
                submission.selectionID = UUID().uuidString
            }
            for prompt in submission.discussionPrompts ?? [] where prompt.promptID.isEmpty {
                prompt.promptID = UUID().uuidString
            }
        }
        for meeting in meetings where meeting.meetingID.isEmpty {
            meeting.meetingID = UUID().uuidString
        }
        for poll in polls where poll.pollID.isEmpty {
            poll.pollID = UUID().uuidString
        }
    }

    /// Works around a SwiftData faulting case where `club.<children>` returns
    /// an empty array immediately after a CloudKit-driven merge even though
    /// the rows are present in the store. We fetch the child rows scoped to
    /// this club via `predicate` (so SQLite filters server-side rather than
    /// loading every row) and fall back to the relationship array if the fetch
    /// fails or comes back empty — the fallback is the documented faulting
    /// workaround, not error-swallowing, so a failed read here degrades to the
    /// in-memory relationship rather than aborting snapshot capture.
    private static func fetchedClubChildren<T: PersistentModel>(
        predicate: Predicate<T>,
        fallback: [T],
        context: ModelContext
    ) -> [T] {
        guard let fetched = try? context.fetch(FetchDescriptor<T>(predicate: predicate)) else {
            return fallback
        }
        // A successful empty fetch rules out previously persisted children.
        // Keep transient children for snapshots built before their first save.
        return fetched.isEmpty ? fallback.filter { $0.persistentModelID.storeIdentifier == nil } : fetched
    }

    // MARK: - Shared helpers

    static func isAuthor(_ localMemberID: String, of recordedMemberID: String) -> Bool {
        guard !localMemberID.isEmpty else { return false }
        return recordedMemberID == localMemberID
    }
}

import Foundation

/// Status overrides are recorded out-of-band (a small in-memory log on the
/// club) when a user picks/completes/moves-back a book. They are flushed into
/// the local member's published snapshot on each save and persisted across
/// app launches via UserDefaults so unsynced overrides survive a restart.
struct StatusOverrideEntry: Codable, Equatable {
    let submissionSelectionID: String
    let statusRaw: String
    let pickedAt: Date?
    let completedAt: Date?
    let occurredAt: Date
    let actorMemberID: String
}

typealias SubmissionDetailsOverrideEntry = MemberShareSnapshot.SubmissionDetailsOverride
typealias SubmissionDeletionEntry = MemberShareSnapshot.SubmissionDeletion
typealias ItemDeletionEntry = MemberShareSnapshot.ItemDeletion
typealias PollOverrideEntry = MemberShareSnapshot.PollOverride
typealias MeetingOverrideEntry = MemberShareSnapshot.MeetingOverride

struct OverrideRevision: Equatable, Comparable, Sendable {
    let updatedAt: Date
    let actorMemberID: String

    static func bounded(_ updatedAt: Date?, actorMemberID: String, through limit: Date) -> Self? {
        guard let updatedAt, updatedAt <= limit else { return nil }
        return Self(updatedAt: updatedAt, actorMemberID: actorMemberID)
    }

    /// Unversioned values sort before any revision. Compare fields only when revisions match.
    static func precedes(_ lhs: Self?, _ rhs: Self?, by valuesPrecede: @autoclosure () -> Bool) -> Bool {
        if lhs == rhs { return valuesPrecede() }
        guard let rhs else { return false }
        return lhs.map { $0 < rhs } ?? true
    }

    static func < (lhs: OverrideRevision, rhs: OverrideRevision) -> Bool {
        if lhs.updatedAt != rhs.updatedAt {
            return lhs.updatedAt < rhs.updatedAt
        }
        return lhs.actorMemberID < rhs.actorMemberID
    }
}

func optionalDateSortKey(_ date: Date?) -> TimeInterval {
    date?.timeIntervalSinceReferenceDate ?? -Double.infinity
}

extension BookClub {
    /// Local cache of status overrides that have not yet durably converged in
    /// remote snapshots. Backed by UserDefaults keyed on the cloud zone so the
    /// log survives app restarts.
    var statusOverrideLog: [StatusOverrideEntry] {
        StatusOverrideStore.entries(forZone: cloudZoneName)
    }

    var submissionDetailsOverrideLog: [SubmissionDetailsOverrideEntry] {
        SubmissionDetailsOverrideStore.entries(forZone: cloudZoneName)
    }

    var submissionDeletionLog: [SubmissionDeletionEntry] {
        SubmissionDeletionStore.entries(forZone: cloudZoneName)
    }

    /// Kept for as long as the club is on this device: another device of the
    /// creator may publish the deleted item again at any later time.
    var itemDeletionLog: [ItemDeletionEntry] {
        ItemDeletionStore.entries(forZone: cloudZoneName)
    }

    var pollOverrideLog: [PollOverrideEntry] {
        PollOverrideStore.entries(forZone: cloudZoneName)
    }

    var meetingOverrideLog: [MeetingOverrideEntry] {
        MeetingOverrideStore.entries(forZone: cloudZoneName)
    }

    func recordStatusOverride(_ entry: StatusOverrideEntry) {
        StatusOverrideStore.append(entry, forZone: cloudZoneName)
    }

    func recordSubmissionDetailsOverride(_ entry: SubmissionDetailsOverrideEntry) {
        SubmissionDetailsOverrideStore.append(entry, forZone: cloudZoneName)
    }

    func recordSubmissionDeletion(_ entry: SubmissionDeletionEntry) {
        SubmissionDeletionStore.append(entry, forZone: cloudZoneName)
    }

    func recordItemDeletion(_ entry: ItemDeletionEntry) {
        ItemDeletionStore.append(entry, forZone: cloudZoneName)
    }

    func recordPollOverride(_ entry: PollOverrideEntry) {
        PollOverrideStore.append(entry, forZone: cloudZoneName)
    }

    func recordMeetingOverride(_ entry: MeetingOverrideEntry) {
        MeetingOverrideStore.append(entry, forZone: cloudZoneName)
    }

    /// Reconciles local override caches against remote snapshots: carries
    /// forward any newer overrides from the local member's own remote snapshot
    /// (e.g., published by another device using the same member ID), and when
    /// `allowPruning` is true (all bound participants accounted for), prunes
    /// entries whose remote state has durably converged or been superseded.
    /// Callers must pass only remote snapshots — never the local unpublished
    /// overlay.
    func reconcileConvergedOverrides(
        remoteSnapshots: [MemberShareSnapshot],
        localSnapshot: MemberShareSnapshot?,
        preservedLocalSubmissionIDs: Set<String> = [],
        localMemberID: String,
        allowPruning: Bool,
        maxRevisionDate: Date
    ) {
        guard !cloudZoneName.isEmpty, !remoteSnapshots.isEmpty else { return }
        let localRemoteSnapshots = localMemberID.isEmpty
            ? []
            : remoteSnapshots.filter { $0.authorMemberID == localMemberID }
        let hasLocalOverrides = !statusOverrideLog.isEmpty
            || !submissionDetailsOverrideLog.isEmpty
            || !submissionDeletionLog.isEmpty
        let hasLocalRemoteOverrides = localRemoteSnapshots.contains { snapshot in
            !snapshot.statusOverrides.isEmpty
                || !(snapshot.detailsOverrides ?? []).isEmpty
                || !(snapshot.deletedSubmissions ?? []).isEmpty
        }
        guard hasLocalOverrides || hasLocalRemoteOverrides else { return }

        let localSubmissionIDs = Set((localSnapshot?.submissions ?? []).map(\.selectionID))
            .union(preservedLocalSubmissionIDs)
        let convergence = allowPruning
            ? RemoteOverrideConvergence(
                remoteSnapshots: remoteSnapshots,
                localSubmissionIDs: localSubmissionIDs,
                maxRevisionDate: maxRevisionDate
            )
            : nil
        if !localRemoteSnapshots.isEmpty {
            adoptUnconvergedLocalRemoteOverrides(
                from: localRemoteSnapshots,
                localMemberID: localMemberID,
                convergence: convergence,
                maxRevisionDate: maxRevisionDate
            )
        }
        guard let convergence else { return }
        StatusOverrideStore.pruneEntries(forZone: cloudZoneName) { convergence.shouldPrune($0) }
        SubmissionDetailsOverrideStore.pruneEntries(forZone: cloudZoneName) { convergence.shouldPrune($0) }
        SubmissionDeletionStore.pruneEntries(forZone: cloudZoneName) { convergence.shouldPrune($0) }
    }

    private func adoptUnconvergedLocalRemoteOverrides(
        from localRemoteSnapshots: [MemberShareSnapshot],
        localMemberID: String,
        convergence: RemoteOverrideConvergence?,
        maxRevisionDate: Date
    ) {
        adoptLatestRemoteOverrides(
            localEntries: statusOverrideLog,
            remoteItems: localRemoteSnapshots.flatMap(\.statusOverrides).filter { $0.occurredAt <= maxRevisionDate },
            localSelectionID: \.submissionSelectionID,
            localActorMemberID: \.actorMemberID,
            localTimestamp: \.occurredAt,
            remoteSelectionID: \.submissionSelectionID,
            remoteTimestamp: \.occurredAt,
            localMemberID: localMemberID,
            makeEntry: {
                StatusOverrideEntry(
                    submissionSelectionID: $0.submissionSelectionID,
                    statusRaw: $0.statusRaw,
                    pickedAt: $0.pickedAt,
                    completedAt: $0.completedAt,
                    occurredAt: $0.occurredAt,
                    actorMemberID: localMemberID
                )
            },
            shouldPrune: { convergence?.shouldPrune($0) ?? false },
            append: { StatusOverrideStore.append($0, forZone: cloudZoneName) }
        )

        adoptLatestRemoteOverrides(
            localEntries: submissionDetailsOverrideLog,
            remoteItems: localRemoteSnapshots.flatMap { $0.detailsOverrides ?? [] }
                .filter { $0.actorMemberID == localMemberID && $0.updatedAt <= maxRevisionDate },
            localSelectionID: \.submissionSelectionID,
            localActorMemberID: \.actorMemberID,
            localTimestamp: \.updatedAt,
            remoteSelectionID: \.submissionSelectionID,
            remoteTimestamp: \.updatedAt,
            localMemberID: localMemberID,
            makeEntry: { $0 },
            shouldPrune: { convergence?.shouldPrune($0) ?? false },
            append: { SubmissionDetailsOverrideStore.append($0, forZone: cloudZoneName) }
        )

        adoptLatestRemoteOverrides(
            localEntries: submissionDeletionLog,
            remoteItems: localRemoteSnapshots.flatMap { $0.deletedSubmissions ?? [] }
                .filter { $0.actorMemberID == localMemberID },
            localSelectionID: \.submissionSelectionID,
            localActorMemberID: \.actorMemberID,
            localTimestamp: \.deletedAt,
            remoteSelectionID: \.submissionSelectionID,
            remoteTimestamp: \.deletedAt,
            localMemberID: localMemberID,
            makeEntry: { $0 },
            shouldPrune: { convergence?.shouldPrune($0) ?? false },
            append: { SubmissionDeletionStore.append($0, forZone: cloudZoneName) }
        )
    }

    private func adoptLatestRemoteOverrides<Remote, Entry>(
        localEntries: [Entry],
        remoteItems: [Remote],
        localSelectionID: (Entry) -> String,
        localActorMemberID: (Entry) -> String,
        localTimestamp: (Entry) -> Date,
        remoteSelectionID: (Remote) -> String,
        remoteTimestamp: (Remote) -> Date,
        localMemberID: String,
        makeEntry: (Remote) -> Entry,
        shouldPrune: (Entry) -> Bool,
        append: (Entry) -> Void
    ) {
        let existingByID = Dictionary(
            localEntries
                .filter { localActorMemberID($0) == localMemberID }
                .map { (localSelectionID($0), $0) },
            uniquingKeysWith: { lhs, rhs in localTimestamp(rhs) > localTimestamp(lhs) ? rhs : lhs }
        )
        var latestRemoteByID: [String: Remote] = [:]
        for item in remoteItems {
            let selectionID = remoteSelectionID(item)
            if let existing = latestRemoteByID[selectionID],
               remoteTimestamp(existing) >= remoteTimestamp(item) {
                continue
            }
            latestRemoteByID[selectionID] = item
        }
        for (selectionID, item) in latestRemoteByID {
            if let existing = existingByID[selectionID],
               localTimestamp(existing) >= remoteTimestamp(item) {
                continue
            }
            let candidate = makeEntry(item)
            if !shouldPrune(candidate) {
                append(candidate)
            }
        }
    }

    /// Resolves the authoritative revision for a canonical `PollPayload`,
    /// preserving the original `statusUpdatedByMemberID` when backed by an
    /// authenticated remote `PollOverride` at the same timestamp and values so
    /// canonical echoes do not alter equal-timestamp tie-breaking.
    static func canonicalPollRevision(
        for canonical: MemberShareSnapshot.PollPayload,
        remoteOverrides: [MemberShareSnapshot.PollOverride],
        maxRevisionDate: Date = .distantFuture
    ) -> OverrideRevision? {
        guard isValidPollState(
            statusRaw: canonical.statusRaw,
            winnerSubmissionID: canonical.winnerSubmissionID,
            candidateIDsRaw: canonical.candidateIDsRaw
        ) else { return nil }
        return resolvedCanonicalRevision(
            at: canonical.statusUpdatedAt,
            claimedActor: canonical.statusUpdatedByMemberID,
            canonicalAuthor: canonical.createdByMemberID,
            maxRevisionDate: maxRevisionDate
        ) { actor, date in
            remoteOverrides.contains {
                $0.actorMemberID == actor
                    && $0.updatedAt <= maxRevisionDate
                    && overrideDatesMatch($0.updatedAt, date)
                    && $0.statusRaw == canonical.statusRaw
                    && $0.winnerSubmissionID == canonical.winnerSubmissionID
            }
        }
    }

    static func canonicalMeetingDetailsRevision(
        for canonical: MemberShareSnapshot.MeetingPayload,
        remoteOverrides: [MemberShareSnapshot.MeetingOverride],
        maxRevisionDate: Date = .distantFuture
    ) -> OverrideRevision? {
        resolvedCanonicalRevision(
            at: canonical.detailsUpdatedAt,
            claimedActor: canonical.detailsUpdatedByMemberID,
            canonicalAuthor: canonical.hostMemberID,
            maxRevisionDate: maxRevisionDate
        ) { actor, date in
            remoteOverrides.contains { override in
                guard override.actorMemberID == actor,
                      let at = override.effectiveDetailsUpdatedAt,
                      at <= maxRevisionDate,
                      overrideDatesMatch(at, date) else { return false }
                return meetingDetailsTieBreaker(canonical).matchesForConvergence(meetingDetailsTieBreaker(override))
            }
        }
    }

    static func canonicalMeetingCompletionRevision(
        for canonical: MemberShareSnapshot.MeetingPayload,
        remoteOverrides: [MemberShareSnapshot.MeetingOverride],
        maxRevisionDate: Date = .distantFuture
    ) -> OverrideRevision? {
        resolvedCanonicalRevision(
            at: canonical.completionUpdatedAt,
            claimedActor: canonical.completionUpdatedByMemberID,
            canonicalAuthor: canonical.hostMemberID,
            maxRevisionDate: maxRevisionDate
        ) { actor, date in
            remoteOverrides.contains { override in
                guard override.actorMemberID == actor,
                      let at = override.effectiveCompletionUpdatedAt,
                      at <= maxRevisionDate,
                      overrideDatesMatch(at, date) else { return false }
                return overrideDatesMatch(canonical.completedAt, override.completedAt)
            }
        }
    }

    private static func resolvedCanonicalRevision(
        at updatedAt: Date?,
        claimedActor: String?,
        canonicalAuthor: String,
        maxRevisionDate: Date,
        hasRemoteEvidence: (String, Date) -> Bool
    ) -> OverrideRevision? {
        guard let updatedAt, updatedAt <= maxRevisionDate else { return nil }
        // A lower-sorting actor cannot inflate the canonical author's revision.
        // A higher-sorting actor needs corroboration from an authenticated override.
        if let claimedActor, !claimedActor.isEmpty, claimedActor != canonicalAuthor,
           claimedActor < canonicalAuthor || hasRemoteEvidence(claimedActor, updatedAt) {
            return OverrideRevision(updatedAt: updatedAt, actorMemberID: claimedActor)
        }
        return OverrideRevision(updatedAt: updatedAt, actorMemberID: canonicalAuthor)
    }

    /// Carries forward any newer unconverged poll and meeting overrides from
    /// the local member's own remote snapshots (e.g. published by a second
    /// device using the same member ID) so the next snapshot export does not
    /// drop them before the creator/host converges.
    func adoptUnconvergedLocalRemotePollAndMeetingOverrides(
        from remoteSnapshots: [MemberShareSnapshot],
        localMemberID: String,
        canonicalPolls: [String: MemberShareSnapshot.PollPayload],
        remotePollOverridesByID: [String: [MemberShareSnapshot.PollOverride]],
        canonicalMeetings: [String: MemberShareSnapshot.MeetingPayload],
        remoteMeetingOverridesByID: [String: [MemberShareSnapshot.MeetingOverride]],
        maxRevisionDate: Date = .distantFuture
    ) {
        guard !cloudZoneName.isEmpty, !localMemberID.isEmpty else { return }
        let localRemoteSnapshots = remoteSnapshots.filter { $0.authorMemberID == localMemberID }
        guard !localRemoteSnapshots.isEmpty else { return }

        adoptUnconvergedPollOverrides(
            from: localRemoteSnapshots, localMemberID: localMemberID, canonicalPolls: canonicalPolls,
            remoteOverridesByID: remotePollOverridesByID, maxRevisionDate: maxRevisionDate
        )
        adoptUnconvergedMeetingOverrides(
            from: localRemoteSnapshots, localMemberID: localMemberID, canonicalMeetings: canonicalMeetings,
            remoteOverridesByID: remoteMeetingOverridesByID, maxRevisionDate: maxRevisionDate
        )
    }

    private func adoptUnconvergedPollOverrides(
        from localRemoteSnapshots: [MemberShareSnapshot],
        localMemberID: String,
        canonicalPolls: [String: MemberShareSnapshot.PollPayload],
        remoteOverridesByID: [String: [MemberShareSnapshot.PollOverride]],
        maxRevisionDate: Date
    ) {
        let localPollsByID = Dictionary(
            pollOverrideLog
                .filter { $0.actorMemberID == localMemberID }
                .map { ($0.pollID, $0) },
            uniquingKeysWith: { lhs, rhs in rhs.updatedAt > lhs.updatedAt ? rhs : lhs }
        )
        var latestRemotePollsByID: [String: MemberShareSnapshot.PollOverride] = [:]
        for snapshot in localRemoteSnapshots {
            for override in snapshot.pollOverrides ?? [] where override.actorMemberID == localMemberID {
                guard override.updatedAt <= maxRevisionDate,
                      let canonical = canonicalPolls[override.pollID],
                      Self.isValidPollState(
                          statusRaw: override.statusRaw,
                          winnerSubmissionID: override.winnerSubmissionID,
                          candidateIDsRaw: canonical.candidateIDsRaw
                      ) else { continue }
                if let existing = latestRemotePollsByID[override.pollID],
                   !OverrideRevision.precedes(
                       OverrideRevision(updatedAt: existing.updatedAt, actorMemberID: localMemberID),
                       OverrideRevision(updatedAt: override.updatedAt, actorMemberID: localMemberID),
                       by: Self.pollValueKey(statusRaw: existing.statusRaw, winnerSubmissionID: existing.winnerSubmissionID)
                           < Self.pollValueKey(statusRaw: override.statusRaw, winnerSubmissionID: override.winnerSubmissionID)
                   ) {
                    continue
                }
                latestRemotePollsByID[override.pollID] = override
            }
        }
        for (pollID, remote) in latestRemotePollsByID {
            if let local = localPollsByID[pollID],
               !OverrideRevision.precedes(
                   OverrideRevision(updatedAt: local.updatedAt, actorMemberID: localMemberID),
                   OverrideRevision(updatedAt: remote.updatedAt, actorMemberID: localMemberID),
                   by: Self.pollValueKey(statusRaw: local.statusRaw, winnerSubmissionID: local.winnerSubmissionID)
                       < Self.pollValueKey(statusRaw: remote.statusRaw, winnerSubmissionID: remote.winnerSubmissionID)
               ) {
                continue
            }
            if !shouldPrunePollOverride(
                remote,
                canonicalPolls: canonicalPolls,
                remoteOverridesByID: remoteOverridesByID,
                maxRevisionDate: maxRevisionDate
            ) {
                recordPollOverride(remote)
            }
        }

    }

    /// Retain details and completion revisions independently.
    private func adoptUnconvergedMeetingOverrides(
        from localRemoteSnapshots: [MemberShareSnapshot],
        localMemberID: String,
        canonicalMeetings: [String: MemberShareSnapshot.MeetingPayload],
        remoteOverridesByID: [String: [MemberShareSnapshot.MeetingOverride]],
        maxRevisionDate: Date
    ) {
        let localMeetingsByID = Dictionary(
            meetingOverrideLog
                .filter { $0.actorMemberID == localMemberID }
                .map { ($0.meetingID, $0) },
            uniquingKeysWith: { lhs, rhs in rhs.updatedAt > lhs.updatedAt ? rhs : lhs }
        )
        var remoteDetailsByID: [String: (MemberShareSnapshot.MeetingOverride, Date)] = [:]
        var remoteCompletionByID: [String: (MemberShareSnapshot.MeetingOverride, Date)] = [:]
        for snapshot in localRemoteSnapshots {
            for override in snapshot.meetingOverrides ?? [] where override.actorMemberID == localMemberID {
                if let detailsAt = override.effectiveDetailsUpdatedAt, detailsAt <= maxRevisionDate {
                    let shouldTake: Bool = {
                        guard let existing = remoteDetailsByID[override.meetingID] else { return true }
                        return OverrideRevision.precedes(
                            OverrideRevision(updatedAt: existing.1, actorMemberID: localMemberID),
                            OverrideRevision(updatedAt: detailsAt, actorMemberID: localMemberID),
                            by: Self.meetingDetailsTieBreaker(existing.0) < Self.meetingDetailsTieBreaker(override)
                        )
                    }()
                    if shouldTake {
                        remoteDetailsByID[override.meetingID] = (override, detailsAt)
                    }
                }
                if let completionAt = override.effectiveCompletionUpdatedAt, completionAt <= maxRevisionDate {
                    let shouldTake: Bool = {
                        guard let existing = remoteCompletionByID[override.meetingID] else { return true }
                        return OverrideRevision.precedes(
                            OverrideRevision(updatedAt: existing.1, actorMemberID: localMemberID),
                            OverrideRevision(updatedAt: completionAt, actorMemberID: localMemberID),
                            by: optionalDateSortKey(existing.0.completedAt) < optionalDateSortKey(override.completedAt)
                        )
                    }()
                    if shouldTake {
                        remoteCompletionByID[override.meetingID] = (override, completionAt)
                    }
                }
            }
        }
        let meetingIDs = Set(remoteDetailsByID.keys).union(remoteCompletionByID.keys)
        for meetingID in meetingIDs {
            let local = localMeetingsByID[meetingID]
            let localDetailsAt = local?.effectiveDetailsUpdatedAt
            let localCompletionAt = local?.effectiveCompletionUpdatedAt
            let remoteDetails = remoteDetailsByID[meetingID]
            let remoteCompletion = remoteCompletionByID[meetingID]

            let takeRemoteDetails = remoteDetails.map { rd in
                guard let localDetailsAt, let local else { return true }
                return OverrideRevision.precedes(
                    OverrideRevision(updatedAt: localDetailsAt, actorMemberID: localMemberID),
                    OverrideRevision(updatedAt: rd.1, actorMemberID: localMemberID),
                    by: Self.meetingDetailsTieBreaker(local) < Self.meetingDetailsTieBreaker(rd.0)
                )
            } ?? false
            let takeRemoteCompletion = remoteCompletion.map { rc in
                guard let localCompletionAt, let local else { return true }
                return OverrideRevision.precedes(
                    OverrideRevision(updatedAt: localCompletionAt, actorMemberID: localMemberID),
                    OverrideRevision(updatedAt: rc.1, actorMemberID: localMemberID),
                    by: optionalDateSortKey(local.completedAt) < optionalDateSortKey(rc.0.completedAt)
                )
            } ?? false
            guard takeRemoteDetails || takeRemoteCompletion else { continue }

            let detailsSource = takeRemoteDetails ? remoteDetails?.0 : nil
            let finalDetailsAt = takeRemoteDetails ? remoteDetails?.1 : localDetailsAt
            let finalCompletionAt = takeRemoteCompletion ? remoteCompletion?.1 : localCompletionAt
            let finalCompletedAt = takeRemoteCompletion ? remoteCompletion?.0.completedAt : local?.completedAt
            guard let base = detailsSource ?? local ?? remoteCompletion?.0 else { continue }
            let candidate = MeetingOverrideEntry(
                meetingID: meetingID,
                title: base.title,
                scheduledAt: base.scheduledAt,
                hostName: base.hostName,
                location: base.location,
                meetingURL: base.meetingURL,
                reminderOffsetsRaw: ClubMeeting.sanitizedReminderOffsetsRaw(base.reminderOffsetsRaw),
                agenda: base.agenda,
                completedAt: finalCompletedAt,
                updatedAt: max(finalDetailsAt ?? .distantPast, finalCompletionAt ?? .distantPast),
                actorMemberID: localMemberID,
                detailsUpdatedAt: finalDetailsAt,
                completionUpdatedAt: finalCompletionAt
            )
            if !shouldPruneMeetingOverride(
                candidate,
                canonicalMeetings: canonicalMeetings,
                remoteOverridesByID: remoteOverridesByID,
                maxRevisionDate: maxRevisionDate
            ) {
                recordMeetingOverride(candidate)
            }
        }
    }

    private func shouldPrunePollOverride(
        _ entry: PollOverrideEntry,
        canonicalPolls: [String: MemberShareSnapshot.PollPayload],
        remoteOverridesByID: [String: [MemberShareSnapshot.PollOverride]],
        allowPruning: Bool = false,
        localPollIDs: Set<String> = [],
        maxRevisionDate: Date
    ) -> Bool {
        let entryRevision = OverrideRevision(updatedAt: entry.updatedAt, actorMemberID: entry.actorMemberID)
        let allRemote = remoteOverridesByID[entry.pollID] ?? []
        let otherRemoteOverrides = allRemote
            .filter { $0.actorMemberID != entry.actorMemberID && $0.updatedAt <= maxRevisionDate }
        if otherRemoteOverrides.contains(where: {
            OverrideRevision(updatedAt: $0.updatedAt, actorMemberID: $0.actorMemberID) > entryRevision
        }) {
            return true
        }
        guard let canonical = canonicalPolls[entry.pollID] else {
            return allowPruning && !localPollIDs.contains(entry.pollID)
        }
        guard let canonicalRevision = Self.canonicalPollRevision(
            for: canonical,
            remoteOverrides: allRemote,
            maxRevisionDate: maxRevisionDate
        ) else {
            return false
        }
        let valuesMatch = canonical.statusRaw == entry.statusRaw
            && canonical.winnerSubmissionID == entry.winnerSubmissionID
        if canonicalRevision > entryRevision {
            return true
        }
        return canonicalRevision == entryRevision && valuesMatch
    }

    private func shouldPruneMeetingOverride(
        _ entry: MeetingOverrideEntry,
        canonicalMeetings: [String: MemberShareSnapshot.MeetingPayload],
        remoteOverridesByID: [String: [MemberShareSnapshot.MeetingOverride]],
        allowPruning: Bool = false,
        localMeetingIDs: Set<String> = [],
        maxRevisionDate: Date
    ) -> Bool {
        let canonical = canonicalMeetings[entry.meetingID]
        if canonical == nil, allowPruning, !localMeetingIDs.contains(entry.meetingID) {
            return true
        }
        let allRemote = remoteOverridesByID[entry.meetingID] ?? []
        let otherRemoteOverrides = allRemote.filter { $0.actorMemberID != entry.actorMemberID }

        let detailsConverged = isMeetingChannelConverged(
            entryDate: entry.effectiveDetailsUpdatedAt,
            actorMemberID: entry.actorMemberID,
            otherRemoteOverrides: otherRemoteOverrides,
            remoteDate: \.effectiveDetailsUpdatedAt,
            maxRevisionDate: maxRevisionDate,
            canonicalRevision: canonical.flatMap {
                Self.canonicalMeetingDetailsRevision(for: $0, remoteOverrides: allRemote, maxRevisionDate: maxRevisionDate)
            },
            valuesMatch: canonical.map {
                Self.meetingDetailsTieBreaker($0).matchesForConvergence(Self.meetingDetailsTieBreaker(entry))
            } ?? false
        )
        let completionConverged = isMeetingChannelConverged(
            entryDate: entry.effectiveCompletionUpdatedAt,
            actorMemberID: entry.actorMemberID,
            otherRemoteOverrides: otherRemoteOverrides,
            remoteDate: \.effectiveCompletionUpdatedAt,
            maxRevisionDate: maxRevisionDate,
            canonicalRevision: canonical.flatMap {
                Self.canonicalMeetingCompletionRevision(for: $0, remoteOverrides: allRemote, maxRevisionDate: maxRevisionDate)
            },
            valuesMatch: canonical.map { Self.overrideDatesMatch($0.completedAt, entry.completedAt) } ?? false
        )
        return detailsConverged && completionConverged
    }

    private func isMeetingChannelConverged(
        entryDate: Date?,
        actorMemberID: String,
        otherRemoteOverrides: [MemberShareSnapshot.MeetingOverride],
        remoteDate: (MemberShareSnapshot.MeetingOverride) -> Date?,
        maxRevisionDate: Date,
        canonicalRevision: @autoclosure () -> OverrideRevision?,
        valuesMatch: @autoclosure () -> Bool
    ) -> Bool {
        guard let entryDate else { return true }
        let entryRevision = OverrideRevision(updatedAt: entryDate, actorMemberID: actorMemberID)
        if otherRemoteOverrides.contains(where: {
            guard let revision = OverrideRevision.bounded(
                remoteDate($0), actorMemberID: $0.actorMemberID, through: maxRevisionDate
            ) else { return false }
            return revision > entryRevision
        }) {
            return true
        }
        guard let canonicalRevision = canonicalRevision() else { return false }
        return canonicalRevision > entryRevision || (canonicalRevision == entryRevision && valuesMatch())
    }

    func pruneConvergedPollOverrides(
        canonicalPolls: [String: MemberShareSnapshot.PollPayload],
        remoteOverridesByID: [String: [MemberShareSnapshot.PollOverride]],
        allowPruning: Bool,
        localPollIDs: Set<String>,
        maxRevisionDate: Date = .distantFuture
    ) {
        PollOverrideStore.pruneEntries(forZone: cloudZoneName) { entry in
            shouldPrunePollOverride(
                entry,
                canonicalPolls: canonicalPolls,
                remoteOverridesByID: remoteOverridesByID,
                allowPruning: allowPruning,
                localPollIDs: localPollIDs,
                maxRevisionDate: maxRevisionDate
            )
        }
    }

    func pruneConvergedMeetingOverrides(
        canonicalMeetings: [String: MemberShareSnapshot.MeetingPayload],
        remoteOverridesByID: [String: [MemberShareSnapshot.MeetingOverride]],
        allowPruning: Bool,
        localMeetingIDs: Set<String>,
        maxRevisionDate: Date = .distantFuture
    ) {
        MeetingOverrideStore.pruneEntries(forZone: cloudZoneName) { entry in
            shouldPruneMeetingOverride(
                entry,
                canonicalMeetings: canonicalMeetings,
                remoteOverridesByID: remoteOverridesByID,
                allowPruning: allowPruning,
                localMeetingIDs: localMeetingIDs,
                maxRevisionDate: maxRevisionDate
            )
        }
    }

    struct MeetingDetailsSortKey: Equatable, Comparable {
        let title: String
        let scheduledAt: TimeInterval
        let hostName: String
        let location: String
        let meetingURL: String
        let reminderOffsetsRaw: String
        let agenda: String

        func matchesForConvergence(_ other: Self) -> Bool {
            title == other.title
                && abs(scheduledAt - other.scheduledAt) < 0.001
                && hostName == other.hostName
                && location == other.location
                && meetingURL == other.meetingURL
                && reminderOffsetsRaw == other.reminderOffsetsRaw
                && agenda == other.agenda
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.title != rhs.title { return lhs.title < rhs.title }
            if lhs.scheduledAt != rhs.scheduledAt { return lhs.scheduledAt < rhs.scheduledAt }
            if lhs.hostName != rhs.hostName { return lhs.hostName < rhs.hostName }
            if lhs.location != rhs.location { return lhs.location < rhs.location }
            if lhs.meetingURL != rhs.meetingURL { return lhs.meetingURL < rhs.meetingURL }
            if lhs.reminderOffsetsRaw != rhs.reminderOffsetsRaw { return lhs.reminderOffsetsRaw < rhs.reminderOffsetsRaw }
            return lhs.agenda < rhs.agenda
        }
    }

    static func pollValueKey(statusRaw: String, winnerSubmissionID: String) -> (String, String) {
        (statusRaw, winnerSubmissionID)
    }

    static func meetingDetailsTieBreaker(_ payload: MemberShareSnapshot.MeetingPayload) -> MeetingDetailsSortKey {
        MeetingDetailsSortKey(
            title: payload.title,
            scheduledAt: payload.scheduledAt.timeIntervalSinceReferenceDate,
            hostName: payload.hostName,
            location: payload.location,
            meetingURL: ClubMeeting.sanitizedMeetingURLString(payload.meetingURL),
            reminderOffsetsRaw: ClubMeeting.sanitizedReminderOffsetsRaw(payload.reminderOffsetsRaw),
            agenda: payload.agenda
        )
    }

    static func meetingDetailsTieBreaker(_ override: MemberShareSnapshot.MeetingOverride) -> MeetingDetailsSortKey {
        MeetingDetailsSortKey(
            title: override.title,
            scheduledAt: override.scheduledAt.timeIntervalSinceReferenceDate,
            hostName: override.hostName,
            location: override.location,
            meetingURL: ClubMeeting.sanitizedMeetingURLString(override.meetingURL),
            reminderOffsetsRaw: ClubMeeting.sanitizedReminderOffsetsRaw(override.reminderOffsetsRaw),
            agenda: override.agenda
        )
    }

    static func meetingDetailsTieBreaker(_ meeting: ClubMeeting) -> MeetingDetailsSortKey {
        MeetingDetailsSortKey(
            title: meeting.title,
            scheduledAt: meeting.scheduledAt.timeIntervalSinceReferenceDate,
            hostName: meeting.hostName,
            location: meeting.location,
            meetingURL: ClubMeeting.sanitizedMeetingURLString(meeting.meetingURL),
            reminderOffsetsRaw: ClubMeeting.sanitizedReminderOffsetsRaw(meeting.reminderOffsetsRaw),
            agenda: meeting.agenda
        )
    }

    static func isValidPollState(
        statusRaw: String,
        winnerSubmissionID: String,
        candidateIDsRaw: String
    ) -> Bool {
        guard let status = SelectionPollStatus(rawValue: statusRaw) else {
            return false
        }
        switch status {
        case .open:
            return winnerSubmissionID.isEmpty
        case .closed:
            let candidates = Set(SelectionPoll.decodeIDs(candidateIDsRaw))
            return !winnerSubmissionID.isEmpty && candidates.contains(winnerSubmissionID)
        }
    }

    private static func overrideDatesMatch(_ lhs: Date?, _ rhs: Date?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case let (l?, r?):
            return abs(l.timeIntervalSinceReferenceDate - r.timeIntervalSinceReferenceDate) < 0.001
        default:
            return false
        }
    }
}

private struct RemoteOverrideConvergence {
    private struct RemoteSubmission {
        let authorMemberID: String
        let payload: MemberShareSnapshot.SubmissionPayload
    }

    private let submissionsByID: [String: [RemoteSubmission]]
    private let statusOverridesByID: [String: [MemberShareSnapshot.StatusOverride]]
    private let detailsOverridesByID: [String: [MemberShareSnapshot.SubmissionDetailsOverride]]
    private let localSubmissionIDs: Set<String>

    init(
        remoteSnapshots: [MemberShareSnapshot],
        localSubmissionIDs: Set<String>,
        maxRevisionDate: Date
    ) {
        var submissionsByID: [String: [RemoteSubmission]] = [:]
        var statusOverridesByID: [String: [MemberShareSnapshot.StatusOverride]] = [:]
        var detailsOverridesByID: [String: [MemberShareSnapshot.SubmissionDetailsOverride]] = [:]

        for snapshot in remoteSnapshots {
            for submission in snapshot.submissions {
                submissionsByID[submission.selectionID, default: []].append(
                    RemoteSubmission(authorMemberID: snapshot.authorMemberID, payload: submission)
                )
            }
            for override in snapshot.statusOverrides where override.occurredAt <= maxRevisionDate {
                statusOverridesByID[override.submissionSelectionID, default: []].append(override)
            }
            for override in snapshot.detailsOverrides ?? [] where override.updatedAt <= maxRevisionDate {
                detailsOverridesByID[override.submissionSelectionID, default: []].append(override)
            }
        }

        self.submissionsByID = submissionsByID
        self.statusOverridesByID = statusOverridesByID
        self.detailsOverridesByID = detailsOverridesByID
        self.localSubmissionIDs = localSubmissionIDs
    }

    func shouldPrune(_ entry: SubmissionDeletionEntry) -> Bool {
        guard !localSubmissionIDs.contains(entry.submissionSelectionID) else { return false }
        return (submissionsByID[entry.submissionSelectionID] ?? []).isEmpty
    }

    func shouldPrune(_ entry: StatusOverrideEntry) -> Bool {
        let remoteOverrides = statusOverridesByID[entry.submissionSelectionID] ?? []
        if remoteOverrides.contains(where: { $0.occurredAt > entry.occurredAt }) {
            return true
        }
        let submissions = submissionsByID[entry.submissionSelectionID] ?? []
        guard !submissions.isEmpty else {
            return !localSubmissionIDs.contains(entry.submissionSelectionID)
        }
        guard let submission = authoritativeSubmission(from: submissions) else {
            return false
        }
        let submissionMatches = submission.initialStatusRaw == entry.statusRaw
            && submission.initialPickedAt == entry.pickedAt
            && submission.initialCompletedAt == entry.completedAt
        guard submissionMatches else { return false }
        let hasConflictingRemoteOverride = remoteOverrides.contains { remote in
            !matchesStatusFields(remote, entry: entry)
        }
        return !hasConflictingRemoteOverride
    }

    func shouldPrune(_ entry: SubmissionDetailsOverrideEntry) -> Bool {
        let remoteOverrides = detailsOverridesByID[entry.submissionSelectionID] ?? []
        if remoteOverrides.contains(where: { $0.updatedAt > entry.updatedAt }) {
            return true
        }
        let submissions = submissionsByID[entry.submissionSelectionID] ?? []
        guard !submissions.isEmpty else {
            return !localSubmissionIDs.contains(entry.submissionSelectionID)
        }
        guard let submission = authoritativeSubmission(from: submissions) else {
            return false
        }
        let submissionMatches = submission.title == entry.title
            && submission.author == entry.author
            && submission.isbn == entry.isbn
            && submission.bookDescription == entry.bookDescription
            && submission.publishedYear == entry.publishedYear
            && submission.coverURL == entry.coverURL
            && submission.externalProvider == entry.externalProvider
            && submission.externalID == entry.externalID
        guard submissionMatches else { return false }
        let hasConflictingRemoteOverride = remoteOverrides.contains { remote in
            !matchesDetailsFields(remote, entry: entry)
        }
        return !hasConflictingRemoteOverride
    }

    /// Returns the single unambiguous submitter-owned payload for a selection
    /// ID, or `nil` when ownership is unverified or conflicting across snapshots.
    private func authoritativeSubmission(
        from submissions: [RemoteSubmission]
    ) -> MemberShareSnapshot.SubmissionPayload? {
        guard submissions.count == 1,
              let only = submissions.first,
              !only.authorMemberID.isEmpty,
              only.authorMemberID == only.payload.submittedByMemberID else {
            return nil
        }
        return only.payload
    }

    private func matchesStatusFields(
        _ remote: MemberShareSnapshot.StatusOverride,
        entry: StatusOverrideEntry
    ) -> Bool {
        remote.statusRaw == entry.statusRaw
            && remote.pickedAt == entry.pickedAt
            && remote.completedAt == entry.completedAt
    }

    private func matchesDetailsFields(
        _ remote: MemberShareSnapshot.SubmissionDetailsOverride,
        entry: SubmissionDetailsOverrideEntry
    ) -> Bool {
        remote.title == entry.title
            && remote.author == entry.author
            && remote.isbn == entry.isbn
            && remote.bookDescription == entry.bookDescription
            && remote.publishedYear == entry.publishedYear
            && remote.coverURL == entry.coverURL
            && remote.externalProvider == entry.externalProvider
            && remote.externalID == entry.externalID
    }
}

protocol ZoneScopedOverrideStore: Sendable {
    associatedtype Entry: Codable

    static var prefix: String { get }
    static func supersedes(_ entry: Entry, _ previous: Entry) -> Bool
}

extension ZoneScopedOverrideStore {
    static func entries(forZone zone: String) -> [Entry] {
        guard !zone.isEmpty,
              let data = UserDefaults.standard.data(forKey: prefix + zone),
              let entries = try? JSONDecoder().decode([Entry].self, from: data) else {
            return []
        }
        return entries
    }

    static func append(_ entry: Entry, forZone zone: String) {
        guard !zone.isEmpty else { return }
        var current = entries(forZone: zone)
        current.removeAll { supersedes(entry, $0) }
        current.append(entry)
        if let data = try? JSONEncoder().encode(current) {
            UserDefaults.standard.set(data, forKey: prefix + zone)
        }
    }

    static func pruneEntries(forZone zone: String, where shouldRemove: (Entry) -> Bool) {
        guard !zone.isEmpty else { return }
        let current = entries(forZone: zone)
        guard !current.isEmpty else { return }
        let kept = current.filter { !shouldRemove($0) }
        guard kept.count != current.count else { return }
        if kept.isEmpty {
            UserDefaults.standard.removeObject(forKey: prefix + zone)
        } else if let data = try? JSONEncoder().encode(kept) {
            UserDefaults.standard.set(data, forKey: prefix + zone)
        }
    }

    static func clear(forZone zone: String, defaults: UserDefaults = .standard) {
        guard !zone.isEmpty else { return }
        defaults.removeObject(forKey: prefix + zone)
    }
}

enum StatusOverrideStore: ZoneScopedOverrideStore {
    static let prefix = "net.shadowpuppet.BookLoom.statusOverrides."

    static func supersedes(_ entry: StatusOverrideEntry, _ previous: StatusOverrideEntry) -> Bool {
        entry.submissionSelectionID == previous.submissionSelectionID && entry.actorMemberID == previous.actorMemberID
    }
}

enum SubmissionDetailsOverrideStore: ZoneScopedOverrideStore {
    static let prefix = "net.shadowpuppet.BookLoom.submissionDetailsOverrides."

    static func supersedes(_ entry: SubmissionDetailsOverrideEntry, _ previous: SubmissionDetailsOverrideEntry) -> Bool {
        entry.submissionSelectionID == previous.submissionSelectionID && entry.actorMemberID == previous.actorMemberID
    }
}

enum SubmissionDeletionStore: ZoneScopedOverrideStore {
    static let prefix = "net.shadowpuppet.BookLoom.submissionDeletions."

    static func supersedes(_ entry: SubmissionDeletionEntry, _ previous: SubmissionDeletionEntry) -> Bool {
        entry.submissionSelectionID == previous.submissionSelectionID && entry.actorMemberID == previous.actorMemberID
    }
}

enum ItemDeletionStore: ZoneScopedOverrideStore {
    static let prefix = "net.shadowpuppet.BookLoom.itemDeletions."

    static func supersedes(_ entry: ItemDeletionEntry, _ previous: ItemDeletionEntry) -> Bool {
        entry.itemID == previous.itemID && entry.actorMemberID == previous.actorMemberID
    }
}

enum PollOverrideStore: ZoneScopedOverrideStore {
    static let prefix = "net.shadowpuppet.BookLoom.pollOverrides."

    static func supersedes(_ entry: PollOverrideEntry, _ previous: PollOverrideEntry) -> Bool {
        entry.pollID == previous.pollID && entry.actorMemberID == previous.actorMemberID
    }
}

enum MeetingOverrideStore: ZoneScopedOverrideStore {
    static let prefix = "net.shadowpuppet.BookLoom.meetingOverrides."

    static func supersedes(_ entry: MeetingOverrideEntry, _ previous: MeetingOverrideEntry) -> Bool {
        entry.meetingID == previous.meetingID && entry.actorMemberID == previous.actorMemberID
    }
}

enum ZoneOverrideStores {
    private static let stores: [any ZoneScopedOverrideStore.Type] = [
        StatusOverrideStore.self,
        SubmissionDetailsOverrideStore.self,
        SubmissionDeletionStore.self,
        ItemDeletionStore.self,
        PollOverrideStore.self,
        MeetingOverrideStore.self
    ]

    static var allPrefixes: [String] { stores.map { $0.prefix } }

    static func clearAll(forZone zone: String, defaults: UserDefaults = .standard) {
        for store in stores {
            store.clear(forZone: zone, defaults: defaults)
        }
    }

    static func storedZones(defaults: UserDefaults = .standard) -> Set<String> {
        let prefixes = allPrefixes
        return Set(defaults.dictionaryRepresentation().keys.compactMap { key in
            prefixes.first(where: key.hasPrefix).map { String(key.dropFirst($0.count)) }
        })
    }
}

/// The override logs of one zone as they were before a change. They live outside
/// SwiftData, so a rollback doesn't undo them; restore them when a save fails or
/// a later publish would send a change the user was told had failed.
struct OverrideLogCheckpoint {
    private let values: [(key: String, data: Data?)]

    init(zone: String) {
        values = zone.isEmpty ? [] : ZoneOverrideStores.allPrefixes.map { prefix in
            let key = prefix + zone
            return (key, UserDefaults.standard.data(forKey: key))
        }
    }

    func restore() {
        for (key, data) in values {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

/// Zones holding local changes that CloudKit has not accepted yet. Persisted so
/// a publish that failed (or never finished) is retried after a restart.
enum PendingPublishStore {
    static let key = "net.shadowpuppet.BookLoom.pendingPublishZones"

    private static func zones(in defaults: UserDefaults) -> Set<String> {
        Set(defaults.stringArray(forKey: key) ?? [])
    }

    static func contains(_ zone: String, defaults: UserDefaults = .standard) -> Bool {
        zones(in: defaults).contains(zone)
    }

    static func insert(_ zone: String, defaults: UserDefaults = .standard) {
        guard !zone.isEmpty else { return }
        defaults.set(Array(zones(in: defaults).union([zone])), forKey: key)
    }

    static func remove(_ zone: String, defaults: UserDefaults = .standard) {
        defaults.set(Array(zones(in: defaults).subtracting([zone])), forKey: key)
    }
}

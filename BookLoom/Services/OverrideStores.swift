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

struct SubmissionDetailsOverrideEntry: Codable, Equatable {
    let submissionSelectionID: String
    let title: String
    let author: String
    let isbn: String
    let bookDescription: String
    let publishedYear: Int?
    let coverURL: String
    let externalProvider: String
    let externalID: String
    let updatedAt: Date
    let actorMemberID: String
}

struct SubmissionDeletionEntry: Codable, Equatable {
    let submissionSelectionID: String
    let deletedAt: Date
    let actorMemberID: String
}

struct OverrideRevision: Equatable, Comparable, Sendable {
    let updatedAt: Date
    let actorMemberID: String

    static func < (lhs: OverrideRevision, rhs: OverrideRevision) -> Bool {
        if lhs.updatedAt != rhs.updatedAt {
            return lhs.updatedAt < rhs.updatedAt
        }
        return lhs.actorMemberID < rhs.actorMemberID
    }
}

struct PollOverrideEntry: Codable, Equatable {
    let pollID: String
    let statusRaw: String
    let winnerSubmissionID: String
    let updatedAt: Date
    let actorMemberID: String
}

struct MeetingOverrideEntry: Codable, Equatable {
    let meetingID: String
    let title: String
    let scheduledAt: Date
    let hostName: String
    let location: String
    let meetingURL: String
    let reminderOffsetsRaw: String
    let agenda: String
    let completedAt: Date?
    let updatedAt: Date
    let actorMemberID: String
    let detailsUpdatedAt: Date?
    let completionUpdatedAt: Date?

    init(
        meetingID: String,
        title: String,
        scheduledAt: Date,
        hostName: String,
        location: String,
        meetingURL: String,
        reminderOffsetsRaw: String,
        agenda: String,
        completedAt: Date?,
        updatedAt: Date,
        actorMemberID: String,
        detailsUpdatedAt: Date? = nil,
        completionUpdatedAt: Date? = nil
    ) {
        self.meetingID = meetingID
        self.title = title
        self.scheduledAt = scheduledAt
        self.hostName = hostName
        self.location = location
        self.meetingURL = meetingURL
        self.reminderOffsetsRaw = ClubMeeting.sanitizedReminderOffsetsRaw(reminderOffsetsRaw)
        self.agenda = agenda
        self.completedAt = completedAt
        self.updatedAt = updatedAt
        self.actorMemberID = actorMemberID
        self.detailsUpdatedAt = detailsUpdatedAt
        self.completionUpdatedAt = completionUpdatedAt
    }

    var effectiveDetailsUpdatedAt: Date? {
        detailsUpdatedAt ?? (completionUpdatedAt == nil ? updatedAt : nil)
    }

    var effectiveCompletionUpdatedAt: Date? {
        completionUpdatedAt ?? (detailsUpdatedAt == nil ? updatedAt : nil)
    }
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
                .filter { $0.updatedAt <= maxRevisionDate },
            localSelectionID: \.submissionSelectionID,
            localActorMemberID: \.actorMemberID,
            localTimestamp: \.updatedAt,
            remoteSelectionID: \.submissionSelectionID,
            remoteTimestamp: \.updatedAt,
            localMemberID: localMemberID,
            makeEntry: {
                SubmissionDetailsOverrideEntry(
                    submissionSelectionID: $0.submissionSelectionID,
                    title: $0.title,
                    author: $0.author,
                    isbn: $0.isbn,
                    bookDescription: $0.bookDescription,
                    publishedYear: $0.publishedYear,
                    coverURL: $0.coverURL,
                    externalProvider: $0.externalProvider,
                    externalID: $0.externalID,
                    updatedAt: $0.updatedAt,
                    actorMemberID: localMemberID
                )
            },
            shouldPrune: { convergence?.shouldPrune($0) ?? false },
            append: { SubmissionDetailsOverrideStore.append($0, forZone: cloudZoneName) }
        )

        adoptLatestRemoteOverrides(
            localEntries: submissionDeletionLog,
            remoteItems: localRemoteSnapshots.flatMap { $0.deletedSubmissions ?? [] },
            localSelectionID: \.submissionSelectionID,
            localActorMemberID: \.actorMemberID,
            localTimestamp: \.deletedAt,
            remoteSelectionID: \.submissionSelectionID,
            remoteTimestamp: \.deletedAt,
            localMemberID: localMemberID,
            makeEntry: {
                SubmissionDeletionEntry(
                    submissionSelectionID: $0.submissionSelectionID,
                    deletedAt: $0.deletedAt,
                    actorMemberID: localMemberID
                )
            },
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
        ),
        let canonicalUpdatedAt = canonical.statusUpdatedAt,
        canonicalUpdatedAt <= maxRevisionDate else {
            return nil
        }
        let actor: String
        if let claimed = canonical.statusUpdatedByMemberID,
           !claimed.isEmpty,
           claimed != canonical.createdByMemberID,
           (claimed < canonical.createdByMemberID || remoteOverrides.contains(where: {
               $0.actorMemberID == claimed
                   && $0.updatedAt <= maxRevisionDate
                   && overrideDatesMatch($0.updatedAt, canonicalUpdatedAt)
                   && $0.statusRaw == canonical.statusRaw
                   && $0.winnerSubmissionID == canonical.winnerSubmissionID
           })) {
            actor = claimed
        } else {
            actor = canonical.createdByMemberID
        }
        return OverrideRevision(updatedAt: canonicalUpdatedAt, actorMemberID: actor)
    }

    static func canonicalMeetingDetailsRevision(
        for canonical: MemberShareSnapshot.MeetingPayload,
        remoteOverrides: [MemberShareSnapshot.MeetingOverride],
        maxRevisionDate: Date = .distantFuture
    ) -> OverrideRevision? {
        guard let canonicalDetailsAt = canonical.detailsUpdatedAt,
              canonicalDetailsAt <= maxRevisionDate else {
            return nil
        }
        let actor: String
        if let claimed = canonical.detailsUpdatedByMemberID,
           !claimed.isEmpty,
           claimed != canonical.hostMemberID,
           (claimed < canonical.hostMemberID || remoteOverrides.contains(where: {
               guard $0.actorMemberID == claimed,
                     let at = $0.effectiveDetailsUpdatedAt,
                     at <= maxRevisionDate,
                     overrideDatesMatch(at, canonicalDetailsAt) else { return false }
               return canonical.title == $0.title
                   && overrideDatesMatch(canonical.scheduledAt, $0.scheduledAt)
                   && canonical.hostName == $0.hostName
                   && canonical.location == $0.location
                   && ClubMeeting.sanitizedMeetingURLString(canonical.meetingURL)
                       == ClubMeeting.sanitizedMeetingURLString($0.meetingURL)
                   && ClubMeeting.sanitizedReminderOffsetsRaw(canonical.reminderOffsetsRaw)
                       == ClubMeeting.sanitizedReminderOffsetsRaw($0.reminderOffsetsRaw)
                   && canonical.agenda == $0.agenda
           })) {
            actor = claimed
        } else {
            actor = canonical.hostMemberID
        }
        return OverrideRevision(updatedAt: canonicalDetailsAt, actorMemberID: actor)
    }

    static func canonicalMeetingCompletionRevision(
        for canonical: MemberShareSnapshot.MeetingPayload,
        remoteOverrides: [MemberShareSnapshot.MeetingOverride],
        maxRevisionDate: Date = .distantFuture
    ) -> OverrideRevision? {
        guard let canonicalCompletionAt = canonical.completionUpdatedAt,
              canonicalCompletionAt <= maxRevisionDate else {
            return nil
        }
        let actor: String
        if let claimed = canonical.completionUpdatedByMemberID,
           !claimed.isEmpty,
           claimed != canonical.hostMemberID,
           (claimed < canonical.hostMemberID || remoteOverrides.contains(where: {
               guard $0.actorMemberID == claimed,
                     let at = $0.effectiveCompletionUpdatedAt,
                     at <= maxRevisionDate,
                     overrideDatesMatch(at, canonicalCompletionAt) else { return false }
               return overrideDatesMatch(canonical.completedAt, $0.completedAt)
           })) {
            actor = claimed
        } else {
            actor = canonical.hostMemberID
        }
        return OverrideRevision(updatedAt: canonicalCompletionAt, actorMemberID: actor)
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

        // 1. Poll overrides.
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
                if let existing = latestRemotePollsByID[override.pollID] {
                    if existing.updatedAt > override.updatedAt { continue }
                    if existing.updatedAt == override.updatedAt,
                       Self.pollValueKey(statusRaw: existing.statusRaw, winnerSubmissionID: existing.winnerSubmissionID)
                           >= Self.pollValueKey(statusRaw: override.statusRaw, winnerSubmissionID: override.winnerSubmissionID) {
                        continue
                    }
                }
                latestRemotePollsByID[override.pollID] = override
            }
        }
        for (pollID, remote) in latestRemotePollsByID {
            if let local = localPollsByID[pollID] {
                if local.updatedAt > remote.updatedAt { continue }
                if local.updatedAt == remote.updatedAt,
                   Self.pollValueKey(statusRaw: local.statusRaw, winnerSubmissionID: local.winnerSubmissionID)
                       >= Self.pollValueKey(statusRaw: remote.statusRaw, winnerSubmissionID: remote.winnerSubmissionID) {
                    continue
                }
            }
            let candidate = PollOverrideEntry(
                pollID: remote.pollID,
                statusRaw: remote.statusRaw,
                winnerSubmissionID: remote.winnerSubmissionID,
                updatedAt: remote.updatedAt,
                actorMemberID: localMemberID
            )
            if !shouldPrunePollOverride(
                candidate,
                canonicalPolls: canonicalPolls,
                remoteOverridesByID: remotePollOverridesByID,
                maxRevisionDate: maxRevisionDate
            ) {
                recordPollOverride(candidate)
            }
        }

        // 2. Meeting overrides (retain details and completion revisions independently).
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
                        if existing.1 != detailsAt { return detailsAt > existing.1 }
                        return Self.meetingDetailsTieBreaker(override) > Self.meetingDetailsTieBreaker(existing.0)
                    }()
                    if shouldTake {
                        remoteDetailsByID[override.meetingID] = (override, detailsAt)
                    }
                }
                if let completionAt = override.effectiveCompletionUpdatedAt, completionAt <= maxRevisionDate {
                    let shouldTake: Bool = {
                        guard let existing = remoteCompletionByID[override.meetingID] else { return true }
                        if existing.1 != completionAt { return completionAt > existing.1 }
                        return (override.completedAt?.timeIntervalSinceReferenceDate ?? -Double.infinity)
                            > (existing.0.completedAt?.timeIntervalSinceReferenceDate ?? -Double.infinity)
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
                if rd.1 != localDetailsAt { return rd.1 > localDetailsAt }
                return Self.meetingDetailsTieBreaker(rd.0) > Self.meetingDetailsTieBreaker(local)
            } ?? false
            let takeRemoteCompletion = remoteCompletion.map { rc in
                guard let localCompletionAt, let local else { return true }
                if rc.1 != localCompletionAt { return rc.1 > localCompletionAt }
                return (rc.0.completedAt?.timeIntervalSinceReferenceDate ?? -Double.infinity)
                    > (local.completedAt?.timeIntervalSinceReferenceDate ?? -Double.infinity)
            } ?? false
            guard takeRemoteDetails || takeRemoteCompletion else { continue }

            let detailsSource = takeRemoteDetails ? remoteDetails?.0 : nil
            let finalDetailsAt = takeRemoteDetails ? remoteDetails?.1 : localDetailsAt
            let finalCompletionAt = takeRemoteCompletion ? remoteCompletion?.1 : localCompletionAt
            let finalCompletedAt = takeRemoteCompletion ? remoteCompletion?.0.completedAt : local?.completedAt
            let fallbackSource = detailsSource ?? remoteCompletion?.0
            let candidate = MeetingOverrideEntry(
                meetingID: meetingID,
                title: detailsSource?.title ?? local?.title ?? fallbackSource?.title ?? "",
                scheduledAt: detailsSource?.scheduledAt ?? local?.scheduledAt ?? fallbackSource?.scheduledAt ?? .distantPast,
                hostName: detailsSource?.hostName ?? local?.hostName ?? fallbackSource?.hostName ?? "",
                location: detailsSource?.location ?? local?.location ?? fallbackSource?.location ?? "",
                meetingURL: detailsSource?.meetingURL ?? local?.meetingURL ?? fallbackSource?.meetingURL ?? "",
                reminderOffsetsRaw: detailsSource?.reminderOffsetsRaw ?? local?.reminderOffsetsRaw ?? fallbackSource?.reminderOffsetsRaw ?? "",
                agenda: detailsSource?.agenda ?? local?.agenda ?? fallbackSource?.agenda ?? "",
                completedAt: finalCompletedAt,
                updatedAt: max(finalDetailsAt ?? .distantPast, finalCompletionAt ?? .distantPast),
                actorMemberID: localMemberID,
                detailsUpdatedAt: finalDetailsAt,
                completionUpdatedAt: finalCompletionAt
            )
            if !shouldPruneMeetingOverride(
                candidate,
                canonicalMeetings: canonicalMeetings,
                remoteOverridesByID: remoteMeetingOverridesByID,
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

        let detailsConverged: Bool = {
            guard let entryDetailsAt = entry.effectiveDetailsUpdatedAt else { return true }
            let entryRevision = OverrideRevision(updatedAt: entryDetailsAt, actorMemberID: entry.actorMemberID)
            let remoteDetails = otherRemoteOverrides.compactMap { override -> OverrideRevision? in
                guard let at = override.effectiveDetailsUpdatedAt, at <= maxRevisionDate else { return nil }
                return OverrideRevision(updatedAt: at, actorMemberID: override.actorMemberID)
            }
            if remoteDetails.contains(where: { $0 > entryRevision }) {
                return true
            }
            guard let canonical,
                  let canonicalRevision = Self.canonicalMeetingDetailsRevision(
                      for: canonical,
                      remoteOverrides: allRemote,
                      maxRevisionDate: maxRevisionDate
                  ) else {
                return false
            }
            let valuesMatch = canonical.title == entry.title
                && Self.overrideDatesMatch(canonical.scheduledAt, entry.scheduledAt)
                && canonical.hostName == entry.hostName
                && canonical.location == entry.location
                && ClubMeeting.sanitizedMeetingURLString(canonical.meetingURL)
                    == ClubMeeting.sanitizedMeetingURLString(entry.meetingURL)
                && ClubMeeting.sanitizedReminderOffsetsRaw(canonical.reminderOffsetsRaw)
                    == ClubMeeting.sanitizedReminderOffsetsRaw(entry.reminderOffsetsRaw)
                && canonical.agenda == entry.agenda
            if canonicalRevision > entryRevision {
                return true
            }
            return canonicalRevision == entryRevision && valuesMatch
        }()

        let completionConverged: Bool = {
            guard let entryCompletionAt = entry.effectiveCompletionUpdatedAt else { return true }
            let entryRevision = OverrideRevision(updatedAt: entryCompletionAt, actorMemberID: entry.actorMemberID)
            let remoteCompletions = otherRemoteOverrides.compactMap { override -> OverrideRevision? in
                guard let at = override.effectiveCompletionUpdatedAt, at <= maxRevisionDate else { return nil }
                return OverrideRevision(updatedAt: at, actorMemberID: override.actorMemberID)
            }
            if remoteCompletions.contains(where: { $0 > entryRevision }) {
                return true
            }
            guard let canonical,
                  let canonicalRevision = Self.canonicalMeetingCompletionRevision(
                      for: canonical,
                      remoteOverrides: allRemote,
                      maxRevisionDate: maxRevisionDate
                  ) else {
                return false
            }
            let valuesMatch = Self.overrideDatesMatch(canonical.completedAt, entry.completedAt)
            if canonicalRevision > entryRevision {
                return true
            }
            return canonicalRevision == entryRevision && valuesMatch
        }()

        return detailsConverged && completionConverged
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

    static func meetingDetailsTieBreaker(_ entry: MeetingOverrideEntry) -> MeetingDetailsSortKey {
        MeetingDetailsSortKey(
            title: entry.title,
            scheduledAt: entry.scheduledAt.timeIntervalSinceReferenceDate,
            hostName: entry.hostName,
            location: entry.location,
            meetingURL: ClubMeeting.sanitizedMeetingURLString(entry.meetingURL),
            reminderOffsetsRaw: ClubMeeting.sanitizedReminderOffsetsRaw(entry.reminderOffsetsRaw),
            agenda: entry.agenda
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

private struct ZoneOverrideStore<Entry: Codable> {
    let prefix: String
    let supersedes: (Entry, Entry) -> Bool

    func entries(forZone zone: String) -> [Entry] {
        guard !zone.isEmpty,
              let data = UserDefaults.standard.data(forKey: prefix + zone),
              let entries = try? JSONDecoder().decode([Entry].self, from: data) else {
            return []
        }
        return entries
    }

    func append(_ entry: Entry, forZone zone: String) {
        guard !zone.isEmpty else { return }
        var current = entries(forZone: zone)
        current.removeAll { supersedes(entry, $0) }
        current.append(entry)
        if let data = try? JSONEncoder().encode(current) {
            UserDefaults.standard.set(data, forKey: prefix + zone)
        }
    }

    func pruneEntries(forZone zone: String, where shouldRemove: (Entry) -> Bool) {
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

    func clear(forZone zone: String) {
        guard !zone.isEmpty else { return }
        UserDefaults.standard.removeObject(forKey: prefix + zone)
    }
}

enum StatusOverrideStore {
    static let prefix = "net.shadowpuppet.BookLoom.statusOverrides."
    private static var store: ZoneOverrideStore<StatusOverrideEntry> {
        ZoneOverrideStore(prefix: prefix) {
            $0.submissionSelectionID == $1.submissionSelectionID && $0.actorMemberID == $1.actorMemberID
        }
    }

    static func entries(forZone zone: String) -> [StatusOverrideEntry] { store.entries(forZone: zone) }
    static func append(_ entry: StatusOverrideEntry, forZone zone: String) { store.append(entry, forZone: zone) }
    static func pruneEntries(forZone zone: String, where shouldRemove: (StatusOverrideEntry) -> Bool) { store.pruneEntries(forZone: zone, where: shouldRemove) }
    static func clear(forZone zone: String) { store.clear(forZone: zone) }
}

enum SubmissionDetailsOverrideStore {
    static let prefix = "net.shadowpuppet.BookLoom.submissionDetailsOverrides."
    private static var store: ZoneOverrideStore<SubmissionDetailsOverrideEntry> {
        ZoneOverrideStore(prefix: prefix) {
            $0.submissionSelectionID == $1.submissionSelectionID && $0.actorMemberID == $1.actorMemberID
        }
    }

    static func entries(forZone zone: String) -> [SubmissionDetailsOverrideEntry] {
        store.entries(forZone: zone)
    }

    static func append(_ entry: SubmissionDetailsOverrideEntry, forZone zone: String) {
        store.append(entry, forZone: zone)
    }

    static func pruneEntries(forZone zone: String, where shouldRemove: (SubmissionDetailsOverrideEntry) -> Bool) {
        store.pruneEntries(forZone: zone, where: shouldRemove)
    }

    static func clear(forZone zone: String) {
        store.clear(forZone: zone)
    }
}

enum SubmissionDeletionStore {
    static let prefix = "net.shadowpuppet.BookLoom.submissionDeletions."
    private static var store: ZoneOverrideStore<SubmissionDeletionEntry> {
        ZoneOverrideStore(prefix: prefix) {
            $0.submissionSelectionID == $1.submissionSelectionID && $0.actorMemberID == $1.actorMemberID
        }
    }

    static func entries(forZone zone: String) -> [SubmissionDeletionEntry] {
        store.entries(forZone: zone)
    }

    static func append(_ entry: SubmissionDeletionEntry, forZone zone: String) {
        store.append(entry, forZone: zone)
    }

    static func pruneEntries(forZone zone: String, where shouldRemove: (SubmissionDeletionEntry) -> Bool) {
        store.pruneEntries(forZone: zone, where: shouldRemove)
    }

    static func clear(forZone zone: String) {
        store.clear(forZone: zone)
    }
}

/// The override logs of one zone as they were before a change. They live outside
/// SwiftData, so a rollback doesn't undo them; restore them when a save fails or
/// a later publish would send a change the user was told had failed.
struct OverrideLogCheckpoint {
    private let values: [(key: String, data: Data?)]

    init(zone: String) {
        let prefixes = [
            StatusOverrideStore.prefix, SubmissionDetailsOverrideStore.prefix, SubmissionDeletionStore.prefix,
            PollOverrideStore.prefix, MeetingOverrideStore.prefix
        ]
        values = zone.isEmpty ? [] : prefixes.map { ($0 + zone, UserDefaults.standard.data(forKey: $0 + zone)) }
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

    private static var zones: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
    }

    static func contains(_ zone: String) -> Bool { zones.contains(zone) }

    static func insert(_ zone: String) {
        guard !zone.isEmpty else { return }
        UserDefaults.standard.set(Array(zones.union([zone])), forKey: key)
    }

    static func remove(_ zone: String) {
        UserDefaults.standard.set(Array(zones.subtracting([zone])), forKey: key)
    }
}

enum PollOverrideStore {
    static let prefix = "net.shadowpuppet.BookLoom.pollOverrides."
    private static var store: ZoneOverrideStore<PollOverrideEntry> {
        ZoneOverrideStore(prefix: prefix) {
            $0.pollID == $1.pollID && $0.actorMemberID == $1.actorMemberID
        }
    }

    static func entries(forZone zone: String) -> [PollOverrideEntry] {
        store.entries(forZone: zone)
    }

    static func append(_ entry: PollOverrideEntry, forZone zone: String) {
        store.append(entry, forZone: zone)
    }

    static func pruneEntries(forZone zone: String, where shouldRemove: (PollOverrideEntry) -> Bool) {
        store.pruneEntries(forZone: zone, where: shouldRemove)
    }

    static func clear(forZone zone: String) {
        store.clear(forZone: zone)
    }
}

enum MeetingOverrideStore {
    static let prefix = "net.shadowpuppet.BookLoom.meetingOverrides."
    private static var store: ZoneOverrideStore<MeetingOverrideEntry> {
        ZoneOverrideStore(prefix: prefix) {
            $0.meetingID == $1.meetingID && $0.actorMemberID == $1.actorMemberID
        }
    }

    static func entries(forZone zone: String) -> [MeetingOverrideEntry] {
        store.entries(forZone: zone)
    }

    static func append(_ entry: MeetingOverrideEntry, forZone zone: String) {
        store.append(entry, forZone: zone)
    }

    static func pruneEntries(forZone zone: String, where shouldRemove: (MeetingOverrideEntry) -> Bool) {
        store.pruneEntries(forZone: zone, where: shouldRemove)
    }

    static func clear(forZone zone: String) {
        store.clear(forZone: zone)
    }
}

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
        self.reminderOffsetsRaw = reminderOffsetsRaw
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
        allowPruning: Bool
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
                localSubmissionIDs: localSubmissionIDs
            )
            : nil
        if !localRemoteSnapshots.isEmpty {
            adoptUnconvergedLocalRemoteOverrides(
                from: localRemoteSnapshots,
                localMemberID: localMemberID,
                convergence: convergence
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
        convergence: RemoteOverrideConvergence?
    ) {
        adoptLatestRemoteOverrides(
            localEntries: statusOverrideLog,
            remoteItems: localRemoteSnapshots.flatMap(\.statusOverrides),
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
            remoteItems: localRemoteSnapshots.flatMap { $0.detailsOverrides ?? [] },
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

    func pruneConvergedPollOverrides(
        canonicalPolls: [String: MemberShareSnapshot.PollPayload],
        remoteOverridesByID: [String: [MemberShareSnapshot.PollOverride]],
        maxRevisionDate: Date = .distantFuture
    ) {
        PollOverrideStore.pruneEntries(forZone: cloudZoneName) { entry in
            let entryRevision = OverrideRevision(updatedAt: entry.updatedAt, actorMemberID: entry.actorMemberID)
            let remoteOverrides = (remoteOverridesByID[entry.pollID] ?? [])
                .filter { $0.actorMemberID != entry.actorMemberID && $0.updatedAt <= maxRevisionDate }
            if remoteOverrides.contains(where: {
                OverrideRevision(updatedAt: $0.updatedAt, actorMemberID: $0.actorMemberID) > entryRevision
            }) {
                return true
            }
            guard let canonical = canonicalPolls[entry.pollID],
                  Self.isValidPollState(
                      statusRaw: canonical.statusRaw,
                      winnerSubmissionID: canonical.winnerSubmissionID,
                      candidateIDsRaw: canonical.candidateIDsRaw
                  ),
                  let canonicalUpdatedAt = canonical.statusUpdatedAt,
                  canonicalUpdatedAt <= maxRevisionDate else {
                return false
            }
            // Only trust a cross-member actor claim on a canonical payload when
            // the canonical values match this entry's values; otherwise order
            // against the canonical payload's own creator identity.
            let valuesMatch = canonical.statusRaw == entry.statusRaw
                && canonical.winnerSubmissionID == entry.winnerSubmissionID
            let claimedActor = canonical.statusUpdatedByMemberID
            let effectiveCanonicalActor = (claimedActor == entry.actorMemberID && valuesMatch)
                ? entry.actorMemberID
                : canonical.createdByMemberID
            let canonicalRevision = OverrideRevision(
                updatedAt: canonicalUpdatedAt,
                actorMemberID: effectiveCanonicalActor
            )
            if canonicalRevision > entryRevision {
                return true
            }
            return canonicalRevision == entryRevision && valuesMatch
        }
    }

    func pruneConvergedMeetingOverrides(
        canonicalMeetings: [String: MemberShareSnapshot.MeetingPayload],
        remoteOverridesByID: [String: [MemberShareSnapshot.MeetingOverride]],
        maxRevisionDate: Date = .distantFuture
    ) {
        MeetingOverrideStore.pruneEntries(forZone: cloudZoneName) { entry in
            let remoteOverrides = (remoteOverridesByID[entry.meetingID] ?? [])
                .filter { $0.actorMemberID != entry.actorMemberID }
            let canonical = canonicalMeetings[entry.meetingID]

            let detailsConverged: Bool = {
                guard let entryDetailsAt = entry.effectiveDetailsUpdatedAt else { return true }
                let entryRevision = OverrideRevision(updatedAt: entryDetailsAt, actorMemberID: entry.actorMemberID)
                let remoteDetails = remoteOverrides.compactMap { override -> OverrideRevision? in
                    guard let at = override.effectiveDetailsUpdatedAt, at <= maxRevisionDate else { return nil }
                    return OverrideRevision(updatedAt: at, actorMemberID: override.actorMemberID)
                }
                if remoteDetails.contains(where: { $0 > entryRevision }) {
                    return true
                }
                guard let canonical,
                      let canonicalDetailsAt = canonical.detailsUpdatedAt,
                      canonicalDetailsAt <= maxRevisionDate else {
                    return false
                }
                let valuesMatch = canonical.title == entry.title
                    && Self.overrideDatesMatch(canonical.scheduledAt, entry.scheduledAt)
                    && canonical.hostName == entry.hostName
                    && canonical.location == entry.location
                    && ClubMeeting.sanitizedMeetingURLString(canonical.meetingURL)
                        == ClubMeeting.sanitizedMeetingURLString(entry.meetingURL)
                    && canonical.reminderOffsetsRaw == entry.reminderOffsetsRaw
                    && canonical.agenda == entry.agenda
                let claimedActor = canonical.detailsUpdatedByMemberID
                let effectiveCanonicalActor = (claimedActor == entry.actorMemberID && valuesMatch)
                    ? entry.actorMemberID
                    : canonical.hostMemberID
                let canonicalRevision = OverrideRevision(
                    updatedAt: canonicalDetailsAt,
                    actorMemberID: effectiveCanonicalActor
                )
                if canonicalRevision > entryRevision {
                    return true
                }
                return canonicalRevision == entryRevision && valuesMatch
            }()

            let completionConverged: Bool = {
                guard let entryCompletionAt = entry.effectiveCompletionUpdatedAt else { return true }
                let entryRevision = OverrideRevision(updatedAt: entryCompletionAt, actorMemberID: entry.actorMemberID)
                let remoteCompletions = remoteOverrides.compactMap { override -> OverrideRevision? in
                    guard let at = override.effectiveCompletionUpdatedAt, at <= maxRevisionDate else { return nil }
                    return OverrideRevision(updatedAt: at, actorMemberID: override.actorMemberID)
                }
                if remoteCompletions.contains(where: { $0 > entryRevision }) {
                    return true
                }
                guard let canonical,
                      let canonicalCompletionAt = canonical.completionUpdatedAt,
                      canonicalCompletionAt <= maxRevisionDate else {
                    return false
                }
                let valuesMatch = Self.overrideDatesMatch(canonical.completedAt, entry.completedAt)
                let claimedActor = canonical.completionUpdatedByMemberID
                let effectiveCanonicalActor = (claimedActor == entry.actorMemberID && valuesMatch)
                    ? entry.actorMemberID
                    : canonical.hostMemberID
                let canonicalRevision = OverrideRevision(
                    updatedAt: canonicalCompletionAt,
                    actorMemberID: effectiveCanonicalActor
                )
                if canonicalRevision > entryRevision {
                    return true
                }
                return canonicalRevision == entryRevision && valuesMatch
            }()

            return detailsConverged && completionConverged
        }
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
        localSubmissionIDs: Set<String> = []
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
            for override in snapshot.statusOverrides {
                statusOverridesByID[override.submissionSelectionID, default: []].append(override)
            }
            for override in snapshot.detailsOverrides ?? [] {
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

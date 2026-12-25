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

    func recordStatusOverride(_ entry: StatusOverrideEntry) {
        StatusOverrideStore.append(entry, forZone: cloudZoneName)
    }

    func recordSubmissionDetailsOverride(_ entry: SubmissionDetailsOverrideEntry) {
        SubmissionDetailsOverrideStore.append(entry, forZone: cloudZoneName)
    }

    func recordSubmissionDeletion(_ entry: SubmissionDeletionEntry) {
        SubmissionDeletionStore.append(entry, forZone: cloudZoneName)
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

/// The override logs of one zone as they were before a change. They live outside
/// SwiftData, so a rollback doesn't undo them; restore them when a save fails or
/// a later publish would send a change the user was told had failed.
struct OverrideLogCheckpoint {
    private let values: [(key: String, data: Data?)]

    init(zone: String) {
        let prefixes = [StatusOverrideStore.prefix, SubmissionDetailsOverrideStore.prefix, SubmissionDeletionStore.prefix]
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

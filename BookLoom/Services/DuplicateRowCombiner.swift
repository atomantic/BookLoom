import Foundation
import SwiftData

/// Values for `mirrorKey`, which decides the copy to keep when two devices of one
/// person each insert a row for the same shared item. The smallest key is kept.
/// Rows a person creates have an empty key, so they always win.
enum MirrorKey {
    /// Sorts before every UUID, so a copy that lacked a key keeps its place ahead
    /// of the rows that sync inserted with one.
    private static let backfillPrefix = "#"

    static func make() -> String { UUID().uuidString }

    /// For copies made before `mirrorKey` existed.
    static func makeBackfill() -> String { backfillPrefix + UUID().uuidString }

    static func isBackfill(_ key: String) -> Bool { key.hasPrefix(backfillPrefix) }
}

protocol MirroredRow: PersistentModel {
    var mirrorKey: String { get set }
}

extension BookClub: MirroredRow {}
extension BookSubmission: MirroredRow {}
extension DiscussionPrompt: MirroredRow {}
extension SelectionPoll: MirroredRow {}
extension ClubMeeting: MirroredRow {}

/// Combines the rows that a person's devices each inserted for the same shared
/// item before private iCloud delivered the other device's row.
///
/// Every device does this independently, so the row to keep must follow from
/// synced values alone. If two devices chose differently, private sync would
/// delete both rows.
@MainActor
enum DuplicateRowCombiner {
    /// Copies whose keys were assigned since the app started. Another device may
    /// be assigning its own keys to them, so they wait for a later launch, when
    /// private sync has settled on one set.
    @MainActor
    final class Launch {
        static let current = Launch()
        fileprivate var waitingItems: Set<String> = []
    }

    /// Combines the rows for one club zone, then the items inside the kept club.
    static func combineClubs(
        in context: ModelContext, excludingZones: Set<String> = [], launch: Launch = .current
    ) throws {
        let clubs = try context.fetch(FetchDescriptor<BookClub>()).filter {
            !$0.cloudZoneName.isEmpty && !excludingZones.contains($0.cloudZoneName)
        }
        var pass = Pass(context: context, launch: launch)
        var keptClubs: [BookClub] = []
        try pass.perform { pass in
            let groups = Dictionary(grouping: clubs) { [$0.cloudZoneName, $0.ownerUserRecordName] }
            for (zone, rows) in groups {
                guard let (kept, copies) = pass.choose(from: rows, itemID: "\(zone)") else { continue }
                keptClubs.append(kept)
                for copy in copies {
                    try moveContent(from: copy, into: kept, pass: pass)
                }
            }
        }
        for club in keptClubs {
            try combineItems(in: club, context: context, launch: launch)
        }
    }

    /// Removes `club` when another row holds the same club, after moving its
    /// content there. The CloudKit zone stays in use, so nothing outside the
    /// store changes. Returns the row kept, or nil if `club` is the only one.
    static func removeCopy(
        _ club: BookClub, context: ModelContext, save: (() throws -> Void)? = nil
    ) throws -> BookClub? {
        // Rows without a zone are unrelated clubs, not copies of one.
        guard !club.cloudZoneName.isEmpty else { return nil }
        let others = try context.fetch(FetchDescriptor<BookClub>()).filter {
            $0.persistentModelID != club.persistentModelID && !$0.isDeleted
                && $0.cloudZoneName == club.cloudZoneName && $0.ownerUserRecordName == club.ownerUserRecordName
        }
        // The smallest key is also the row `combineClubs` would keep.
        guard let kept = others.min(by: { $0.mirrorKey < $1.mirrorKey }) else { return nil }
        var pass = Pass(context: context, launch: .current, save: save)
        try pass.perform { pass in
            try moveContent(from: club, into: kept, pass: pass)
            pass.discard(club)
        }
        return kept
    }

    /// Combines the club's repeated books, prompts, polls and meetings.
    static func combineItems(
        in club: BookClub, context: ModelContext, launch: Launch = .current, now: Date = .now,
        save: (() throws -> Void)? = nil
    ) throws {
        let clubID = club.persistentModelID
        let submissions = try context.fetch(FetchDescriptor<BookSubmission>(
            predicate: #Predicate { $0.bookClub?.persistentModelID == clubID }
        ))
        let prompts = try context.fetch(FetchDescriptor<DiscussionPrompt>()).filter { $0.belongs(to: club) }
        let polls = try context.fetch(FetchDescriptor<SelectionPoll>(
            predicate: #Predicate { $0.bookClub?.persistentModelID == clubID }
        ))
        let meetings = try context.fetch(FetchDescriptor<ClubMeeting>(
            predicate: #Predicate { $0.bookClub?.persistentModelID == clubID }
        ))
        // The merge ignores revisions past this limit too.
        let limit = now.addingTimeInterval(300)
        var pass = Pass(context: context, launch: launch, save: save)
        try pass.perform { pass in
            for rows in sameItems(submissions, id: \.selectionID, createdAt: \.submittedAt) {
                guard let (kept, copies) = pass.choose(from: rows, itemID: rows[0].selectionID) else { continue }
                for copy in copies { try combine(copy, into: kept, limit: limit, pass: pass) }
            }
            // Includes the prompts that just moved to a kept book.
            for rows in sameItems(prompts.filter { !$0.isDeleted }, id: \.promptID, createdAt: \.createdAt) {
                _ = pass.choose(from: rows, itemID: rows[0].promptID)
            }
            for rows in sameItems(polls, id: \.pollID, createdAt: \.createdAt) {
                guard let (kept, copies) = pass.choose(from: rows, itemID: rows[0].pollID) else { continue }
                for copy in copies { try combine(copy, into: kept, limit: limit, pass: pass) }
            }
            for rows in sameItems(meetings, id: \.meetingID, createdAt: \.createdAt) {
                guard let (kept, copies) = pass.choose(from: rows, itemID: rows[0].meetingID) else { continue }
                for copy in copies { try combine(copy, into: kept, limit: limit, pass: pass) }
            }
        }
    }

    // MARK: - Grouping

    /// Groups of two or more rows for one item. Adding an ID property to a store
    /// that already has rows can give all of them the same default ID, so a shared
    /// ID counts only when the creation date, which never changes, matches too.
    private static func sameItems<Row>(
        _ rows: [Row], id: (Row) -> String, createdAt: (Row) -> Date
    ) -> [[Row]] {
        Dictionary(grouping: rows.filter { !id($0).isEmpty }, by: id).values.flatMap { sharingID in
            var groups: [[Row]] = []
            for row in sharingID.sorted(by: { createdAt($0) < createdAt($1) }) {
                if let last = groups.last?.last, datesMatch(createdAt(last), createdAt(row)) {
                    groups[groups.count - 1].append(row)
                } else {
                    groups.append([row])
                }
            }
            return groups.filter { $0.count > 1 }
        }
    }

    /// CloudKit can round a date to the millisecond on its way to another device.
    private static func datesMatch(_ lhs: Date, _ rhs: Date) -> Bool {
        abs(lhs.timeIntervalSince(rhs)) < 0.002
    }

    // MARK: - Moving content to the kept row

    private static func moveContent(from copy: BookClub, into kept: BookClub, pass: Pass) throws {
        adoptNewerState(from: copy, into: kept)
        let copyID = copy.persistentModelID
        try pass.children(#Predicate<BookSubmission> { $0.bookClub?.persistentModelID == copyID }, copy.submissions)
            .forEach { $0.bookClub = kept }
        try pass.children(#Predicate<ClubMeeting> { $0.bookClub?.persistentModelID == copyID }, copy.meetings)
            .forEach { $0.bookClub = kept }
        try pass.children(#Predicate<SelectionPoll> { $0.bookClub?.persistentModelID == copyID }, copy.selectionPolls)
            .forEach { $0.bookClub = kept }
    }

    private static func combine(_ copy: BookSubmission, into kept: BookSubmission, limit: Date, pass: Pass) throws {
        func lastStatusChange(_ submission: BookSubmission) -> Date {
            [submission.pickedAt, submission.completedAt].compactMap { $0 }.filter { $0 <= limit }.max() ?? .distantPast
        }
        if lastStatusChange(kept) < lastStatusChange(copy) {
            kept.statusRaw = copy.statusRaw
            kept.pickedAt = copy.pickedAt
            kept.completedAt = copy.completedAt
        }
        try pass.move(
            \.ratings, from: copy, to: kept,
            matching: { id in #Predicate<Rating> { $0.submission?.persistentModelID == id } },
            isRepeat: { $0.memberID == $1.memberID && $0.stars == $1.stars && datesMatch($0.createdAt, $1.createdAt) },
            attach: { $0.submission = kept }
        )
        try pass.move(
            \.notes, from: copy, to: kept,
            matching: { id in #Predicate<BookNote> { $0.submission?.persistentModelID == id } },
            isRepeat: { $0.memberID == $1.memberID && $0.text == $1.text && datesMatch($0.createdAt, $1.createdAt) },
            attach: { $0.submission = kept }
        )
        // Every row generates its own starter questions, so those have no shared ID.
        try pass.move(
            \.discussionPrompts, from: copy, to: kept,
            matching: { id in #Predicate<DiscussionPrompt> { $0.submission?.persistentModelID == id } },
            isRepeat: { $0.source == .starter && $1.source == .starter && $0.question == $1.question },
            attach: { $0.submission = kept }
        )
        let copyID = copy.persistentModelID
        try pass.children(#Predicate<ClubMeeting> { $0.bookSubmission?.persistentModelID == copyID }, copy.meetings)
            .forEach { $0.bookSubmission = kept }
    }

    private static func combine(_ copy: SelectionPoll, into kept: SelectionPoll, limit: Date, pass: Pass) throws {
        func revision(_ poll: SelectionPoll) -> OverrideRevision? {
            .bounded(poll.statusUpdatedAt, actorMemberID: poll.statusUpdatedByMemberID ?? poll.createdByMemberID, through: limit)
        }
        if OverrideRevision.precedes(revision(kept), revision(copy), by: kept.status == .open && copy.status == .closed) {
            kept.candidateIDsRaw = copy.candidateIDsRaw
            kept.statusRaw = copy.statusRaw
            kept.winnerSubmissionID = copy.winnerSubmissionID
            kept.statusUpdatedAt = copy.statusUpdatedAt
            kept.statusUpdatedByMemberID = copy.statusUpdatedByMemberID
        }
        try pass.move(
            \.votes, from: copy, to: kept,
            matching: { id in #Predicate<BookVote> { $0.poll?.persistentModelID == id } },
            isRepeat: {
                $0.memberID == $1.memberID && $0.rankedSubmissionIDsRaw == $1.rankedSubmissionIDsRaw
                    && datesMatch($0.updatedAt, $1.updatedAt)
            },
            attach: { $0.poll = kept }
        )
    }

    private static func combine(_ copy: ClubMeeting, into kept: ClubMeeting, limit: Date, pass: Pass) throws {
        func details(_ meeting: ClubMeeting) -> OverrideRevision? {
            .bounded(meeting.detailsUpdatedAt, actorMemberID: meeting.detailsUpdatedByMemberID ?? meeting.hostMemberID, through: limit)
        }
        func completion(_ meeting: ClubMeeting) -> OverrideRevision? {
            .bounded(meeting.completionUpdatedAt, actorMemberID: meeting.completionUpdatedByMemberID ?? meeting.hostMemberID, through: limit)
        }
        if OverrideRevision.precedes(details(kept), details(copy), by: false) {
            kept.title = copy.title
            kept.scheduledAt = copy.scheduledAt
            kept.hostName = copy.hostName
            kept.location = copy.location
            kept.meetingURL = copy.meetingURL
            kept.reminderOffsetsRaw = copy.reminderOffsetsRaw
            kept.agenda = copy.agenda
            kept.detailsUpdatedAt = copy.detailsUpdatedAt
            kept.detailsUpdatedByMemberID = copy.detailsUpdatedByMemberID
        }
        if OverrideRevision.precedes(completion(kept), completion(copy), by: !kept.isCompleted && copy.isCompleted) {
            kept.completedAt = copy.completedAt
            kept.completionUpdatedAt = copy.completionUpdatedAt
            kept.completionUpdatedByMemberID = copy.completionUpdatedByMemberID
        }
        if kept.bookSubmission == nil { kept.bookSubmission = copy.bookSubmission }
        try pass.move(
            \.rsvps, from: copy, to: kept,
            matching: { id in #Predicate<MeetingRSVP> { $0.meeting?.persistentModelID == id } },
            isRepeat: {
                $0.memberID == $1.memberID && $0.statusRaw == $1.statusRaw && $0.bringingNote == $1.bringingNote
                    && datesMatch($0.updatedAt, $1.updatedAt)
            },
            attach: { $0.meeting = kept }
        )
    }

    /// The next merge restores what the owner publishes. This keeps what it can't:
    /// an unpublished rename, and the newest state seen if the club never merges again.
    private static func adoptNewerState(from copy: BookClub, into kept: BookClub) {
        kept.shareIsActive = kept.shareIsActive || copy.shareIsActive
        kept.shareAwaitingInitialSync = kept.shareAwaitingInitialSync && copy.shareAwaitingInitialSync
        if kept.clubMetaUpdatedAt < copy.clubMetaUpdatedAt {
            kept.createdAt = copy.createdAt
            kept.creatorMemberID = copy.creatorMemberID
            kept.adminMemberIDsJSON = copy.adminMemberIDsJSON
            kept.removedMemberIDsJSON = copy.removedMemberIDsJSON
            kept.memberIdentityBindingsJSON = copy.memberIdentityBindingsJSON
            kept.shareParticipantCount = copy.shareParticipantCount
            kept.clubMetaUpdatedAt = copy.clubMetaUpdatedAt
        }
        if let copyVersion = copy.ownerPublishedNameUpdatedAt,
           kept.ownerPublishedNameUpdatedAt.map({ $0 < copyVersion }) ?? true {
            kept.name = copy.name
            kept.nameUpdatedAt = copy.nameUpdatedAt
            kept.ownerPublishedNameUpdatedAt = copyVersion
        }
        if copy.pendingNameProposalName != nil,
           kept.pendingNameProposalName == nil
            || (kept.pendingNameProposalUpdatedAt ?? .distantPast) < (copy.pendingNameProposalUpdatedAt ?? .distantPast) {
            kept.pendingNameProposalName = copy.pendingNameProposalName
            kept.pendingNameProposalUpdatedAt = copy.pendingNameProposalUpdatedAt
            kept.pendingNameProposalBaseUpdatedAt = copy.pendingNameProposalBaseUpdatedAt
        }
        if (kept.publishedWrap?.publishedAt ?? .distantPast) < (copy.publishedWrap?.publishedAt ?? .distantPast) {
            kept.publishedWrapData = copy.publishedWrapData
        }
        kept.knownMemberRoster = kept.knownMemberRoster.merging(copy.knownMemberRoster) { current, _ in current }
        kept.lastSharedSnapshotAt = [kept.lastSharedSnapshotAt, copy.lastSharedSnapshotAt].compactMap { $0 }.max()
    }
}

/// One round of combining: what it changed, and the rows left to delete.
@MainActor
private struct Pass {
    let context: ModelContext
    let launch: DuplicateRowCombiner.Launch
    private let save: () throws -> Void
    private var losers: [any MirroredRow] = []
    private var assignedKeys = false

    init(context: ModelContext, launch: DuplicateRowCombiner.Launch, save: (() throws -> Void)? = nil) {
        self.context = context
        self.launch = launch
        self.save = save ?? { try context.save() }
    }

    /// Saves the moved content before deleting the rows it came from, so a delete
    /// can only cascade to content that is already on the kept row.
    mutating func perform(_ body: (inout Pass) throws -> Void) throws {
        do {
            try body(&self)
            guard assignedKeys || !losers.isEmpty else { return }
            try save()
            guard !losers.isEmpty else { return }
            let coverURLs = losers.compactMap { ($0 as? BookSubmission)?.coverURL }
            for loser in losers { context.delete(loser) }
            try save()
            BookCoverCache.pruneUnreferencedManualCovers(previously: coverURLs, in: context)
        } catch {
            context.rollbackFailedSave()
            throw error
        }
    }

    /// Deletes `row` once `perform` has saved what moved off it.
    mutating func discard(_ row: any MirroredRow) {
        losers.append(row)
    }

    /// The row to keep and the copies to delete, or nil when there is nothing to
    /// combine in this launch.
    mutating func choose<Row: MirroredRow>(from rows: [Row], itemID: String) -> (kept: Row, copies: [Row])? {
        let item = "\(Row.self)|\(itemID)"
        guard rows.count > 1, !launch.waitingItems.contains(item) else { return nil }
        // One empty key marks the original. Several mean the copies predate keys. So
        // does one beside a backfilled key: the rest of that device's keys are still
        // on their way, and keeping this row could be the opposite of its choice.
        let unkeyed = rows.filter(\.mirrorKey.isEmpty)
        if unkeyed.count > 1 || (unkeyed.count == 1 && rows.contains { MirrorKey.isBackfill($0.mirrorKey) }) {
            for row in unkeyed { row.mirrorKey = MirrorKey.makeBackfill() }
            launch.waitingItems.insert(item)
            assignedKeys = true
            return nil
        }
        let ordered = rows.sorted { $0.mirrorKey < $1.mirrorKey }
        guard ordered[0].mirrorKey != ordered[1].mirrorKey else { return nil }
        let copies = Array(ordered.dropFirst())
        losers += copies
        return (ordered[0], copies)
    }

    /// The relationship can read as empty after a CloudKit import even though the
    /// rows are stored, and deleting the parent would then take them with it.
    func children<Child: PersistentModel>(_ predicate: Predicate<Child>, _ related: [Child]?) throws -> [Child] {
        var seen: Set<PersistentIdentifier> = []
        return (try context.fetch(FetchDescriptor(predicate: predicate)) + (related ?? [])).filter {
            !$0.isDeleted && seen.insert($0.persistentModelID).inserted
        }
    }

    /// Drops a row that `existing` repeats. Each device inserted its own copy of a
    /// member's rating, note, vote or RSVP. The merge can't order equal timestamps,
    /// so on each device it might drop a different one.
    func move<Parent: PersistentModel, Child: PersistentModel>(
        _ related: (Parent) -> [Child]?, from copy: Parent, to kept: Parent,
        matching predicate: (PersistentIdentifier) -> Predicate<Child>,
        isRepeat: (Child, Child) -> Bool, attach: (Child) -> Void
    ) throws {
        let existing = try children(predicate(kept.persistentModelID), related(kept))
        for row in try children(predicate(copy.persistentModelID), related(copy)) {
            if existing.contains(where: { isRepeat($0, row) }) {
                context.delete(row)
            } else {
                attach(row)
            }
        }
    }
}

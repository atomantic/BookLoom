import Foundation
import SwiftData

@Model
final class BookClub {
    var name: String = ""
    var createdAt: Date = Date.now

    /// Stable per-club CloudKit zone name. Used as the anchor for the CKShare
    /// when the owner invites collaborators. Generated at init; do not mutate
    /// after a share has been created.
    var cloudZoneName: String = ""

    /// Tells this row apart from the copies the person's other devices insert for
    /// the same shared item. See `DuplicateRowCombiner`.
    var mirrorKey: String = ""

    /// CloudKit user record name of the club's owner. `nil` means the local
    /// device's user is the owner (the inviter). Set when accepting an
    /// incoming share from another Apple ID.
    var ownerUserRecordName: String? = nil

    /// True once a CKShare has been created and saved for this club.
    var shareIsActive: Bool = false

    /// True while a newly accepted CKShare is waiting for its shared zone and
    /// root record to become queryable. CloudKit can confirm acceptance before
    /// materializing that zone; refresh must not interpret `unknownItem` as a
    /// revocation until one successful fetch clears this marker.
    var shareAwaitingInitialSync: Bool = false

    /// Cached count of share participants (including the owner). Updated when
    /// the sharing service refreshes the share record.
    var shareParticipantCount: Int = 1

    /// Capture time of the newest snapshot imported from another member, or of
    /// this device's first publish. `nil` until then. A merge announces ratings
    /// and notes only from snapshots captured after it.
    var lastSharedSnapshotAt: Date? = nil

    /// Latest owner-published recap. Optional for existing clubs.
    var publishedWrapData: Data? = nil

    /// JSON-encoded `[memberID: name]` of every participant we've seen in a
    /// member-share snapshot. Lets the Members view surface joined participants
    /// before they have any club activity.
    var knownMemberRosterJSON: String = "{}"

    /// `MemberIdentity.memberID` of the device that created this club. Cannot
    /// be revoked as an admin by anyone. Set on creation and propagated via
    /// the owner's `ClubMeta` snapshot. Empty for legacy clubs created before
    /// this field existed; backfilled when the local creator opens the club.
    var creatorMemberID: String = ""

    /// JSON-encoded `[memberID]` of members granted admin privileges in
    /// addition to the creator. Synced through the owner's `ClubMeta`.
    var adminMemberIDsJSON: String = "[]"

    /// JSON-encoded `[memberID]` of members the owner has removed from the
    /// club. The owner's snapshot deletion drops their CloudKit record; this
    /// list is propagated through the owner's `ClubMeta` so every device skips
    /// re-applying any future re-published snapshot from a removed member.
    /// Their identity binding remains as a tombstone until an accepted,
    /// provenance-verified re-invitation starts a fresh membership generation.
    var removedMemberIDsJSON: String = "[]"

    /// Owner-authorized mapping from BookLoom member IDs to CloudKit user
    /// record names. CloudKit provenance authenticates the Apple ID that
    /// created a snapshot record; this map binds that identity to the
    /// per-device member ID used inside BookLoom payloads.
    var memberIdentityBindingsJSON: String = "{}"

    /// Owner-controlled mutation clock for security-sensitive club metadata
    /// (identity bindings, admins, removals, and the canonical name). Unlike a
    /// snapshot capture timestamp, this advances only when that state changes.
    var clubMetaUpdatedAt: Date = Date.distantPast

    var inviteURLString: String = ""

    /// Tie-break clock for `name`: the latest of the owner's `ClubMeta` rename
    /// timestamp and any legacy admin's `nameProposal.updatedAt`.
    var nameUpdatedAt: Date = Date.distantPast

    /// Last owner-published `ClubMeta.nameUpdatedAt` version observed by this
    /// device (`Date.distantPast` when the owner has never renamed the club).
    /// Tracked independently of local/remote proposal timestamps so new admin
    /// drafts always record the true owner version as their base.
    var ownerPublishedNameUpdatedAt: Date? = nil

    /// Metadata about the admin `NameProposal` most recently adopted by the
    /// owner. Propagated in `ClubMeta` so an admin who submitted a second draft
    /// before receiving the owner's adoption of the first can rebase it instead
    /// of losing it. Cleared on any direct owner rename.
    var lastAdoptedNameProposalProposerID: String? = nil
    var lastAdoptedNameProposalUpdatedAt: Date? = nil
    var lastAdoptedNameProposalBaseUpdatedAt: Date? = nil

    /// Pending rename draft authored locally by a non-owner admin, persisted
    /// separately from the merged display `name` so incoming merges at the same
    /// owner version never overwrite the draft before it is published.
    var pendingNameProposalName: String? = nil
    var pendingNameProposalUpdatedAt: Date? = nil
    var pendingNameProposalBaseUpdatedAt: Date? = nil

    @Relationship(deleteRule: .cascade, inverse: \BookSubmission.bookClub)
    var submissions: [BookSubmission]? = nil

    @Relationship(deleteRule: .cascade, inverse: \ClubMeeting.bookClub)
    var meetings: [ClubMeeting]? = nil

    @Relationship(deleteRule: .cascade, inverse: \SelectionPoll.bookClub)
    var selectionPolls: [SelectionPoll]? = nil

    /// True when this device is the club's owner — i.e. we created it locally
    /// and did not accept an incoming share from another Apple ID. Note this is
    /// also true for a brand-new local club whose CKShare has never been created
    /// (`shareIsActive == false`); both cases are "owned by this device," so
    /// ownership checks are correct, but it does NOT imply a live shared zone
    /// exists in CloudKit. For sync paths that require a created share, gate on
    /// `isShareOwner` instead so a never-shared local club can't take an
    /// owner-side CloudKit branch. See swift-gotchas catalogue #3.
    var isOwner: Bool { ownerUserRecordName == nil }

    /// True only when this device owns the club AND a CKShare has been created
    /// for it. Distinguishes "fully shared, I am owner" from "local only, share
    /// never created" — the two states `isOwner` alone collapses together.
    /// Use this before any owner-side CloudKit operation that assumes the
    /// shared zone already exists.
    var isShareOwner: Bool { isOwner && shareIsActive }

    init(name: String = "", createdAt: Date = .now) {
        self.name = name
        self.createdAt = createdAt
        self.cloudZoneName = "BookClub-\(UUID().uuidString)"
    }

    func addSubmission(_ submission: BookSubmission) {
        var updatedSubmissions = submissions ?? []
        if !updatedSubmissions.contains(where: { $0 === submission }) {
            updatedSubmissions.append(submission)
        }
        submissions = updatedSubmissions
        submission.bookClub = self
    }

    func addMeeting(_ meeting: ClubMeeting) {
        var updatedMeetings = meetings ?? []
        if !updatedMeetings.contains(where: { $0 === meeting }) {
            updatedMeetings.append(meeting)
        }
        meetings = updatedMeetings
        meeting.bookClub = self
    }

    func addSelectionPoll(_ poll: SelectionPoll) {
        var updatedPolls = selectionPolls ?? []
        if !updatedPolls.contains(where: { $0 === poll }) {
            updatedPolls.append(poll)
        }
        selectionPolls = updatedPolls
        poll.bookClub = self
    }

    var knownMemberRoster: [String: String] {
        get {
            guard let data = knownMemberRosterJSON.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
                return [:]
            }
            return decoded
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue),
                  let json = String(data: data, encoding: .utf8) else { return }
            knownMemberRosterJSON = json
        }
    }

    var adminMemberIDs: Set<String> {
        get { decodeIDSet(adminMemberIDsJSON) }
        set { adminMemberIDsJSON = encodeIDSet(newValue) }
    }

    func isAdmin(memberID: String) -> Bool {
        guard !memberID.isEmpty else { return false }
        if isCreator(memberID: memberID) { return true }
        let related = relatedMemberIDs(to: memberID)
        guard related.isDisjoint(with: removedMemberIDs) else { return false }
        return !related.isDisjoint(with: adminMemberIDs)
    }

    func isCreator(memberID: String) -> Bool {
        guard !memberID.isEmpty else { return false }
        if !creatorMemberID.isEmpty, relatedMemberIDs(to: memberID).contains(creatorMemberID) {
            return true
        }
        if let ownerUser = ownerUserRecordName?.trimmedOrNil,
           memberIdentityBindings[memberID] == ownerUser {
            return true
        }
        return false
    }

    func setAdmin(_ isAdmin: Bool, memberID: String) {
        guard !memberID.isEmpty, !isCreator(memberID: memberID) else { return }
        let related = relatedMemberIDs(to: memberID)
        var current = adminMemberIDs
        if isAdmin {
            if current.isDisjoint(with: related) {
                current.insert(memberID)
            }
        } else {
            current.subtract(related)
        }
        adminMemberIDs = current
    }

    /// Owner mutations must always move the clock forward, even when another
    /// owner device already published a timestamp ahead of this device's time.
    func advanceClubMetaUpdatedAt(now: Date = .now) {
        clubMetaUpdatedAt = max(now, clubMetaUpdatedAt.addingTimeInterval(0.001))
    }

    func advanceNameUpdatedAt(now: Date = .now) {
        nameUpdatedAt = max(now, nameUpdatedAt.addingTimeInterval(0.001))
        if isOwner {
            ownerPublishedNameUpdatedAt = nameUpdatedAt
        }
    }

    func clearPendingNameProposal() {
        pendingNameProposalName = nil
        pendingNameProposalUpdatedAt = nil
        pendingNameProposalBaseUpdatedAt = nil
    }

    func clearLastAdoptedNameProposal() {
        lastAdoptedNameProposalProposerID = nil
        lastAdoptedNameProposalUpdatedAt = nil
        lastAdoptedNameProposalBaseUpdatedAt = nil
    }

    var removedMemberIDs: Set<String> {
        get { decodeIDSet(removedMemberIDsJSON) }
        set { removedMemberIDsJSON = encodeIDSet(newValue) }
    }

    var memberIdentityBindings: [String: String] {
        get {
            guard let data = memberIdentityBindingsJSON.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
                return [:]
            }
            return decoded.filter { !$0.key.isEmpty && !$0.value.isEmpty }
        }
        set {
            let sanitized = newValue.filter { !$0.key.isEmpty && !$0.value.isEmpty }
            guard let data = try? JSONEncoder().encode(sanitized),
                  let json = String(data: data, encoding: .utf8) else { return }
            memberIdentityBindingsJSON = json
        }
    }

    /// All per-device member IDs authenticated to the same CloudKit user as
    /// `memberID`. Older clubs and local-only members fall back to the supplied
    /// ID, so callers can use this for person-level votes, roles, and removal
    /// without weakening the provenance checks at the CloudKit boundary.
    func relatedMemberIDs(to memberID: String) -> Set<String> {
        guard !memberID.isEmpty else { return [] }
        guard let cloudUser = memberIdentityBindings[memberID] else {
            return [memberID]
        }
        let related = Set(memberIdentityBindings.compactMap { candidateID, candidateUser in
            candidateUser == cloudUser ? candidateID : nil
        })
        return related.isEmpty ? [memberID] : related
    }

    /// Stable person-level key used only for local reconciliation. The raw
    /// CloudKit user record name never leaves the existing trusted binding map.
    func canonicalMemberKey(for memberID: String) -> String {
        Self.personKey(for: memberID, bindings: memberIdentityBindings)
    }

    /// Same keys as `canonicalMemberKey(for:)`, but decodes the identity map once.
    /// Use it in loops over ratings, notes, votes, or rows.
    func canonicalMemberKeyResolver() -> (String) -> String {
        let bindings = memberIdentityBindings
        return { Self.personKey(for: $0, bindings: bindings) }
    }

    private static func personKey(for memberID: String, bindings: [String: String]) -> String {
        if let cloudUser = bindings[memberID] {
            return "cloud:\(cloudUser)"
        }
        return "member:\(memberID)"
    }

    /// Owner-only operation. Marks `memberID` as removed, demotes them out of
    /// the admin set, and drops them from the local roster so the UI clears.
    /// The creator can never be removed. Identity bindings intentionally stay
    /// behind as authenticated tombstones for safe future re-invitation.
    func removeMember(memberID: String) {
        removeMembers(memberIDs: relatedMemberIDs(to: memberID))
    }

    /// Removes every device identity belonging to one authenticated CloudKit
    /// participant. The creator's Apple ID is protected as a group, not merely
    /// by the one device ID that originally created the club.
    func removeMembers(memberIDs: Set<String>) {
        let sanitized = memberIDs.filter { !$0.isEmpty }
        guard !sanitized.isEmpty, !sanitized.contains(creatorMemberID) else { return }
        var removed = removedMemberIDs
        removed.formUnion(sanitized)
        removedMemberIDs = removed

        var admins = adminMemberIDs
        admins.subtract(sanitized)
        adminMemberIDs = admins

        var roster = knownMemberRoster
        for memberID in sanitized {
            roster.removeValue(forKey: memberID)
        }
        knownMemberRoster = roster
    }
}

private func decodeIDSet(_ json: String) -> Set<String> {
    guard let data = json.data(using: .utf8),
          let decoded = try? JSONDecoder().decode([String].self, from: data) else {
        return []
    }
    return Set(decoded.filter { !$0.isEmpty })
}

private func encodeIDSet(_ ids: Set<String>) -> String {
    let array = ids.filter { !$0.isEmpty }.sorted()
    guard let data = try? JSONEncoder().encode(array),
          let json = String(data: data, encoding: .utf8) else {
        return "[]"
    }
    return json
}

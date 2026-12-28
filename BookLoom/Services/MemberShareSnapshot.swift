import Foundation

/// Per-author CKShare payload. Each participant publishes one of these into
/// the shared zone (a separate CKRecord named `MemberSnapshot-<memberID>`),
/// containing only their own contributions. All clients fetch every member's
/// snapshot and merge them into the local SwiftData store.
///
/// This replaces the earlier single-document `SharedClubSnapshot`, which only
/// supported owner-broadcast and silently dropped any contributions from
/// non-owner participants.
struct MemberShareSnapshot: Codable, Equatable, Sendable {
    static let schemaVersion = 5

    let schemaVersion: Int
    let capturedAt: Date
    let authorMemberID: String
    let authorName: String
    /// Owner-only: canonical club metadata (name, createdAt). Members publish
    /// nil and rely on the owner's snapshot for these fields.
    let clubMeta: ClubMeta?
    /// Rename pushed by an admin who isn't the CKShare owner. Owners adopt
    /// it through `clubMeta` on next publish.
    let nameProposal: NameProposal?
    let submissions: [SubmissionPayload]
    let statusOverrides: [StatusOverride]
    let detailsOverrides: [SubmissionDetailsOverride]?
    let deletedSubmissions: [SubmissionDeletion]?
    /// Meetings, polls and prompts their creator deleted. Without this marker,
    /// the record published by the creator's other device would restore them.
    let deletedItems: [ItemDeletion]?
    let ratings: [RatingPayload]
    let notes: [NotePayload]
    let prompts: [PromptPayload]
    let polls: [PollPayload]
    let pollOverrides: [PollOverride]?
    let votes: [VotePayload]
    let meetings: [MeetingPayload]
    let meetingOverrides: [MeetingOverride]?
    let rsvps: [RSVPPayload]

    init(
        schemaVersion: Int = Self.schemaVersion,
        capturedAt: Date = .now,
        authorMemberID: String,
        authorName: String,
        clubMeta: ClubMeta? = nil,
        nameProposal: NameProposal? = nil,
        submissions: [SubmissionPayload] = [],
        statusOverrides: [StatusOverride] = [],
        detailsOverrides: [SubmissionDetailsOverride] = [],
        deletedSubmissions: [SubmissionDeletion] = [],
        deletedItems: [ItemDeletion] = [],
        ratings: [RatingPayload] = [],
        notes: [NotePayload] = [],
        prompts: [PromptPayload] = [],
        polls: [PollPayload] = [],
        pollOverrides: [PollOverride] = [],
        votes: [VotePayload] = [],
        meetings: [MeetingPayload] = [],
        meetingOverrides: [MeetingOverride] = [],
        rsvps: [RSVPPayload] = []
    ) {
        self.schemaVersion = schemaVersion
        self.capturedAt = capturedAt
        self.authorMemberID = authorMemberID
        self.authorName = authorName
        self.clubMeta = clubMeta
        self.nameProposal = nameProposal
        self.submissions = submissions
        self.statusOverrides = statusOverrides
        self.detailsOverrides = detailsOverrides
        self.deletedSubmissions = deletedSubmissions
        self.deletedItems = deletedItems
        self.ratings = ratings
        self.notes = notes
        self.prompts = prompts
        self.polls = polls
        self.pollOverrides = pollOverrides
        self.votes = votes
        self.meetings = meetings
        self.meetingOverrides = meetingOverrides
        self.rsvps = rsvps
    }

    var clubMetaVersion: Date {
        guard let clubMeta else { return .distantPast }
        return clubMeta.metadataUpdatedAt ?? capturedAt
    }

    /// Whether publishing `other` over this snapshot would change nothing.
    /// Ignores `capturedAt` and the order of rows, which come from unordered
    /// SwiftData relationships. Compares the wire format, so that a field
    /// added later counts without being listed here.
    func hasSameContent(as other: Self) -> Bool {
        guard let content = canonicalContent else { return false }
        // Bytes, because `String ==` also matches different Unicode encodings.
        return other.canonicalContent.map { content.utf8.elementsEqual($0.utf8) } ?? false
    }

    private var canonicalContent: String? {
        guard let data = try? JSONEncoder().encode(self),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        object.removeValue(forKey: "capturedAt")
        return Self.canonicalJSON(object)
    }

    private static func canonicalJSON(_ value: Any) -> String? {
        if let object = value as? [String: Any] {
            let members = object.keys.sorted().compactMap { key in
                canonicalJSON(object[key] as Any).map { "\(key.debugDescription):\($0)" }
            }
            return members.count == object.count ? "{\(members.joined(separator: ","))}" : nil
        }
        if let array = value as? [Any] {
            let elements = array.compactMap(canonicalJSON)
            return elements.count == array.count ? "[\(elements.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }.joined(separator: ","))]" : nil
        }
        return (try? JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed))
            .map { String(decoding: $0, as: UTF8.self) }
    }

    var hasValidStableObjectIDs: Bool {
        submissions.allSatisfy { $0.selectionID.trimmedOrNil != nil }
            && statusOverrides.allSatisfy { $0.submissionSelectionID.trimmedOrNil != nil }
            && (detailsOverrides ?? []).allSatisfy { $0.submissionSelectionID.trimmedOrNil != nil }
            && (deletedSubmissions ?? []).allSatisfy { $0.submissionSelectionID.trimmedOrNil != nil }
            && (deletedItems ?? []).allSatisfy { $0.itemID.trimmedOrNil != nil }
            && ratings.allSatisfy { $0.submissionSelectionID.trimmedOrNil != nil }
            && notes.allSatisfy { $0.submissionSelectionID.trimmedOrNil != nil }
            && prompts.allSatisfy(\.hasValidStableObjectIDs)
            && polls.allSatisfy(\.hasValidStableObjectIDs)
            && (pollOverrides ?? []).allSatisfy(\.hasValidStableObjectIDs)
            && votes.allSatisfy(\.hasValidStableObjectIDs)
            && meetings.allSatisfy(\.hasValidStableObjectIDs)
            && (meetingOverrides ?? []).allSatisfy { $0.meetingID.trimmedOrNil != nil }
            && rsvps.allSatisfy { $0.meetingID.trimmedOrNil != nil }
    }

    /// Keep valid contributions when merge is called without batch authorization.
    /// Preserve the exact spelling of nonblank IDs for existing rows and references.
    func droppingObjectsWithBlankIDs() -> Self {
        guard !hasValidStableObjectIDs else { return self }
        return Self(
            schemaVersion: schemaVersion,
            capturedAt: capturedAt,
            authorMemberID: authorMemberID,
            authorName: authorName,
            clubMeta: clubMeta,
            nameProposal: nameProposal,
            submissions: submissions.filter { $0.selectionID.trimmedOrNil != nil },
            statusOverrides: statusOverrides.filter { $0.submissionSelectionID.trimmedOrNil != nil },
            detailsOverrides: (detailsOverrides ?? []).filter { $0.submissionSelectionID.trimmedOrNil != nil },
            deletedSubmissions: (deletedSubmissions ?? []).filter { $0.submissionSelectionID.trimmedOrNil != nil },
            deletedItems: (deletedItems ?? []).filter { $0.itemID.trimmedOrNil != nil },
            ratings: ratings.filter { $0.submissionSelectionID.trimmedOrNil != nil },
            notes: notes.filter { $0.submissionSelectionID.trimmedOrNil != nil },
            prompts: prompts.filter(\.hasValidStableObjectIDs),
            polls: polls.filter(\.hasValidStableObjectIDs),
            pollOverrides: (pollOverrides ?? []).filter(\.hasValidStableObjectIDs),
            votes: votes.filter(\.hasValidStableObjectIDs),
            meetings: meetings.filter(\.hasValidStableObjectIDs),
            meetingOverrides: (meetingOverrides ?? []).filter { $0.meetingID.trimmedOrNil != nil },
            rsvps: rsvps.filter { $0.meetingID.trimmedOrNil != nil }
        )
    }

    struct ClubMeta: Codable, Equatable, Sendable {
        let name: String
        let createdAt: Date
        let cloudZoneName: String
        let shareParticipantCount: Int
        /// Creator's `MemberIdentity.memberID`. Optional for backward
        /// compatibility with snapshots written before this field existed.
        let creatorMemberID: String?
        /// Sorted list of memberIDs granted admin status by the creator.
        /// Optional for backward compatibility.
        let adminMemberIDs: [String]?
        /// Sorted list of memberIDs the owner has removed from the club.
        /// Other devices use this to ignore re-published snapshots from a
        /// removed member. Optional for backward compatibility.
        let removedMemberIDs: [String]?
        /// Owner-signed identity bindings. A member ID is accepted only when
        /// the enclosing record's CloudKit creator matches this mapping.
        let memberIdentityBindings: [MemberIdentityBinding]?
        let metadataUpdatedAt: Date?
        let inviteURLString: String?
        let nameUpdatedAt: Date?
        let adoptedNameProposal: AdoptedNameProposal?
        let publishedWrapData: Data?

        init(
            name: String,
            createdAt: Date,
            cloudZoneName: String,
            shareParticipantCount: Int,
            creatorMemberID: String?,
            adminMemberIDs: [String]?,
            removedMemberIDs: [String]?,
            memberIdentityBindings: [MemberIdentityBinding]? = nil,
            metadataUpdatedAt: Date? = nil,
            inviteURLString: String?,
            nameUpdatedAt: Date?,
            adoptedNameProposal: AdoptedNameProposal? = nil,
            publishedWrapData: Data? = nil
        ) {
            self.name = name
            self.createdAt = createdAt
            self.cloudZoneName = cloudZoneName
            self.shareParticipantCount = shareParticipantCount
            self.creatorMemberID = creatorMemberID
            self.adminMemberIDs = adminMemberIDs
            self.removedMemberIDs = removedMemberIDs
            self.memberIdentityBindings = memberIdentityBindings
            self.metadataUpdatedAt = metadataUpdatedAt
            self.inviteURLString = inviteURLString
            self.nameUpdatedAt = nameUpdatedAt
            self.adoptedNameProposal = adoptedNameProposal
            self.publishedWrapData = publishedWrapData
        }
    }

    struct AdoptedNameProposal: Codable, Equatable, Sendable {
        let proposerMemberID: String
        let updatedAt: Date
        let baseNameUpdatedAt: Date?

        init(
            proposerMemberID: String,
            updatedAt: Date,
            baseNameUpdatedAt: Date? = nil
        ) {
            self.proposerMemberID = proposerMemberID
            self.updatedAt = updatedAt
            self.baseNameUpdatedAt = baseNameUpdatedAt
        }
    }

    struct MemberIdentityBinding: Codable, Equatable, Sendable {
        let memberID: String
        let cloudKitUserRecordName: String
    }

    struct NameProposal: Codable, Equatable, Sendable {
        let name: String
        let updatedAt: Date
        let proposerMemberID: String
        /// The owner-published `ClubMeta.nameUpdatedAt` version this proposal
        /// was based on (`Date.distantPast` when the club had never been
        /// renamed). `nil` for legacy payloads written by older app versions.
        let baseNameUpdatedAt: Date?

        init(
            name: String,
            updatedAt: Date,
            proposerMemberID: String,
            baseNameUpdatedAt: Date? = nil
        ) {
            self.name = name
            self.updatedAt = updatedAt
            self.proposerMemberID = proposerMemberID
            self.baseNameUpdatedAt = baseNameUpdatedAt
        }
    }

    struct SubmissionPayload: Codable, Equatable, Sendable {
        let selectionID: String
        let title: String
        let author: String
        let isbn: String
        let submittedBy: String
        let submittedByMemberID: String
        let submittedAt: Date
        let initialStatusRaw: String
        let initialPickedAt: Date?
        let initialCompletedAt: Date?
        let bookDescription: String
        let publishedYear: Int?
        let coverURL: String
        let externalProvider: String
        let externalID: String
    }

    /// Status changes (pick-current, mark-complete, move-to-proposals) recorded
    /// by *any* participant. On merge, the latest override per submission wins.
    struct StatusOverride: Codable, Equatable, Sendable {
        let submissionSelectionID: String
        let statusRaw: String
        let pickedAt: Date?
        let completedAt: Date?
        let occurredAt: Date
    }

    struct SubmissionDetailsOverride: Codable, Equatable, Sendable {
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

    struct SubmissionDeletion: Codable, Equatable, Sendable {
        let submissionSelectionID: String
        let deletedAt: Date
        let actorMemberID: String
    }

    struct ItemDeletion: Codable, Equatable, Sendable {
        static let meetingKind = "meeting"
        static let pollKind = "poll"
        static let promptKind = "prompt"

        let itemID: String
        /// A string so that a kind added later doesn't fail the whole snapshot.
        let kind: String
        let deletedAt: Date
        let actorMemberID: String
    }

    struct RatingPayload: Codable, Equatable, Sendable {
        let submissionSelectionID: String
        let memberID: String
        let memberName: String
        let stars: Int
        let createdAt: Date
    }

    struct NotePayload: Codable, Equatable, Sendable {
        let submissionSelectionID: String
        let memberID: String
        let memberName: String
        let text: String
        let createdAt: Date
    }

    struct PromptPayload: Codable, Equatable, Sendable {
        let promptID: String
        let submissionSelectionID: String
        let createdByMemberID: String
        let question: String
        let orderIndex: Int
        let sourceRaw: String
        let createdAt: Date
        let isArchived: Bool

        fileprivate var hasValidStableObjectIDs: Bool {
            promptID.trimmedOrNil != nil && submissionSelectionID.trimmedOrNil != nil
        }
    }

    // Polls use an empty string to represent no winner in the wire format.
    private static func hasValidPollIDs(pollID: String, winnerSubmissionID: String) -> Bool {
        pollID.trimmedOrNil != nil && (winnerSubmissionID.isEmpty || winnerSubmissionID.trimmedOrNil != nil)
    }

    // A missing list is encoded as an empty string. Validate entries before the
    // display decoder trims whitespace and drops empty elements.
    private static func hasValidSubmissionIDList(_ encodedIDs: String) -> Bool {
        encodedIDs.isEmpty || encodedIDs.split(separator: ",", omittingEmptySubsequences: false)
            .allSatisfy { String($0).trimmedOrNil != nil }
    }

    struct PollPayload: Codable, Equatable, Sendable {
        let pollID: String
        let createdByMemberID: String
        let title: String
        let createdAt: Date
        let closesAt: Date?
        let statusRaw: String
        let isAnonymousResults: Bool
        let candidateIDsRaw: String
        let winnerSubmissionID: String
        let statusUpdatedAt: Date?
        let statusUpdatedByMemberID: String?

        fileprivate var hasValidStableObjectIDs: Bool {
            MemberShareSnapshot.hasValidPollIDs(pollID: pollID, winnerSubmissionID: winnerSubmissionID)
                && MemberShareSnapshot.hasValidSubmissionIDList(candidateIDsRaw)
        }

        init(
            pollID: String,
            createdByMemberID: String,
            title: String,
            createdAt: Date,
            closesAt: Date?,
            statusRaw: String,
            isAnonymousResults: Bool,
            candidateIDsRaw: String,
            winnerSubmissionID: String,
            statusUpdatedAt: Date? = nil,
            statusUpdatedByMemberID: String? = nil
        ) {
            self.pollID = pollID
            self.createdByMemberID = createdByMemberID
            self.title = title
            self.createdAt = createdAt
            self.closesAt = closesAt
            self.statusRaw = statusRaw
            self.isAnonymousResults = isAnonymousResults
            self.candidateIDsRaw = candidateIDsRaw
            self.winnerSubmissionID = winnerSubmissionID
            self.statusUpdatedAt = statusUpdatedAt
            self.statusUpdatedByMemberID = statusUpdatedByMemberID
        }
    }

    struct PollOverride: Codable, Equatable, Sendable {
        let pollID: String
        let statusRaw: String
        let winnerSubmissionID: String
        let updatedAt: Date
        let actorMemberID: String

        fileprivate var hasValidStableObjectIDs: Bool {
            MemberShareSnapshot.hasValidPollIDs(pollID: pollID, winnerSubmissionID: winnerSubmissionID)
        }
    }

    struct VotePayload: Codable, Equatable, Sendable {
        let pollID: String
        let memberID: String
        let memberName: String
        let rankedSubmissionIDsRaw: String
        let updatedAt: Date

        fileprivate var hasValidStableObjectIDs: Bool {
            pollID.trimmedOrNil != nil && MemberShareSnapshot.hasValidSubmissionIDList(rankedSubmissionIDsRaw)
        }
    }

    struct MeetingPayload: Codable, Equatable, Sendable {
        let meetingID: String
        let title: String
        let scheduledAt: Date
        let hostName: String
        let hostMemberID: String
        let location: String
        let meetingURL: String
        let reminderOffsetsRaw: String
        let agenda: String
        let createdAt: Date
        let completedAt: Date?
        let submissionSelectionID: String?
        let detailsUpdatedAt: Date?
        let detailsUpdatedByMemberID: String?
        let completionUpdatedAt: Date?
        let completionUpdatedByMemberID: String?

        fileprivate var hasValidStableObjectIDs: Bool {
            meetingID.trimmedOrNil != nil && (submissionSelectionID?.trimmed.isEmpty != true)
        }

        init(
            meetingID: String,
            title: String,
            scheduledAt: Date,
            hostName: String,
            hostMemberID: String,
            location: String,
            meetingURL: String,
            reminderOffsetsRaw: String,
            agenda: String,
            createdAt: Date,
            completedAt: Date?,
            submissionSelectionID: String?,
            detailsUpdatedAt: Date? = nil,
            detailsUpdatedByMemberID: String? = nil,
            completionUpdatedAt: Date? = nil,
            completionUpdatedByMemberID: String? = nil
        ) {
            self.meetingID = meetingID
            self.title = title
            self.scheduledAt = scheduledAt
            self.hostName = hostName
            self.hostMemberID = hostMemberID
            self.location = location
            self.meetingURL = meetingURL
            self.reminderOffsetsRaw = reminderOffsetsRaw
            self.agenda = agenda
            self.createdAt = createdAt
            self.completedAt = completedAt
            self.submissionSelectionID = submissionSelectionID
            self.detailsUpdatedAt = detailsUpdatedAt
            self.detailsUpdatedByMemberID = detailsUpdatedByMemberID
            self.completionUpdatedAt = completionUpdatedAt
            self.completionUpdatedByMemberID = completionUpdatedByMemberID
        }
    }

    struct MeetingOverride: Codable, Equatable, Sendable {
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

    struct RSVPPayload: Codable, Equatable, Sendable {
        let meetingID: String
        let memberID: String
        let memberName: String
        let statusRaw: String
        let bringingNote: String
        let updatedAt: Date
    }
}

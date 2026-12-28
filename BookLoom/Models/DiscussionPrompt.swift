import Foundation
import SwiftData

enum DiscussionPromptSource: String, CaseIterable, Identifiable {
    case starter
    case custom

    var id: String { rawValue }
}

@Model
final class DiscussionPrompt {
    /// Stable cross-account identifier. Generated at insert; preserved across
    /// CKShare snapshot merges so two devices reconcile to one row.
    var promptID: String = UUID().uuidString
    /// Tells this row apart from the copies the person's other devices insert for
    /// the same shared item. See `DuplicateRowCombiner`.
    var mirrorKey: String = ""
    var question: String = ""
    var orderIndex: Int = 0
    var sourceRaw: String = DiscussionPromptSource.custom.rawValue
    var createdAt: Date = Date.now
    var isArchived: Bool = false
    /// MemberIdentity of the user who created this prompt. Empty for starter
    /// prompts and legacy rows; backfilled when published per-author.
    var createdByMemberID: String = ""

    var submission: BookSubmission? = nil

    init(
        question: String = "",
        orderIndex: Int = 0,
        source: DiscussionPromptSource = .custom,
        createdAt: Date = .now
    ) {
        self.question = question
        self.orderIndex = orderIndex
        self.sourceRaw = source.rawValue
        self.createdAt = createdAt
    }

    var source: DiscussionPromptSource {
        get { DiscussionPromptSource(rawValue: sourceRaw) ?? .custom }
        set { sourceRaw = newValue.rawValue }
    }

    /// Filter fetched prompts with this. A `#Predicate` that follows both optional
    /// links returns only one of the matching rows on iOS and macOS 27.
    func belongs(to club: BookClub) -> Bool {
        submission?.bookClub?.persistentModelID == club.persistentModelID
    }
}

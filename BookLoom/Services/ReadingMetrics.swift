import Foundation

struct BookClubSubmissionSections {
    let current: BookSubmission?
    let proposed: [BookSubmission]
    let completed: [BookSubmission]
    let skipped: [BookSubmission]

    init(submissions: [BookSubmission]) {
        var currents: [BookSubmission] = []
        var proposed: [BookSubmission] = []
        var completed: [BookSubmission] = []
        var skipped: [BookSubmission] = []

        for submission in submissions {
            switch submission.status {
            case .current: currents.append(submission)
            case .proposed: proposed.append(submission)
            case .completed: completed.append(submission)
            case .skipped: skipped.append(submission)
            }
        }

        let current = currents.max { $0.currentPickOrder < $1.currentPickOrder }
        self.current = current
        proposed += currents.filter { $0 !== current }
        self.proposed = proposed.sorted { $0.submittedAt < $1.submittedAt }
        self.completed = completed.sorted { ($0.completedAt ?? .distantPast) > ($1.completedAt ?? .distantPast) }
        self.skipped = skipped.sorted { $0.submittedAt > $1.submittedAt }
    }
}

extension ClubMeeting {
    func isPast(asOf now: Date) -> Bool {
        isCompleted || scheduledAt < now
    }
}

struct ClubMeetingSections {
    let upcoming: [ClubMeeting]
    let past: [ClubMeeting]

    init(meetings: [ClubMeeting], asOf now: Date = .now) {
        var upcoming: [ClubMeeting] = []
        var past: [ClubMeeting] = []
        for meeting in meetings {
            if meeting.isPast(asOf: now) {
                past.append(meeting)
            } else {
                upcoming.append(meeting)
            }
        }
        self.upcoming = upcoming.sorted { $0.scheduledAt < $1.scheduledAt }
        self.past = past.sorted { ($0.completedAt ?? $0.scheduledAt) > ($1.completedAt ?? $1.scheduledAt) }
    }
}

struct BookClubMetrics: Equatable {
    let currentCount: Int
    let proposedCount: Int
    let completedCount: Int
    let skippedCount: Int
    let ratingCount: Int
    let noteCount: Int
    let memberCount: Int

    var totalSubmissionCount: Int {
        currentCount + proposedCount + completedCount + skippedCount
    }

    init(submissions: [BookSubmission]) {
        var current = 0, proposed = 0, completed = 0, skipped = 0
        var ratings = 0, notes = 0
        var members = Set<String>()

        for submission in submissions {
            switch submission.status {
            case .current: current += 1
            case .proposed: proposed += 1
            case .completed: completed += 1
            case .skipped: skipped += 1
            }

            Self.insert(submission.submittedBy, into: &members)
            for rating in submission.ratings ?? [] {
                ratings += 1
                Self.insert(rating.memberName, into: &members)
            }
            for note in submission.notes ?? [] {
                notes += 1
                Self.insert(note.memberName, into: &members)
            }
        }

        currentCount = min(current, 1)
        proposedCount = proposed + current - currentCount
        completedCount = completed
        skippedCount = skipped
        ratingCount = ratings
        noteCount = notes
        memberCount = members.count
    }

    private static func insert(_ value: String, into members: inout Set<String>) {
        guard let trimmed = value.trimmedOrNil else { return }
        members.insert(trimmed)
    }
}

struct RatingSummary: Equatable {
    let count: Int
    let average: Double?

    init(ratings: [Rating]) {
        let validRatings = ratings.filter { Rating.validStars.contains($0.stars) }
        count = validRatings.count
        guard count > 0 else {
            average = nil
            return
        }
        let total = validRatings.reduce(0.0) { $0 + Double($1.stars) }
        average = total / Double(count)
    }

    var displayValue: String {
        guard let average else { return "No ratings" }
        return String(format: "%.1f", average)
    }
}

extension BookClub {
    var allSubmissions: [BookSubmission] {
        submissions ?? []
    }

    var allMeetings: [ClubMeeting] {
        meetings ?? []
    }

    var allSelectionPolls: [SelectionPoll] {
        selectionPolls ?? []
    }

    var sections: BookClubSubmissionSections {
        BookClubSubmissionSections(submissions: allSubmissions)
    }

    var metrics: BookClubMetrics {
        BookClubMetrics(submissions: allSubmissions)
    }

    var displayedMemberCount: Int {
        // `memberDigests` already aggregates every member source (submissions,
        // ratings, notes, meetings, polls, roster) — a superset of the sources
        // `metrics.memberCount` walks — so a single traversal suffices. The
        // collector folds name-only contributors case-insensitively, so it may
        // dedupe two casing variants of the same name that the case-sensitive
        // `metrics` count keeps apart; collapsing those is the more correct
        // member tally, so we intentionally drop the separate `metrics` term.
        max(shareParticipantCount, memberDigests.count)
    }

    var memberDigests: [ClubMemberDigest] {
        ClubMemberCollector.collect(from: self)
    }

    var openSelectionPolls: [SelectionPoll] {
        allSelectionPolls
            .filter(\.isOpen)
            .sorted { $0.createdAt > $1.createdAt }
    }

    var recentSelectionPolls: [SelectionPoll] {
        allSelectionPolls
            .sorted { $0.createdAt > $1.createdAt }
    }

    var upcomingMeetings: [ClubMeeting] {
        ClubMeetingSections(meetings: allMeetings).upcoming
    }

    var pastMeetings: [ClubMeeting] {
        ClubMeetingSections(meetings: allMeetings).past
    }
}

extension BookSubmission {
    var displayTitle: String {
        title.trimmedOrNil ?? "Untitled"
    }

    var displayAuthor: String {
        author.trimmed
    }

    var coverImageURL: URL? {
        BookCoverCache.displayableCoverURL(from: coverURL)
    }

    var displayDescription: String {
        bookDescription.trimmed
    }

    var displaySubmitter: String {
        submittedBy.trimmedOrNil ?? "Unknown member"
    }

    var activeDiscussionPrompts: [DiscussionPrompt] {
        (discussionPrompts ?? [])
            .filter { !$0.isArchived && !$0.question.trimmed.isEmpty }
            .sorted {
                if $0.orderIndex != $1.orderIndex { return $0.orderIndex < $1.orderIndex }
                return $0.createdAt < $1.createdAt
            }
    }

    var ratingSummary: RatingSummary {
        RatingSummary(ratings: ratings ?? [])
    }
}

import Foundation

/// A value snapshot keeps the shared recap identical across time zones and later edits.
/// No Shelf data, member identities, individual votes, notes or meeting details leave the club.
struct BookLoomWrap: Codable, Equatable, Sendable {
    struct Highlight: Codable, Equatable, Sendable {
        let title: String
        let author: String
        let average: Double
        let votes: Int

        var score: String { average.formatted(.number.precision(.fractionLength(1))) }

        fileprivate func outranks(_ other: Self) -> Bool {
            if average != other.average { return average > other.average }
            if votes != other.votes { return votes > other.votes }
            return (title, author) < (other.title, other.author)
        }
    }

    let year: Int
    let clubName: String
    private(set) var added = 0
    private(set) var monthlyReads = Array(repeating: 0, count: 12)
    private(set) var meetings = 0
    private(set) var ratings = 0
    private(set) var polls = 0
    private(set) var favorite: Highlight?

    var read: Int { monthlyReads.reduce(0, +) }
    var hasActivity: Bool { added > 0 || read > 0 || meetings > 0 || ratings > 0 || polls > 0 }

    /// Group by event date, not the age of the club or the submission's current section.
    /// Only return years with activity plus this year, even for very sparse histories.
    static func history(for club: BookClub, asOf now: Date = .now, timeZone: TimeZone = .current) -> [Self] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        func year(_ date: Date) -> Int { calendar.component(.year, from: date) }
        func empty(_ year: Int) -> Self { Self(year: year, clubName: club.name) }
        let current = year(now)
        var years = [current: empty(current)]
        for book in club.allSubmissions {
            if book.submittedAt <= now {
                let submitted = year(book.submittedAt)
                years[submitted, default: empty(submitted)].added += 1
            }
            let finished = book.status == .completed ? book.completedAt : nil
            var stars = 0
            var votes = 0
            for rating in book.ratings ?? [] where rating.createdAt <= now && (1...5).contains(rating.stars) {
                let rated = year(rating.createdAt)
                years[rated, default: empty(rated)].ratings += 1
                if let finished, rated == year(finished) {
                    stars += rating.stars
                    votes += 1
                }
            }
            guard let finished, finished <= now else { continue }
            let completed = year(finished)
            let month = calendar.component(.month, from: finished)
            years[completed, default: empty(completed)].monthlyReads[month - 1] += 1
            if votes > 0 {
                let pick = Highlight(
                    title: book.displayTitle, author: book.displayAuthor,
                    average: Double(stars) / Double(votes), votes: votes
                )
                if years[completed]?.favorite.map(pick.outranks) != false {
                    years[completed]?.favorite = pick
                }
            }
        }
        for meeting in club.allMeetings where meeting.isPast(asOf: now) {
            // Marking last December's meeting done in January shouldn't move it to January.
            let date = min(meeting.scheduledAt, meeting.completedAt ?? meeting.scheduledAt)
            guard date <= now else { continue }
            let held = year(date)
            years[held, default: empty(held)].meetings += 1
        }
        for poll in club.allSelectionPolls where poll.createdAt <= now {
            let opened = year(poll.createdAt)
            years[opened, default: empty(opened)].polls += 1
        }
        return years.values.sorted { $0.year > $1.year }
    }

    var shareText: String {
        func count(_ n: Int, _ noun: String) -> String { "\(n) \(noun)\(n == 1 ? "" : "s")" }
        var lines = [
            "BookLoom Wrap · \(year)",
            clubName,
            "",
            "\(count(added, "book")) added · \(count(read, "book")) read",
            "\(count(meetings, "meeting")) · \(count(ratings, "rating")) · \(count(polls, "poll"))"
        ]
        if let favorite {
            let byline = favorite.author.isEmpty ? "" : " by \(favorite.author)"
            lines += ["", "Top read · \(favorite.title)\(byline)", "★ \(favorite.score) out of 5 from \(count(favorite.votes, "rating"))"]
        }
        return lines.joined(separator: "\n")
    }
}

/// One latest edition per shared club. Its own timestamp never advances the
/// security-sensitive ClubMeta clock or causes stale role changes to win.
struct PublishedWrap: Codable, Equatable, Sendable {
    let wrap: BookLoomWrap
    let publishedAt: Date
}

extension BookClub {
    var publishedWrap: PublishedWrap? {
        publishedWrapData.flatMap(PublishedWrap.decode)
    }
}

extension PublishedWrap {
    static func decode(_ data: Data) -> Self? {
        guard let edition = try? JSONDecoder().decode(Self.self, from: data),
              edition.wrap.monthlyReads.count == 12,
              edition.wrap.monthlyReads.allSatisfy({ (0...1_000_000).contains($0) }) else { return nil }
        return edition
    }
}

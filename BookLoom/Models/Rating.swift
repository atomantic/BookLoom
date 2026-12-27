import Foundation
import SwiftData

@Model
final class Rating: MemberContribution {
    static let validStars = 1...5

    var memberID: String = ""
    var memberName: String = ""
    var stars: Int = 0
    var createdAt: Date = Date.now

    var submission: BookSubmission? = nil

    init(memberID: String = "", memberName: String = "", stars: Int = 0, createdAt: Date = .now) {
        self.memberID = memberID
        self.memberName = memberName
        self.stars = stars
        self.createdAt = createdAt
    }
}

extension BookSubmission {
    func rating(for memberID: String, memberName: String) -> Rating? {
        MemberIdentityMatch.newest(
            in: ratings, club: bookClub, memberID: memberID, memberName: memberName, timestamp: \.createdAt
        )
    }
}

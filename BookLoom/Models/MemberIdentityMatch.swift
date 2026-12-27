import Foundation

protocol MemberContribution {
    var memberID: String { get }
    var memberName: String { get }
}

enum MemberIdentityMatch {
    static func matches(
        storedMemberID: String,
        storedMemberName: String,
        memberID: String,
        memberName: String
    ) -> Bool {
        matches(
            storedMemberID: storedMemberID, storedMemberName: storedMemberName,
            relatedMemberIDs: [memberID], memberName: memberName
        )
    }

    static func matches(
        storedMemberID: String, storedMemberName: String,
        relatedMemberIDs: Set<String>, memberName: String
    ) -> Bool {
        storedMemberID.isEmpty ? storedMemberName == memberName : relatedMemberIDs.contains(storedMemberID)
    }

    static func newest<Row: MemberContribution>(
        in rows: [Row]?, club: BookClub?, memberID: String, memberName: String,
        timestamp: KeyPath<Row, Date>
    ) -> Row? {
        let relatedIDs = club?.relatedMemberIDs(to: memberID) ?? [memberID]
        return (rows ?? []).lazy.filter { row in
            matches(storedMemberID: row.memberID, storedMemberName: row.memberName,
                    relatedMemberIDs: relatedIDs, memberName: memberName)
        }.max { lhs, rhs in
            let left = lhs[keyPath: timestamp], right = rhs[keyPath: timestamp]
            if left != right { return left < right }
            return lhs.memberID != memberID && rhs.memberID == memberID
        }
    }
}

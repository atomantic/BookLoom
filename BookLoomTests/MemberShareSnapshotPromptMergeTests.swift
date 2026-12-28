import Foundation
import SwiftData
import XCTest
@testable import BookLoom

/// Repeated merges must keep exactly one row per discussion prompt.
@MainActor
final class MemberShareSnapshotPromptMergeTests: XCTestCase {
    private let localMemberID = "member-eve"
    private let siblingMemberID = "member-eve-mac"
    private let remoteMemberID = "member-alex"
    private let createdAt = Date(timeIntervalSince1970: 8_000)

    private let bookIDs = ["sel-1", "sel-2", "sel-3"]
    private let promptNumbers = 1...3

    func test_repeatedMergesKeepPromptCountUnchanged() throws {
        let (context, club) = try makeClub()
        try insertPrompts(authoredBy: localMemberID, in: club, context: context)
        let remote = snapshot(prompts: promptPayloads(authoredBy: remoteMemberID))

        for refresh in 1...10 {
            try merge(remote, into: club, context: context)
            XCTAssertEqual(try promptIDs(in: context), allPromptIDs, "After refresh \(refresh)")
            XCTAssertEqual(localSnapshot(of: club, context: context).prompts.count, 9, "After refresh \(refresh)")
        }
    }

    func test_mergeCollapsesExistingCopies() throws {
        let (context, club) = try makeClub()
        for _ in 1...3 {
            try insertPrompts(authoredBy: localMemberID, in: club, context: context)
            try insertPrompts(authoredBy: remoteMemberID, in: club, context: context)
        }

        try merge(snapshot(prompts: promptPayloads(authoredBy: remoteMemberID)), into: club, context: context)

        XCTAssertEqual(try promptIDs(in: context), allPromptIDs)
    }

    func test_mergeLeavesCopiesFromSameUsersOtherDevice() throws {
        let (context, club) = try makeClub()
        for _ in 1...2 {
            try insertPrompts(authoredBy: siblingMemberID, in: club, context: context)
        }

        try merge(snapshot(prompts: []), into: club, context: context)

        XCTAssertEqual(
            try promptIDs(in: context),
            (ids(authoredBy: siblingMemberID) + ids(authoredBy: siblingMemberID)).sorted()
        )
    }

    func test_mergeRemovesEveryCopyOfPromptsTheirAuthorDeleted() throws {
        let (context, club) = try makeClub()
        for _ in 1...3 {
            try insertPrompts(authoredBy: remoteMemberID, in: club, context: context)
        }

        try merge(snapshot(prompts: []), into: club, context: context)

        XCTAssertEqual(try promptIDs(in: context), [])
    }

    func test_mergeLeavesStarterPromptsAlone() throws {
        let (context, club) = try makeClub()
        for submission in club.allSubmissions {
            DiscussionPromptLibrary.ensureStarterPrompts(for: submission, context: context)
        }
        try context.save()
        let starterIDs = try promptIDs(in: context)

        try merge(snapshot(prompts: []), into: club, context: context)

        XCTAssertEqual(try promptIDs(in: context), starterIDs)
    }

    // MARK: - Fixtures

    private var allPromptIDs: [String] {
        (ids(authoredBy: localMemberID) + ids(authoredBy: remoteMemberID)).sorted()
    }

    private func ids(authoredBy memberID: String) -> [String] {
        bookIDs.flatMap { book in promptNumbers.map { "\(memberID)-\(book)-\($0)" } }
    }

    private func makeClub() throws -> (ModelContext, BookClub) {
        let schema = BookLoomApp.appSchema
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        )
        let context = ModelContext(container)
        let club = BookClub(name: "Sunday Pages")
        club.cloudZoneName = "BookClub-PromptMerge-\(UUID().uuidString)"
        club.shareIsActive = true
        club.memberIdentityBindings = [
            localMemberID: "cloud-eve", siblingMemberID: "cloud-eve", remoteMemberID: "cloud-alex"
        ]
        context.insert(club)
        for bookID in bookIDs {
            let submission = BookSubmission(title: bookID, submittedByMemberID: remoteMemberID, status: .proposed)
            submission.selectionID = bookID
            context.insert(submission)
            club.addSubmission(submission)
        }
        try context.save()
        return (context, club)
    }

    private func insertPrompts(authoredBy memberID: String, in club: BookClub, context: ModelContext) throws {
        for submission in club.allSubmissions {
            for number in promptNumbers {
                let prompt = DiscussionPrompt(question: "Question \(number)?", orderIndex: number, createdAt: createdAt)
                prompt.promptID = "\(memberID)-\(submission.selectionID)-\(number)"
                prompt.createdByMemberID = memberID
                context.insert(prompt)
                prompt.submission = submission
            }
        }
        try context.save()
    }

    private func promptPayloads(authoredBy memberID: String) -> [MemberShareSnapshot.PromptPayload] {
        bookIDs.flatMap { book in
            promptNumbers.map { number in
                .init(
                    promptID: "\(memberID)-\(book)-\(number)", submissionSelectionID: book,
                    createdByMemberID: memberID, question: "Question \(number)?", orderIndex: number,
                    sourceRaw: DiscussionPromptSource.custom.rawValue, createdAt: createdAt, isArchived: false
                )
            }
        }
    }

    private func snapshot(prompts: [MemberShareSnapshot.PromptPayload]) -> MemberShareSnapshot {
        MemberShareSnapshot(
            capturedAt: createdAt, authorMemberID: remoteMemberID, authorName: "Alex",
            submissions: bookIDs.map { bookID in
                .init(
                    selectionID: bookID, title: bookID, author: "", isbn: "",
                    submittedBy: "Alex", submittedByMemberID: remoteMemberID, submittedAt: createdAt,
                    initialStatusRaw: BookSubmissionStatus.proposed.rawValue, initialPickedAt: nil,
                    initialCompletedAt: nil, bookDescription: "", publishedYear: nil, coverURL: "",
                    externalProvider: "", externalID: ""
                )
            },
            prompts: prompts
        )
    }

    private func localSnapshot(of club: BookClub, context: ModelContext) -> MemberShareSnapshot {
        MemberShareSnapshotStore.snapshot(
            from: club, context: context, authorMemberID: localMemberID, authorName: "Eve", includeClubMeta: false
        )
    }

    private func merge(_ remote: MemberShareSnapshot, into club: BookClub, context: ModelContext) throws {
        try MemberShareSnapshotStore.merge(
            snapshots: [remote], localSnapshot: localSnapshot(of: club, context: context),
            into: club, context: context, localMemberID: localMemberID,
            notify: { _ in }, updateMeetingReminders: { _, _ in }
        )
    }

    private func promptIDs(in context: ModelContext) throws -> [String] {
        try context.fetch(FetchDescriptor<DiscussionPrompt>()).map(\.promptID).sorted()
    }
}

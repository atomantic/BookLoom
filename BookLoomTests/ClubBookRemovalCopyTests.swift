import XCTest
@testable import BookLoom

/// The confirmation copy that warns members a club book removal deletes
/// everyone's ratings, notes and discussion prompts.
final class ClubBookRemovalCopyTests: XCTestCase {
    func testMoveToImportsWarnsAboutEveryMemberAndReAddingDoesNotRestore() {
        let message = ClubBookRemovalCopy.moveToImportsMessage
        XCTAssertTrue(message.contains("for every member"))
        XCTAssertTrue(message.contains("everyone's ratings, notes and discussion prompts"))
        XCTAssertTrue(message.contains("Adding it again from Imports won't bring them back"))
    }

    func testDeleteProposalWarnsAboutRatingsNotesAndPrompts() {
        let message = ClubBookRemovalCopy.deleteProposalMessage
        XCTAssertTrue(message.contains("for every member"))
        XCTAssertTrue(message.contains("everyone's ratings, notes and discussion prompts"))
        XCTAssertTrue(message.contains("This can't be undone"))
    }
}

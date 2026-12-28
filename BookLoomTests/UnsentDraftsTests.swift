import SwiftData
import XCTest
@testable import BookLoom

@MainActor
final class UnsentDraftsTests: XCTestCase {
    func test_draftsStayWithTheirBookAndKindUntilCleared() throws {
        let container = try ModelContainer(
            for: BookLoomApp.appSchema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)]
        )
        let dune = BookSubmission(title: "Dune", author: "Frank Herbert")
        let emma = BookSubmission(title: "Emma", author: "Jane Austen")
        container.mainContext.insert(dune)
        container.mainContext.insert(emma)
        try container.mainContext.save()
        let drafts = UnsentDrafts()

        drafts.note(for: dune).wrappedValue = "Sandworms"
        XCTAssertEqual(drafts.note(for: dune).wrappedValue, "Sandworms")
        XCTAssertEqual(drafts.question(for: dune).wrappedValue, "", "A note is not a question")
        XCTAssertEqual(drafts.note(for: emma).wrappedValue, "", "A draft stays on its book")

        drafts.question(for: dune).wrappedValue = "Who controls the spice?"
        drafts.note(for: emma).wrappedValue = "Matchmaking"

        // The screens clear a field once its text is saved.
        drafts.note(for: dune).wrappedValue = ""
        XCTAssertEqual(drafts.note(for: dune).wrappedValue, "")
        XCTAssertEqual(drafts.question(for: dune).wrappedValue, "Who controls the spice?")
        XCTAssertEqual(drafts.note(for: emma).wrappedValue, "Matchmaking")

        drafts.question(for: dune).wrappedValue = ""
        XCTAssertEqual(drafts.question(for: dune).wrappedValue, "")
    }
}

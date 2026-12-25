import SwiftData
import XCTest
@testable import BookLoom

/// Covers the Shelf persistence boundary. Clubs are left unshared so
/// `SharedClubSync.saveAndPublish` performs only the local `context.save()`
/// without touching CloudKit. Persisted state is read back through a fresh
/// `ModelContext`.
@MainActor
final class LibraryMutationServiceTests: XCTestCase {
    private func makeContainer(_ configuration: ModelConfiguration) throws -> ModelContainer {
        try ModelContainer(for: BookLoomApp.appSchema, configurations: [configuration])
    }

    private func makeInMemoryContainer() throws -> ModelContainer {
        try makeContainer(ModelConfiguration(schema: BookLoomApp.appSchema, isStoredInMemoryOnly: true))
    }

    /// Writes `seed` to an on-disk store, then reopens it read-only so that
    /// every later `save()` genuinely fails.
    private func makeReadOnlyContainer(seed: (ModelContext) -> Void) throws -> ModelContainer {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LibraryMutationServiceTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("library.store")

        let writable = try makeContainer(
            ModelConfiguration(schema: BookLoomApp.appSchema, url: url, cloudKitDatabase: .none)
        )
        let context = ModelContext(writable)
        seed(context)
        try context.save()

        return try makeContainer(
            ModelConfiguration(schema: BookLoomApp.appSchema, url: url, allowsSave: false, cloudKitDatabase: .none)
        )
    }

    private func persisted<Model: PersistentModel>(_ type: Model.Type, in container: ModelContainer) throws -> [Model] {
        try ModelContext(container).fetch(FetchDescriptor<Model>())
    }

    private func makeDraft(title: String = "Piranesi") -> AddBookDraft {
        var draft = AddBookDraft()
        draft.title = title
        draft.author = "Susanna Clarke"
        return draft
    }

    private func makeMatchedDraft(externalID: String, isbn: String? = nil) -> AddBookDraft {
        var draft = makeDraft()
        draft.apply(BookMetadataCandidate(
            provider: .openLibrary,
            externalID: externalID,
            title: "Piranesi",
            authors: ["Susanna Clarke"],
            publishedYear: 2020,
            isbn: isbn,
            coverURL: URL(string: "https://covers.openlibrary.org/b/id/1-L.jpg"),
            description: "A house.",
            sourceURL: nil
        ))
        return draft
    }

    private func addBook(
        _ action: AddBookComposerAction,
        draft: AddBookDraft? = nil,
        club: BookClub?,
        context: ModelContext
    ) throws -> LibraryBook {
        try LibraryMutationService.addBook(
            from: draft ?? makeDraft(),
            action: action,
            activeClub: club,
            memberID: "member-1",
            memberName: "Alex",
            context: context
        )
    }

    private func assertRollsBack(
        _ operation: String,
        context: ModelContext,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ mutation: () throws -> Void
    ) {
        XCTAssertThrowsError(try mutation(), file: file, line: line) { error in
            XCTAssertEqual((error as? LibraryMutationError)?.operation, operation, file: file, line: line)
        }
        XCTAssertFalse(context.hasChanges, "the failed mutation should not linger", file: file, line: line)
    }

    // MARK: - Successful mutations

    func test_addBookLibraryOnlyPersistsOnlyTheBookEvenWithAnActiveClub() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let club = BookClub(name: "Tuesday")
        context.insert(club)

        let book = try addBook(.libraryOnly, club: club, context: context)

        XCTAssertEqual(try persisted(LibraryBook.self, in: container).map(\.libraryID), [book.libraryID])
        XCTAssertTrue(try persisted(BookSubmission.self, in: container).isEmpty)
    }

    func test_addBookClubProposedPersistsBookAndSubmission() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let club = BookClub(name: "Tuesday")
        context.insert(club)

        _ = try addBook(.clubProposed, club: club, context: context)

        XCTAssertEqual(try persisted(LibraryBook.self, in: container).map(\.title), ["Piranesi"])
        let submissions = try persisted(BookSubmission.self, in: container)
        XCTAssertEqual(submissions.map(\.title), ["Piranesi"])
        XCTAssertEqual(submissions.first?.status, .proposed)
        XCTAssertEqual(submissions.first?.submittedByMemberID, "member-1")
        XCTAssertEqual(submissions.first?.bookClub?.name, "Tuesday")
    }

    // MARK: - Reusing a Shelf book

    func test_addBookReusesTheShelfBookAcrossShelfAndClubAdds() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let club = BookClub(name: "Tuesday")
        context.insert(club)
        let draft = makeMatchedDraft(externalID: "OL1")

        let first = try addBook(.libraryOnly, draft: draft, club: nil, context: context)
        let fromShelf = try addBook(.libraryOnly, draft: draft, club: nil, context: context)
        let fromClub = try addBook(.clubProposed, draft: draft, club: club, context: context)

        XCTAssertEqual(try persisted(LibraryBook.self, in: container).map(\.libraryID), [first.libraryID])
        XCTAssertEqual(fromShelf.libraryID, first.libraryID)
        XCTAssertEqual(fromClub.libraryID, first.libraryID)
        XCTAssertEqual(try persisted(BookSubmission.self, in: container).count, 1)
    }

    func test_addBookLeavesTheMatchedBookUnchangedAndSubmitsToTheGivenClub() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let club = BookClub(name: "Tuesday")
        let otherClub = BookClub(name: "Friday")
        let owned = LibraryBook(title: "My Piranesi", externalProvider: BookMetadataProvider.openLibrary.rawValue, externalID: "OL1")
        owned.shelfLocation = "Study"
        owned.isOnLoan = true
        owned.loanedTo = "Sam"
        owned.purchasePriceCents = 2_800
        owned.privateNotes = "Signed by a friend"
        context.insert(club)
        context.insert(otherClub)
        context.insert(owned)
        try context.save()
        let updatedAt = owned.updatedAt

        _ = try addBook(.clubCompleted, draft: makeMatchedDraft(externalID: "OL1"), club: club, context: context)

        let books = try persisted(LibraryBook.self, in: container)
        XCTAssertEqual(books.count, 1)
        let book = try XCTUnwrap(books.first)
        XCTAssertEqual(book.title, "My Piranesi")
        XCTAssertEqual(book.coverURL, "")
        XCTAssertEqual(book.shelfLocation, "Study")
        XCTAssertTrue(book.isOnLoan)
        XCTAssertEqual(book.loanedTo, "Sam")
        XCTAssertEqual(book.purchasePriceCents, 2_800)
        XCTAssertEqual(book.privateNotes, "Signed by a friend")
        XCTAssertEqual(book.updatedAt, updatedAt)
        let submissions = try persisted(BookSubmission.self, in: container)
        XCTAssertEqual(submissions.map { $0.bookClub?.name }, ["Tuesday"])
        XCTAssertEqual(submissions.first?.status, .completed)
    }

    func test_addBookMatchesISBNIgnoringPunctuation() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let owned = LibraryBook(title: "Piranesi", isbn: "978-1-63557-563-7")
        context.insert(owned)
        try context.save()
        var draft = makeDraft()
        draft.isbn = " 9781635575637 "

        let book = try addBook(.libraryOnly, draft: draft, club: nil, context: context)

        XCTAssertEqual(book.libraryID, owned.libraryID)
        XCTAssertEqual(try persisted(LibraryBook.self, in: container).count, 1)
    }

    func test_addBookNeverMatchesOnBlankIdentityOrTitleAndAuthor() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        context.insert(LibraryBook(title: "Piranesi", author: "Susanna Clarke"))
        context.insert(LibraryBook(title: "Piranesi", author: "Susanna Clarke", isbn: "unknown", externalID: "OL1"))
        try context.save()
        var draft = makeDraft()
        draft.isbn = "n/a"

        _ = try addBook(.libraryOnly, draft: draft, club: nil, context: context)
        _ = try addBook(.libraryOnly, draft: makeMatchedDraft(externalID: ""), club: nil, context: context)
        _ = try addBook(.libraryOnly, draft: makeMatchedDraft(externalID: "OL1"), club: nil, context: context)

        XCTAssertEqual(try persisted(LibraryBook.self, in: container).count, 5)
    }

    func test_savePendingImportPersistsBook() throws {
        let container = try makeInMemoryContainer()
        var item = SharedImportInbox.PendingImport(
            url: try XCTUnwrap(URL(string: "https://www.goodreads.com/book/show/50202953")),
            enqueuedAt: .now
        )
        item.title = "Piranesi"

        let book = try LibraryMutationService.savePendingImport(item, context: ModelContext(container))

        let books = try persisted(LibraryBook.self, in: container)
        XCTAssertEqual(books.map(\.libraryID), [book.libraryID])
        XCTAssertEqual(books.first?.title, "Piranesi")
        XCTAssertEqual(books.first?.sourceURLString, item.url.absoluteString)
    }

    func test_deleteRemovesOnlyTheGivenBooks() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let doomed = LibraryBook(title: "Doomed")
        context.insert(doomed)
        context.insert(LibraryBook(title: "Kept"))
        try context.save()

        try LibraryMutationService.delete([doomed], context: context)

        XCTAssertEqual(try persisted(LibraryBook.self, in: container).map(\.title), ["Kept"])
    }

    func test_addToClubPersistsSubmission() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let club = BookClub(name: "Tuesday")
        let book = LibraryBook(title: "Piranesi", author: "Susanna Clarke")
        context.insert(club)
        context.insert(book)

        try LibraryMutationService.addToClub(
            book,
            club: club,
            memberID: "member-1",
            memberName: "Alex",
            context: context
        )

        let submissions = try persisted(BookSubmission.self, in: container)
        XCTAssertEqual(submissions.map(\.title), ["Piranesi"])
        XCTAssertEqual(submissions.first?.author, "Susanna Clarke")
        XCTAssertEqual(submissions.first?.submittedBy, "Alex")
        XCTAssertEqual(submissions.first?.bookClub?.name, "Tuesday")
    }

    // MARK: - Failed saves

    func test_failedLibraryAddRollsBackTheBook() throws {
        let container = try makeReadOnlyContainer { _ in }
        let context = ModelContext(container)

        assertRollsBack("save this book", context: context) {
            _ = try addBook(.libraryOnly, club: nil, context: context)
        }

        XCTAssertTrue(try context.fetch(FetchDescriptor<LibraryBook>()).isEmpty)
        XCTAssertTrue(try persisted(LibraryBook.self, in: container).isEmpty)
    }

    func test_failedDeleteRestoresTheBook() throws {
        let container = try makeReadOnlyContainer { $0.insert(LibraryBook(title: "Kept")) }
        let context = ModelContext(container)
        let books = try context.fetch(FetchDescriptor<LibraryBook>())

        assertRollsBack("delete this book", context: context) {
            try LibraryMutationService.delete(books, context: context)
        }

        XCTAssertEqual(try context.fetch(FetchDescriptor<LibraryBook>()).map(\.title), ["Kept"])
    }

    func test_failedClubAddRollsBackBookAndSubmission() throws {
        let container = try makeReadOnlyContainer { $0.insert(BookClub(name: "Tuesday")) }
        let context = ModelContext(container)
        let club = try XCTUnwrap(context.fetch(FetchDescriptor<BookClub>()).first)

        assertRollsBack("save this book and update the club", context: context) {
            _ = try addBook(.clubProposed, club: club, context: context)
        }

        XCTAssertTrue(try context.fetch(FetchDescriptor<LibraryBook>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<BookSubmission>()).isEmpty)
        XCTAssertTrue((club.submissions ?? []).isEmpty)
    }

    func test_retryingAFailedClubAddLeavesNothingPending() throws {
        let container = try makeReadOnlyContainer {
            $0.insert(BookClub(name: "Tuesday"))
            $0.insert(LibraryBook(title: "Piranesi", externalProvider: BookMetadataProvider.openLibrary.rawValue, externalID: "OL1"))
        }
        let context = ModelContext(container)
        let club = try XCTUnwrap(context.fetch(FetchDescriptor<BookClub>()).first)

        for _ in 1...2 {
            assertRollsBack("save this book and update the club", context: context) {
                _ = try addBook(.clubProposed, draft: makeMatchedDraft(externalID: "OL1"), club: club, context: context)
            }
        }

        XCTAssertEqual(try context.fetch(FetchDescriptor<LibraryBook>()).map(\.title), ["Piranesi"])
        XCTAssertTrue(try context.fetch(FetchDescriptor<BookSubmission>()).isEmpty)
        XCTAssertTrue((club.submissions ?? []).isEmpty)
    }
}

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

    private func addBook(
        _ action: AddBookComposerAction,
        club: BookClub?,
        context: ModelContext
    ) throws -> LibraryBook {
        try LibraryMutationService.addBook(
            from: makeDraft(),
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

    func test_addBookClubProposedWithPersistedClubPreservesConcurrentSubmissions() throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let club = BookClub(name: "Tuesday")
        context.insert(club)
        try context.save()
        // Preload the caller's cached submissions before another context writes.
        XCTAssertTrue((club.submissions ?? []).isEmpty)

        let otherContext = ModelContext(container)
        otherContext.autosaveEnabled = false
        let otherClub = try XCTUnwrap(otherContext.model(for: club.persistentModelID) as? BookClub)
        let concurrentSubmission = BookSubmission(
            title: "Jonathan Strange",
            author: "Susanna Clarke",
            submittedBy: "Sam",
            submittedByMemberID: "member-2"
        )
        otherClub.addSubmission(concurrentSubmission)
        otherContext.insert(concurrentSubmission)
        try otherContext.save()

        let book = try addBook(.clubProposed, club: club, context: context)

        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(try context.fetch(FetchDescriptor<LibraryBook>()).map(\.libraryID), [book.libraryID])
        XCTAssertEqual(
            Set(try context.fetch(FetchDescriptor<BookSubmission>()).map(\.title)),
            ["Jonathan Strange", "Piranesi"]
        )
        let persistedClubs = try persisted(BookClub.self, in: container)
        XCTAssertEqual(
            Set((persistedClubs.first?.submissions ?? []).map(\.title)),
            ["Jonathan Strange", "Piranesi"]
        )
    }

    func test_addToClubWithPersistedClubPreservesConcurrentSubmissions() throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let club = BookClub(name: "Tuesday")
        let book = LibraryBook(title: "Piranesi", author: "Susanna Clarke")
        context.insert(club)
        context.insert(book)
        try context.save()
        // Preload the caller's cached submissions before another context writes.
        XCTAssertTrue((club.submissions ?? []).isEmpty)

        let otherContext = ModelContext(container)
        otherContext.autosaveEnabled = false
        let otherClub = try XCTUnwrap(otherContext.model(for: club.persistentModelID) as? BookClub)
        let concurrentSubmission = BookSubmission(
            title: "Jonathan Strange",
            author: "Susanna Clarke",
            submittedBy: "Sam",
            submittedByMemberID: "member-2"
        )
        otherClub.addSubmission(concurrentSubmission)
        otherContext.insert(concurrentSubmission)
        try otherContext.save()

        try LibraryMutationService.addToClub(
            book,
            club: club,
            memberID: "member-1",
            memberName: "Alex",
            context: context
        )

        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(
            Set(try context.fetch(FetchDescriptor<BookSubmission>()).map(\.title)),
            ["Jonathan Strange", "Piranesi"]
        )
        let persistedClubs = try persisted(BookClub.self, in: container)
        XCTAssertEqual(
            Set((persistedClubs.first?.submissions ?? []).map(\.title)),
            ["Jonathan Strange", "Piranesi"]
        )
    }

    func test_failedPendingImportRollsBackTheBook() throws {
        let container = try makeReadOnlyContainer { _ in }
        let context = ModelContext(container)
        var item = SharedImportInbox.PendingImport(
            url: try XCTUnwrap(URL(string: "https://www.goodreads.com/book/show/50202953")),
            enqueuedAt: .now
        )
        item.title = "Piranesi"

        assertRollsBack("save this import to your Shelf", context: context) {
            _ = try LibraryMutationService.savePendingImport(item, context: context)
        }

        XCTAssertTrue(try context.fetch(FetchDescriptor<LibraryBook>()).isEmpty)
        XCTAssertTrue(try persisted(LibraryBook.self, in: container).isEmpty)
    }

    func test_failedAddToClubRollsBackTheSubmission() throws {
        let container = try makeReadOnlyContainer {
            $0.insert(BookClub(name: "Tuesday"))
            $0.insert(LibraryBook(title: "Piranesi", author: "Susanna Clarke"))
        }
        let context = ModelContext(container)
        let club = try XCTUnwrap(context.fetch(FetchDescriptor<BookClub>()).first)
        let book = try XCTUnwrap(context.fetch(FetchDescriptor<LibraryBook>()).first)

        assertRollsBack("add this book to the club", context: context) {
            try LibraryMutationService.addToClub(
                book,
                club: club,
                memberID: "member-1",
                memberName: "Alex",
                context: context
            )
        }

        XCTAssertTrue(try context.fetch(FetchDescriptor<BookSubmission>()).isEmpty)
        XCTAssertTrue((club.submissions ?? []).isEmpty)
    }

    func test_addToDeletedClubReturnsRecoverableErrorWithoutInserting() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let club = BookClub(name: "Deleted Club")
        context.insert(club)
        try context.save()

        let deleter = ModelContext(container)
        deleter.autosaveEnabled = false
        let persistedClub = try XCTUnwrap(deleter.fetch(FetchDescriptor<BookClub>()).first)
        deleter.delete(persistedClub)
        try deleter.save()

        assertRollsBack("save this book and update the club", context: context) {
            _ = try addBook(.clubProposed, club: club, context: context)
        }

        XCTAssertTrue(try persisted(LibraryBook.self, in: container).isEmpty)
        XCTAssertTrue(try persisted(BookSubmission.self, in: container).isEmpty)
    }
}

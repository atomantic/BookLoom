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

    /// Writes `seed` to a new on-disk store and returns its URL.
    private func makeSeededStoreURL(seed: (ModelContext) -> Void) throws -> URL {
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
        return url
    }

    /// Writes `seed` to an on-disk store, then reopens it read-only so that
    /// every later `save()` genuinely fails.
    private func makeReadOnlyContainer(seed: (ModelContext) -> Void) throws -> ModelContainer {
        let url = try makeSeededStoreURL(seed: seed)
        return try makeContainer(
            ModelConfiguration(schema: BookLoomApp.appSchema, url: url, allowsSave: false, cloudKitDatabase: .none)
        )
    }

    /// A club with two submissions, a Lena vote, an attending RSVP and a
    /// two-star rating from Lena on "Piranesi".
    private func seedMemberContributions(_ context: ModelContext) {
        let club = BookClub(name: "Tuesday")
        context.insert(club)
        let book = BookSubmission(title: "Piranesi")
        let other = BookSubmission(title: "Other")
        context.insert(book)
        context.insert(other)
        club.addSubmission(book)
        club.addSubmission(other)

        let poll = SelectionPoll(title: "Next", candidates: [book, other])
        context.insert(poll)
        club.addSelectionPoll(poll)
        _ = poll.replaceVote(memberID: "member-lena", memberName: "Lena", rankedSubmissionIDs: [book.selectionID])

        let meeting = ClubMeeting(title: "Meet")
        context.insert(meeting)
        club.addMeeting(meeting)
        _ = meeting.upsertRSVP(memberID: "member-lena", memberName: "Lena", status: .attending)

        let rating = Rating(memberID: "member-lena", memberName: "Lena", stars: 2)
        context.insert(rating)
        rating.submission = book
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
        context: ModelContext,
        existingChoice: AddBookShelfChoice = .addNew
    ) throws -> LibraryBook {
        try LibraryMutationService.addBook(
            from: draft ?? makeDraft(),
            action: action,
            activeClub: club,
            memberID: "member-1",
            memberName: "Alex",
            context: context,
            existingChoice: existingChoice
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

    // MARK: - Shelf detail saves

    func test_detailCoverSaveCommitsPriceDraftAndPrunesPreviousCover() async throws {
        let cover = try await storeDetailTestCover()
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let book = LibraryBook(title: "Piranesi", coverURL: cover.absoluteString)
        book.purchasePriceCents = 2_800
        context.insert(book)
        try context.save()

        var draft = ShelfPriceDraft(book)
        draft.type("30", into: book)
        let editor = LibraryBookEditor(book)
        XCTAssertNil(editor.applyCoverChangeAndSave("", in: context, priceDraft: &draft))

        let saved = try XCTUnwrap(persisted(LibraryBook.self, in: container).first)
        XCTAssertEqual(saved.coverURL, "")
        XCTAssertEqual(saved.purchasePriceCents, 3_000)
        XCTAssertEqual(draft.text, "30")
        let remainingCover = await BookCoverCache.shared.cachedData(for: cover)
        XCTAssertNil(remainingCover)

        draft.type("4", into: book)
        draft.type("4x", into: book)
        XCTAssertEqual(book.purchasePriceCents, 3_000, "The committed price is now the fallback")
    }

    func test_detailCoverSaveFailureRestoresPriceDraftAndKeepsPreviousCover() async throws {
        let cover = try await storeDetailTestCover()
        let container = try makeReadOnlyContainer { context in
            let book = LibraryBook(title: "Piranesi", coverURL: cover.absoluteString)
            book.purchasePriceCents = 2_800
            context.insert(book)
        }
        let context = ModelContext(container)
        let book = try XCTUnwrap(context.fetch(FetchDescriptor<LibraryBook>()).first)
        var draft = ShelfPriceDraft(book)
        let committedPriceText = draft.text
        draft.type("30", into: book)

        let editor = LibraryBookEditor(book)
        let error = editor.applyCoverChangeAndSave("", in: context, priceDraft: &draft)
        XCTAssertEqual(error?.operation, "save your Shelf changes")
        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(book.coverURL, cover.absoluteString)
        XCTAssertEqual(book.purchasePriceCents, 2_800)
        XCTAssertEqual(draft.text, committedPriceText)
        let remainingCover = await BookCoverCache.shared.cachedData(for: cover)
        XCTAssertNotNil(remainingCover)

        draft.type("4", into: book)
        draft.type("4x", into: book)
        XCTAssertEqual(book.purchasePriceCents, 2_800, "The draft falls back to the restored price")
    }

    private func storeDetailTestCover() async throws -> URL {
        let identifier = "test-\(UUID().uuidString)"
        let stored = await BookCoverCache.shared.storeManual(data: Data([1]), identifier: identifier)
        let url = try XCTUnwrap(stored)
        addTeardownBlock { BookCoverCache.shared.removeManual(identifier: identifier) }
        return url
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
        let fromShelf = try addBook(
            .libraryOnly, draft: draft, club: nil, context: context,
            existingChoice: .keep(first.persistentModelID)
        )
        let fromClub = try addBook(
            .clubProposed, draft: draft, club: club, context: context,
            existingChoice: .keep(first.persistentModelID)
        )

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

        _ = try addBook(
            .clubCompleted, draft: makeMatchedDraft(externalID: "OL1"), club: club, context: context,
            existingChoice: .keep(owned.persistentModelID)
        )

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

        let book = try addBook(
            .libraryOnly, draft: draft, club: nil, context: context,
            existingChoice: .keep(owned.persistentModelID)
        )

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

    func test_addNewThrowsAndSavesNothingWhenAShelfMatchAppears() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        context.insert(LibraryBook(title: "My Piranesi", externalProvider: BookMetadataProvider.openLibrary.rawValue, externalID: "OL1"))
        try context.save()

        XCTAssertThrowsError(try addBook(.libraryOnly, draft: makeMatchedDraft(externalID: "OL1"), club: nil, context: context))

        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(try persisted(LibraryBook.self, in: container).map(\.title), ["My Piranesi"])
    }

    func test_matchPrefersProviderIdentityOverISBN() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let isbn = "9781526623290"
        let provider = BookMetadataProvider.openLibrary
        let providerMatch = LibraryBook(title: "Provider match", externalProvider: provider.rawValue, externalID: "OL1")
        context.insert(providerMatch)
        context.insert(LibraryBook(title: "ISBN match", isbn: isbn))
        try context.save()

        var draft = makeDraft()
        draft.apply(BookMetadataCandidate(
            provider: provider, externalID: "OL1", title: draft.title, authors: [draft.author],
            publishedYear: nil, isbn: isbn, coverURL: nil, description: nil, sourceURL: nil
        ))

        let match = try LibraryMutationService.existingShelfBook(matching: draft, context: context)
        XCTAssertEqual(match?.libraryID, providerMatch.libraryID)
    }

    func test_keepMatchedShelfCopyLeavesItUnchangedAndProposesTheDraft() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let book = LibraryBook(title: "My copy", isbn: "978-1-5266-2329-0")
        book.personalRatingStars = 2
        book.purchasePriceCents = 800
        let club = BookClub(name: "Tuesday")
        context.insert(book)
        context.insert(club)
        try context.save()
        let originalUpdatedAt = book.updatedAt

        var draft = makeDraft()
        draft.isbn = "9781526623290"
        draft.personalRatingStars = 5
        draft.isOnLoan = true
        let match = try XCTUnwrap(LibraryMutationService.existingShelfBook(matching: draft, context: context))
        let saved = try LibraryMutationService.addBook(
            from: draft, action: .clubProposed, activeClub: club,
            memberID: "member-1", memberName: "Alex", context: context,
            existingChoice: .keep(match.persistentModelID)
        )

        XCTAssertEqual(saved.libraryID, book.libraryID)
        let books = try persisted(LibraryBook.self, in: container)
        XCTAssertEqual(books.map(\.libraryID), [book.libraryID])
        XCTAssertEqual(books.first?.title, "My copy")
        XCTAssertEqual(books.first?.personalRatingStars, 2)
        XCTAssertEqual(books.first?.purchasePriceCents, 800)
        XCTAssertEqual(books.first?.isOnLoan, false)
        XCTAssertEqual(books.first?.updatedAt, originalUpdatedAt)
        let submissions = try persisted(BookSubmission.self, in: container)
        XCTAssertEqual(submissions.map(\.title), [draft.title])
        XCTAssertEqual(submissions.map(\.status), [.proposed])
    }

    func test_updateMatchedShelfCopySavesEnteredFieldsAndCompletedSubmission() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let book = LibraryBook(title: "My copy", author: "Saved author", isbn: "9781526623290")
        book.format = .paperback
        book.condition = .veryGood
        book.isSigned = true
        book.purchaseCurrencyCode = "USD"
        book.purchaseSource = "Local bookshop"
        book.shelfLocation = "Study"
        book.loanedTo = "Alex"
        book.isOnLoan = true
        let dueDate = Date(timeIntervalSince1970: 1_800_000_000)
        book.loanDueDate = dueDate
        let club = BookClub(name: "Tuesday")
        context.insert(book)
        context.insert(club)
        try context.save()

        var draft = makeDraft()
        draft.author = "  "
        draft.isbn = book.isbn
        draft.personalRatingStars = 4
        draft.priceText = CurrencyTextCodec.editableText(for: 1250)
        draft.isOnLoan = true
        try LibraryMutationService.addBook(
            from: draft, action: .clubCompleted, activeClub: club,
            memberID: "member-1", memberName: "Alex", context: context,
            existingChoice: .update(book.persistentModelID)
        )

        let books = try persisted(LibraryBook.self, in: container)
        XCTAssertEqual(books.map(\.libraryID), [book.libraryID])
        let copy = try XCTUnwrap(books.first)
        XCTAssertEqual(copy.title, draft.title)
        XCTAssertEqual(copy.author, "Saved author")
        XCTAssertEqual(copy.personalRatingStars, 4)
        XCTAssertTrue(copy.didRead)
        XCTAssertEqual(copy.purchasePriceCents, 1250)
        XCTAssertEqual(copy.purchaseSource, "Local bookshop")
        XCTAssertEqual(copy.shelfLocation, "Study")
        XCTAssertEqual(copy.format, .paperback)
        XCTAssertEqual(copy.condition, .veryGood)
        XCTAssertTrue(copy.isSigned)
        XCTAssertTrue(copy.isOnLoan)
        XCTAssertEqual(copy.loanedTo, "Alex")
        XCTAssertEqual(copy.loanDueDate, dueDate)
        let submissions = try persisted(BookSubmission.self, in: container)
        XCTAssertEqual(submissions.map(\.status), [.completed])
        XCTAssertNotNil(submissions.first?.completedAt)
    }

    func test_updateMatchedShelfCopyRollsBackWhenTheClubSaveFails() throws {
        let container = try makeReadOnlyContainer { context in
            let book = LibraryBook(title: "My copy", isbn: "9781526623290")
            book.purchasePriceCents = 800
            context.insert(book)
            context.insert(BookClub(name: "Tuesday"))
        }
        let context = ModelContext(container)
        let book = try XCTUnwrap(context.fetch(FetchDescriptor<LibraryBook>()).first)
        let club = try XCTUnwrap(context.fetch(FetchDescriptor<BookClub>()).first)
        var draft = makeDraft()
        draft.isbn = book.isbn
        draft.personalRatingStars = 5
        draft.isOnLoan = true
        draft.loanedTo = "Morgan"

        assertRollsBack("save this book and update the club", context: context) {
            try LibraryMutationService.addBook(
                from: draft, action: .clubProposed, activeClub: club,
                memberID: "member-1", memberName: "Alex", context: context,
                existingChoice: .update(book.persistentModelID)
            )
        }

        XCTAssertEqual(book.title, "My copy")
        XCTAssertEqual(book.personalRatingStars, 0)
        XCTAssertFalse(book.didRead)
        XCTAssertFalse(book.isOnLoan)
        XCTAssertEqual(book.loanedTo, "")
        XCTAssertEqual(book.purchasePriceCents, 800)
        XCTAssertTrue(try persisted(BookSubmission.self, in: container).isEmpty)
        XCTAssertEqual(try persisted(LibraryBook.self, in: container).map(\.title), ["My copy"])
    }

    func test_staleShelfChoiceDoesNotUpdateDifferentCopyOrCreateProposal() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let first = LibraryBook(title: "First match", isbn: "9781526623290")
        let club = BookClub(name: "Tuesday")
        context.insert(first)
        context.insert(club)
        try context.save()
        let selectedID = first.persistentModelID
        context.delete(first)
        context.insert(LibraryBook(title: "Replacement", isbn: "9781526623290"))
        try context.save()

        var draft = makeDraft()
        draft.isbn = "9781526623290"
        XCTAssertThrowsError(try LibraryMutationService.addBook(
            from: draft, action: .clubProposed, activeClub: club,
            memberID: "member-1", memberName: "Alex", context: context,
            existingChoice: .update(selectedID)
        ))

        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(try persisted(LibraryBook.self, in: container).map(\.title), ["Replacement"])
        XCTAssertTrue(try persisted(BookSubmission.self, in: container).isEmpty)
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

    func test_addToClubPublishesCommittedSubmissionAndSubsequentRenameFromLiveContext() async throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let club = BookClub(name: "Tuesday")
        club.shareIsActive = true
        context.insert(club)
        try context.save()
        XCTAssertFalse(context.hasChanges)
        XCTAssertNotNil(club.persistentModelID.storeIdentifier)
        XCTAssertTrue((club.submissions ?? []).isEmpty)

        let zone = club.cloudZoneName
        defer { PendingPublishStore.remove(zone) }
        let service = ClubMutationSnapshotService()
        let book = LibraryBook(title: "Piranesi", author: "Susanna Clarke")
        try LibraryMutationService.addToClub(book, club: club, memberID: "member-1", memberName: "Alex", context: context) {
            queuedClub, queuedContext, memberID, memberName in
            XCTAssertTrue(queuedClub === club)
            XCTAssertTrue(queuedContext === context)
            SharedClubSync.publishIfNeeded(
                queuedClub, context: queuedContext, localMemberID: memberID, localMemberName: memberName,
                service: service, isEnabled: true
            )
        }
        XCTAssertEqual(try context.fetch(FetchDescriptor<BookSubmission>()).map(\.title), ["Piranesi"])
        club.name = "Wednesday"
        try context.save()

        let published = await SharedClubSync.waitForPendingPublishes(zoneName: zone)
        XCTAssertTrue(published)
        XCTAssertEqual(service.snapshots.count, 1)
        XCTAssertEqual(service.snapshots.first?.clubMeta?.name, "Wednesday")
        XCTAssertEqual(service.snapshots.first?.submissions.map(\.title), ["Piranesi"])

        // The first publish saved the club; the book must survive into the next.
        SharedClubSync.publishIfNeeded(
            club, context: context, localMemberID: "member-1", localMemberName: "Alex",
            service: service, isEnabled: true
        )
        let republished = await SharedClubSync.waitForPendingPublishes(zoneName: zone)
        XCTAssertTrue(republished)
        XCTAssertEqual(service.snapshots.count, 2)
        XCTAssertEqual(service.snapshots.last?.submissions.map(\.title), ["Piranesi"])
        XCTAssertEqual(
            try persisted(BookSubmission.self, in: container).map { $0.bookClub?.name },
            ["Wednesday"]
        )
    }

    // MARK: - Club links after a later club save

    /// Persists clubs and loads their `submissions` in the main context, as a
    /// visible club screen would, before a book is added.
    private func insertLoadedClubs(_ names: [String], context: ModelContext) throws -> [BookClub] {
        let clubs = names.map { BookClub(name: $0) }
        clubs.forEach(context.insert)
        try context.save()
        for club in clubs {
            XCTAssertTrue((club.submissions ?? []).isEmpty)
        }
        return clubs
    }

    private func assertStoredLinksSurviveClubSaves(
        _ clubs: [BookClub],
        container: ModelContainer,
        context: ModelContext,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        for club in clubs {
            club.lastSharedSnapshotAt = .now
            try context.save()
        }
        let fresh = ModelContext(container)
        let submissions = try fresh.fetch(FetchDescriptor<BookSubmission>())
        XCTAssertEqual(
            submissions.compactMap { $0.bookClub?.name }.sorted(),
            clubs.map(\.name).sorted(),
            file: file,
            line: line
        )
    }

    func test_addToClubKeepsTheStoredLinkWhenTheClubIsSavedAgain() throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let clubs = try insertLoadedClubs(["Tuesday"], context: context)

        try LibraryMutationService.addToClub(
            LibraryBook(title: "Piranesi", author: "Susanna Clarke"),
            club: clubs[0],
            memberID: "member-1",
            memberName: "Alex",
            context: context
        )

        try assertStoredLinksSurviveClubSaves(clubs, container: container, context: context)
    }

    func test_addBookKeepsTheStoredLinkWhenTheClubIsSavedAgain() throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let clubs = try insertLoadedClubs(["Tuesday"], context: context)

        _ = try addBook(.clubProposed, club: clubs[0], context: context)

        try assertStoredLinksSurviveClubSaves(clubs, container: container, context: context)
    }

    func test_saveGoodreadsImportKeepsBothStoredLinksWhenEachClubIsSavedAgain() throws {
        let container = try makeInMemoryContainer()
        let context = container.mainContext
        let clubs = try insertLoadedClubs(["Thursday", "Tuesday"], context: context)
        let (item, candidate) = try makeGoodreadsFixture()

        _ = try LibraryMutationService.saveGoodreadsImport(
            pendingItem: item,
            candidate: candidate,
            saveToShelf: true,
            destinationClubs: clubs,
            asRead: false,
            memberID: "member-1",
            memberName: "Alex",
            context: context
        )

        try assertStoredLinksSurviveClubSaves(clubs, container: container, context: context)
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

    func test_failedMemberEditsRollBackVoteRSVPRatingAndTitle() throws {
        let container = try makeReadOnlyContainer(seed: seedMemberContributions)
        let context = ModelContext(container)
        let books = try context.fetch(FetchDescriptor<BookSubmission>())
        let book = try XCTUnwrap(books.first { $0.title == "Piranesi" })
        let other = try XCTUnwrap(books.first { $0.title == "Other" })
        let club = try XCTUnwrap(context.fetch(FetchDescriptor<BookClub>()).first)
        let poll = try XCTUnwrap(club.selectionPolls?.first)
        let vote = try XCTUnwrap(poll.votes?.first)
        let meeting = try XCTUnwrap(club.meetings?.first)
        let rsvp = try XCTUnwrap(meeting.rsvps?.first)
        let rating = try XCTUnwrap(book.ratings?.first)

        _ = poll.replaceVote(memberID: "member-lena", memberName: "Lena", rankedSubmissionIDs: [other.selectionID])
        _ = meeting.upsertRSVP(memberID: "member-lena", memberName: "Lena", status: .declined, bringingNote: "Pie")
        rating.stars = 5
        book.title = "Edited Title"
        XCTAssertThrowsError(try context.saveOrRollback())
        XCTAssertFalse(context.hasChanges)

        XCTAssertEqual(vote.rankedSubmissionIDs, [book.selectionID])
        XCTAssertEqual(rsvp.status, .attending)
        XCTAssertEqual(rsvp.bringingNote, "")
        XCTAssertEqual(rating.stars, 2)
        XCTAssertEqual(book.title, "Piranesi")
    }

    func test_failedMemberEditsThenLaterSaveKeepsOriginalValuesOnDisk() throws {
        let url = try makeSeededStoreURL(seed: seedMemberContributions)
        let container = try makeContainer(
            ModelConfiguration(schema: BookLoomApp.appSchema, url: url, cloudKitDatabase: .none)
        )
        let context = ModelContext(container)
        let books = try context.fetch(FetchDescriptor<BookSubmission>())
        let book = try XCTUnwrap(books.first { $0.title == "Piranesi" })
        let other = try XCTUnwrap(books.first { $0.title == "Other" })
        let club = try XCTUnwrap(context.fetch(FetchDescriptor<BookClub>()).first)
        let poll = try XCTUnwrap(club.selectionPolls?.first)
        let vote = try XCTUnwrap(poll.votes?.first)
        let meeting = try XCTUnwrap(club.meetings?.first)
        let rsvp = try XCTUnwrap(meeting.rsvps?.first)
        let rating = try XCTUnwrap(book.ratings?.first)

        enum SimulatedSaveError: Error { case diskFull }
        _ = poll.replaceVote(memberID: "member-lena", memberName: "Lena", rankedSubmissionIDs: [other.selectionID])
        _ = meeting.upsertRSVP(memberID: "member-lena", memberName: "Lena", status: .declined, bringingNote: "Pie")
        rating.stars = 5
        book.title = "Edited Title"
        XCTAssertThrowsError(try context.saveOrRollback { throw SimulatedSaveError.diskFull })
        XCTAssertFalse(context.hasChanges)

        XCTAssertEqual(vote.rankedSubmissionIDs, [book.selectionID])
        XCTAssertEqual(rsvp.status, .attending)
        XCTAssertEqual(rsvp.bringingNote, "")
        XCTAssertEqual(rating.stars, 2)
        XCTAssertEqual(book.title, "Piranesi")

        // A later real save of other fields on the same rows must not write the rejected values.
        book.author = "Susanna Clarke"
        poll.title = "Next Pick"
        meeting.title = "Tuesday Meet"
        rating.memberName = "Lena B"
        try context.save()

        let fresh = ModelContext(container)
        let freshBook = try XCTUnwrap(fresh.fetch(FetchDescriptor<BookSubmission>()).first { $0.title == "Piranesi" })
        XCTAssertEqual(freshBook.author, "Susanna Clarke")
        let freshClub = try XCTUnwrap(fresh.fetch(FetchDescriptor<BookClub>()).first)
        let freshPoll = try XCTUnwrap(freshClub.selectionPolls?.first)
        XCTAssertEqual(freshPoll.title, "Next Pick")
        XCTAssertEqual(freshPoll.votes?.first?.rankedSubmissionIDs, [freshBook.selectionID])
        let freshMeeting = try XCTUnwrap(freshClub.meetings?.first)
        XCTAssertEqual(freshMeeting.title, "Tuesday Meet")
        XCTAssertEqual(freshMeeting.rsvps?.first?.status, .attending)
        XCTAssertEqual(freshMeeting.rsvps?.first?.bringingNote, "")
        let freshRating = try XCTUnwrap(freshBook.ratings?.first)
        XCTAssertEqual(freshRating.stars, 2)
        XCTAssertEqual(freshRating.memberName, "Lena B")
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

        let shelfBook = try XCTUnwrap(context.fetch(FetchDescriptor<LibraryBook>()).first)
        for _ in 1...2 {
            assertRollsBack("save this book and update the club", context: context) {
                _ = try addBook(
                    .clubProposed, draft: makeMatchedDraft(externalID: "OL1"), club: club, context: context,
                    existingChoice: .keep(shelfBook.persistentModelID)
                )
            }
        }

        XCTAssertEqual(try context.fetch(FetchDescriptor<LibraryBook>()).map(\.title), ["Piranesi"])
        XCTAssertTrue(try context.fetch(FetchDescriptor<BookSubmission>()).isEmpty)
        XCTAssertTrue((club.submissions ?? []).isEmpty)
    }

    // MARK: - Goodreads import saves

    private func makeGoodreadsFixture(
        urlString: String = "https://www.goodreads.com/book/show/50202953",
        externalID: String = "50202953",
        includeItemProvider: Bool = true
    ) throws -> (SharedImportInbox.PendingImport, BookMetadataCandidate) {
        let url = try XCTUnwrap(URL(string: urlString))
        var item = SharedImportInbox.PendingImport(url: url, enqueuedAt: .now)
        item.title = "Piranesi"
        item.author = "Susanna Clarke"
        if includeItemProvider {
            item.externalProvider = BookMetadataProvider.goodreads.rawValue
            item.externalID = externalID
        }
        let candidate = BookMetadataCandidate(
            provider: .goodreads,
            externalID: externalID,
            title: "Piranesi",
            authors: ["Susanna Clarke"],
            publishedYear: 2020,
            isbn: "9781635575637",
            coverURL: nil,
            description: "The House is infinite.",
            sourceURL: url
        )
        return (item, candidate)
    }

    func test_saveGoodreadsImportReusesShelfBookMatchingBySourceURL() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let (item, candidate) = try makeGoodreadsFixture()

        let existing = LibraryBook(
            title: "Piranesi",
            author: "Susanna Clarke",
            sourceURLString: item.url.absoluteString
        )
        context.insert(existing)
        try context.save()

        let saved = try LibraryMutationService.saveGoodreadsImport(
            pendingItem: item,
            candidate: candidate,
            saveToShelf: true,
            destinationClubs: [],
            asRead: true,
            memberID: "member-1",
            memberName: "Alex",
            context: context
        )

        let books = try persisted(LibraryBook.self, in: container)
        XCTAssertEqual(books.count, 1)
        XCTAssertEqual(saved?.libraryID, existing.libraryID)
        XCTAssertEqual(books.first?.libraryID, existing.libraryID)
        XCTAssertEqual(books.first?.didRead, true)
        XCTAssertEqual(books.first?.externalProvider, BookMetadataProvider.goodreads.rawValue)
        XCTAssertEqual(books.first?.externalID, "50202953")

        // A second import via a different URL reuses the same Shelf book via backfilled provider+ID.
        let (alternateItem, alternateCandidate) = try makeGoodreadsFixture(
            urlString: "https://www.goodreads.com/book/show/50202953-piranesi",
            includeItemProvider: false
        )
        let secondSaved = try LibraryMutationService.saveGoodreadsImport(
            pendingItem: alternateItem,
            candidate: alternateCandidate,
            saveToShelf: true,
            destinationClubs: [],
            asRead: false,
            memberID: "member-1",
            memberName: "Alex",
            context: context
        )

        let booksAfterSecondImport = try persisted(LibraryBook.self, in: container)
        XCTAssertEqual(booksAfterSecondImport.count, 1)
        XCTAssertEqual(secondSaved?.libraryID, existing.libraryID)
    }

    func test_saveGoodreadsImportReusesShelfBookMatchingByProviderAndExternalID() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let (item, candidate) = try makeGoodreadsFixture(
            urlString: "https://www.goodreads.com/book/show/50202953-piranesi",
            includeItemProvider: false
        )

        let existing = LibraryBook(
            title: "Piranesi",
            author: "Susanna Clarke",
            externalProvider: BookMetadataProvider.goodreads.rawValue,
            externalID: "50202953"
        )
        context.insert(existing)
        try context.save()

        let saved = try LibraryMutationService.saveGoodreadsImport(
            pendingItem: item,
            candidate: candidate,
            saveToShelf: true,
            destinationClubs: [],
            asRead: false,
            memberID: "member-1",
            memberName: "Alex",
            context: context
        )

        let books = try persisted(LibraryBook.self, in: container)
        XCTAssertEqual(books.count, 1)
        XCTAssertEqual(saved?.libraryID, existing.libraryID)
        XCTAssertEqual(books.first?.libraryID, existing.libraryID)
    }

    func test_saveGoodreadsImportPrefersExactCandidateIdentityOverLegacyURLRow() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let (item, candidate) = try makeGoodreadsFixture()

        let legacyByURL = LibraryBook(
            title: "Piranesi (Legacy)",
            author: "Susanna Clarke",
            sourceURLString: item.url.absoluteString
        )
        let exactByID = LibraryBook(
            title: "Piranesi",
            author: "Susanna Clarke",
            externalProvider: BookMetadataProvider.goodreads.rawValue,
            externalID: "50202953"
        )
        context.insert(legacyByURL)
        context.insert(exactByID)
        try context.save()

        let saved = try LibraryMutationService.saveGoodreadsImport(
            pendingItem: item,
            candidate: candidate,
            saveToShelf: true,
            destinationClubs: [],
            asRead: true,
            memberID: "member-1",
            memberName: "Alex",
            context: context
        )

        XCTAssertEqual(saved?.libraryID, exactByID.libraryID)
        let books = try persisted(LibraryBook.self, in: container)
        XCTAssertEqual(books.count, 2)
        let persistedLegacy = try XCTUnwrap(books.first { $0.libraryID == legacyByURL.libraryID })
        let persistedExact = try XCTUnwrap(books.first { $0.libraryID == exactByID.libraryID })
        XCTAssertEqual(persistedLegacy.externalProvider, "")
        XCTAssertEqual(persistedLegacy.externalID, "")
        XCTAssertTrue(persistedExact.didRead)
    }

    func test_saveGoodreadsImportFillsProviderOnBookSavedBeforeDetailsLoaded() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let (item, candidate) = try makeGoodreadsFixture()

        // Saved from the share extension before metadata loaded: no provider yet.
        let early = try LibraryMutationService.savePendingImport(
            SharedImportInbox.PendingImport(url: item.url, enqueuedAt: .now),
            context: context
        )
        XCTAssertEqual(early.externalProvider, "")

        let saved = try LibraryMutationService.saveGoodreadsImport(
            pendingItem: item,
            candidate: candidate,
            saveToShelf: true,
            destinationClubs: [],
            asRead: false,
            memberID: "member-1",
            memberName: "Alex",
            context: context
        )

        let books = try persisted(LibraryBook.self, in: container)
        XCTAssertEqual(books.count, 1)
        XCTAssertEqual(saved?.libraryID, early.libraryID)
        XCTAssertEqual(books.first?.externalProvider, BookMetadataProvider.goodreads.rawValue)
        XCTAssertEqual(books.first?.externalID, "50202953")
    }

    func test_saveGoodreadsImportFillsEmptyFieldsOfBlankShelfBook() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let (item, fixture) = try makeGoodreadsFixture()
        let candidate = BookMetadataCandidate(
            provider: fixture.provider,
            externalID: fixture.externalID,
            title: fixture.title,
            authors: fixture.authors,
            publishedYear: fixture.publishedYear,
            isbn: fixture.isbn,
            coverURL: URL(string: "https://example.com/cover.jpg"),
            description: fixture.description,
            sourceURL: item.url
        )

        let blank = try LibraryMutationService.savePendingImport(
            SharedImportInbox.PendingImport(url: item.url, enqueuedAt: .now),
            context: context
        )
        XCTAssertEqual(blank.title, "")

        _ = try LibraryMutationService.saveGoodreadsImport(
            pendingItem: item,
            candidate: candidate,
            saveToShelf: true,
            destinationClubs: [],
            asRead: false,
            memberID: "member-1",
            memberName: "Alex",
            context: context
        )

        let books = try persisted(LibraryBook.self, in: container)
        XCTAssertEqual(books.count, 1)
        let book = try XCTUnwrap(books.first)
        XCTAssertEqual(book.title, "Piranesi")
        XCTAssertEqual(book.author, "Susanna Clarke")
        XCTAssertEqual(book.isbn, "9781635575637")
        XCTAssertEqual(book.bookDescription, "The House is infinite.")
        XCTAssertEqual(book.publishedYear, 2020)
        XCTAssertEqual(book.coverURL, "https://example.com/cover.jpg")
    }

    func test_saveGoodreadsImportKeepsFieldsAlreadySetOnShelfBook() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let (item, candidate) = try makeGoodreadsFixture()
        context.insert(LibraryBook(
            title: "My Title",
            author: "My Author",
            coverURL: "https://example.com/mine.jpg",
            sourceURLString: item.url.absoluteString
        ))
        try context.save()

        _ = try LibraryMutationService.saveGoodreadsImport(
            pendingItem: item,
            candidate: candidate,
            saveToShelf: true,
            destinationClubs: [],
            asRead: false,
            memberID: "member-1",
            memberName: "Alex",
            context: context
        )

        let books = try persisted(LibraryBook.self, in: container)
        XCTAssertEqual(books.count, 1)
        XCTAssertEqual(books.first?.title, "My Title")
        XCTAssertEqual(books.first?.author, "My Author")
        XCTAssertEqual(books.first?.coverURL, "https://example.com/mine.jpg")
    }

    func test_saveGoodreadsImportSkipsClubAlreadyContainingMatchingSubmission() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let (item, candidate) = try makeGoodreadsFixture()

        let clubWithBook = BookClub(name: "Already Has It")
        let existingSubmission = BookSubmission(
            title: "Piranesi",
            author: "Susanna Clarke",
            externalProvider: BookMetadataProvider.goodreads.rawValue,
            externalID: "50202953",
            submittedBy: "Jordan",
            submittedByMemberID: "member-2"
        )
        clubWithBook.addSubmission(existingSubmission)
        let clubWithoutBook = BookClub(name: "Needs It")
        context.insert(clubWithBook)
        context.insert(existingSubmission)
        context.insert(clubWithoutBook)
        try context.save()

        _ = try LibraryMutationService.saveGoodreadsImport(
            pendingItem: item,
            candidate: candidate,
            saveToShelf: true,
            destinationClubs: [clubWithBook, clubWithoutBook],
            asRead: false,
            memberID: "member-1",
            memberName: "Alex",
            context: context
        )

        XCTAssertEqual(try persisted(LibraryBook.self, in: container).count, 1)
        let submissions = try persisted(BookSubmission.self, in: container)
        XCTAssertEqual(submissions.count, 2)
        XCTAssertEqual(submissions.filter { $0.bookClub?.name == "Already Has It" }.count, 1)
        let added = submissions.filter { $0.bookClub?.name == "Needs It" }
        XCTAssertEqual(added.count, 1)
        XCTAssertEqual(added.first?.status, .proposed)
        XCTAssertEqual(added.first?.submittedByMemberID, "member-1")
    }

    func test_saveGoodreadsImportAsReadCompletesExistingProposalWithoutDuplicating() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let (item, candidate) = try makeGoodreadsFixture()

        let club = BookClub(name: "Tuesday")
        let existingSubmission = BookSubmission(
            title: "Piranesi",
            author: "Susanna Clarke",
            externalProvider: BookMetadataProvider.goodreads.rawValue,
            externalID: "50202953",
            submittedBy: "Jordan",
            submittedByMemberID: "member-2",
            status: .proposed
        )
        club.addSubmission(existingSubmission)
        context.insert(club)
        context.insert(existingSubmission)
        try context.save()

        let completionDate = Date(timeIntervalSince1970: 1_700_000_000)
        try LibraryMutationService.saveGoodreadsImport(
            pendingItem: item,
            candidate: candidate,
            saveToShelf: false,
            destinationClubs: [club],
            asRead: true,
            memberID: "member-1",
            memberName: "Alex",
            context: context,
            now: completionDate
        )

        let submissions = try persisted(BookSubmission.self, in: container)
        XCTAssertEqual(submissions.count, 1)
        XCTAssertEqual(submissions.first?.status, .completed)
        XCTAssertEqual(submissions.first?.completedAt, completionDate)
    }

    func test_saveGoodreadsImportClubOnlySkipsShelfAndMarksCompletedWhenAsRead() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)
        let (item, candidate) = try makeGoodreadsFixture()

        let club = BookClub(name: "Tuesday")
        context.insert(club)
        try context.save()

        let savedBook = try LibraryMutationService.saveGoodreadsImport(
            pendingItem: item,
            candidate: candidate,
            saveToShelf: false,
            destinationClubs: [club],
            asRead: true,
            memberID: "member-1",
            memberName: "Alex",
            context: context
        )

        XCTAssertNil(savedBook)
        XCTAssertTrue(try persisted(LibraryBook.self, in: container).isEmpty)
        let submissions = try persisted(BookSubmission.self, in: container)
        XCTAssertEqual(submissions.count, 1)
        XCTAssertEqual(submissions.first?.status, .completed)
        XCTAssertNotNil(submissions.first?.completedAt)
    }

    func test_failedGoodreadsImportSaveRollsBackShelfAndClubObjects() throws {
        let container = try makeReadOnlyContainer { context in
            context.insert(BookClub(name: "Tuesday"))
            context.insert(BookClub(name: "Thursday"))
        }
        let context = ModelContext(container)
        let clubs = try context.fetch(FetchDescriptor<BookClub>())
        let (item, candidate) = try makeGoodreadsFixture()

        assertRollsBack("save this import", context: context) {
            try LibraryMutationService.saveGoodreadsImport(
                pendingItem: item,
                candidate: candidate,
                saveToShelf: true,
                destinationClubs: clubs,
                asRead: false,
                memberID: "member-1",
                memberName: "Alex",
                context: context
            )
        }

        XCTAssertTrue(try context.fetch(FetchDescriptor<LibraryBook>()).isEmpty)
        XCTAssertTrue(try context.fetch(FetchDescriptor<BookSubmission>()).isEmpty)
        XCTAssertTrue(clubs.allSatisfy { ($0.submissions ?? []).isEmpty })
        XCTAssertTrue(try persisted(LibraryBook.self, in: container).isEmpty)
        XCTAssertTrue(try persisted(BookSubmission.self, in: container).isEmpty)
    }

    func test_failedGoodreadsImportShelfOnlyRollsBackInsertedBook() throws {
        let container = try makeReadOnlyContainer { _ in }
        let context = ModelContext(container)
        let (item, candidate) = try makeGoodreadsFixture()

        assertRollsBack("save this import to your Shelf", context: context) {
            try LibraryMutationService.saveGoodreadsImport(
                pendingItem: item,
                candidate: candidate,
                saveToShelf: true,
                destinationClubs: [],
                asRead: false,
                memberID: "member-1",
                memberName: "Alex",
                context: context
            )
        }

        XCTAssertTrue(try context.fetch(FetchDescriptor<LibraryBook>()).isEmpty)
        XCTAssertTrue(try persisted(LibraryBook.self, in: container).isEmpty)
    }

    func test_retryAfterFailedGoodreadsImportDoesNotDuplicateClubProposals() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LibraryMutationServiceTests-Retry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("library.store")

        let seedContainer = try makeContainer(
            ModelConfiguration(schema: BookLoomApp.appSchema, url: url, cloudKitDatabase: .none)
        )
        let seedContext = ModelContext(seedContainer)
        seedContext.insert(BookClub(name: "Tuesday"))
        try seedContext.save()

        let readOnlyContainer = try makeContainer(
            ModelConfiguration(schema: BookLoomApp.appSchema, url: url, allowsSave: false, cloudKitDatabase: .none)
        )
        let readOnlyContext = ModelContext(readOnlyContainer)
        let readOnlyClub = try XCTUnwrap(readOnlyContext.fetch(FetchDescriptor<BookClub>()).first)
        let (item, candidate) = try makeGoodreadsFixture()

        // Two failed attempts on the same context must both roll back cleanly.
        for _ in 0..<2 {
            assertRollsBack("save this import", context: readOnlyContext) {
                try LibraryMutationService.saveGoodreadsImport(
                    pendingItem: item,
                    candidate: candidate,
                    saveToShelf: true,
                    destinationClubs: [readOnlyClub],
                    asRead: false,
                    memberID: "member-1",
                    memberName: "Alex",
                    context: readOnlyContext
                )
            }
            XCTAssertTrue((readOnlyClub.submissions ?? []).isEmpty)
            XCTAssertTrue(try readOnlyContext.fetch(FetchDescriptor<BookSubmission>()).isEmpty)
        }

        // Once saves succeed again, retrying persists exactly one Shelf book and one club proposal.
        let writableContainer = try makeContainer(
            ModelConfiguration(schema: BookLoomApp.appSchema, url: url, cloudKitDatabase: .none)
        )
        let writableContext = ModelContext(writableContainer)
        let writableClub = try XCTUnwrap(writableContext.fetch(FetchDescriptor<BookClub>()).first)

        try LibraryMutationService.saveGoodreadsImport(
            pendingItem: item,
            candidate: candidate,
            saveToShelf: true,
            destinationClubs: [writableClub],
            asRead: false,
            memberID: "member-1",
            memberName: "Alex",
            context: writableContext
        )

        XCTAssertEqual(try persisted(LibraryBook.self, in: writableContainer).count, 1)
        XCTAssertEqual(try persisted(BookSubmission.self, in: writableContainer).count, 1)
        let persistedClubs = try persisted(BookClub.self, in: writableContainer)
        XCTAssertEqual((persistedClubs.first?.submissions ?? []).count, 1)
    }

    func test_goodreadsImportAsReadRecordsStatusOverrideForExistingProposal() throws {
        let container = try makeInMemoryContainer()
        let context = ModelContext(container)

        let zoneName = "test-goodreads-override-\(UUID().uuidString)"
        defer { StatusOverrideStore.clear(forZone: zoneName) }

        let club = BookClub(name: "Shared Club")
        club.creatorMemberID = "alice"
        club.cloudZoneName = zoneName
        let existingSubmission = BookSubmission(
            title: "Piranesi",
            author: "Susanna Clarke",
            externalProvider: "goodreads",
            externalID: "50202953",
            submittedBy: "Alice",
            submittedByMemberID: "alice",
            status: .proposed
        )
        club.addSubmission(existingSubmission)
        context.insert(club)
        context.insert(existingSubmission)
        try context.save()

        let (item, candidate) = try makeGoodreadsFixture()
        let now = Date(timeIntervalSince1970: 1_700_000_500)

        try LibraryMutationService.saveGoodreadsImport(
            pendingItem: item,
            candidate: candidate,
            saveToShelf: false,
            destinationClubs: [club],
            asRead: true,
            memberID: "bob",
            memberName: "Bob",
            context: context,
            now: now
        )

        let persistedSubmission = try XCTUnwrap(try persisted(BookSubmission.self, in: container).first)
        XCTAssertEqual(persistedSubmission.status, .completed)
        XCTAssertEqual(persistedSubmission.completedAt, now)
        let overrides = club.statusOverrideLog
        XCTAssertEqual(overrides.count, 1)
        XCTAssertEqual(overrides.first?.submissionSelectionID, existingSubmission.selectionID)
        XCTAssertEqual(overrides.first?.statusRaw, BookSubmissionStatus.completed.rawValue)
        XCTAssertEqual(overrides.first?.actorMemberID, "bob")
    }

    func test_failedGoodreadsImportAsReadLeavesStatusOverrideLogUnchanged() throws {
        let zoneName = "test-goodreads-failed-override-\(UUID().uuidString)"
        defer { StatusOverrideStore.clear(forZone: zoneName) }
        let container = try makeReadOnlyContainer { context in
            let club = BookClub(name: "Shared Club")
            club.cloudZoneName = zoneName
            let submission = BookSubmission(
                title: "Piranesi",
                author: "Susanna Clarke",
                externalProvider: BookMetadataProvider.goodreads.rawValue,
                externalID: "50202953",
                status: .proposed
            )
            club.addSubmission(submission)
            context.insert(club)
            context.insert(submission)
        }
        let context = ModelContext(container)
        let club = try XCTUnwrap(context.fetch(FetchDescriptor<BookClub>()).first)
        let (item, candidate) = try makeGoodreadsFixture()

        assertRollsBack("save this import", context: context) {
            try LibraryMutationService.saveGoodreadsImport(
                pendingItem: item,
                candidate: candidate,
                saveToShelf: false,
                destinationClubs: [club],
                asRead: true,
                memberID: "member-1",
                memberName: "Alex",
                context: context
            )
        }

        XCTAssertTrue(club.statusOverrideLog.isEmpty)
        XCTAssertEqual(try persisted(BookSubmission.self, in: container).first?.status, .proposed)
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

@MainActor
final class ClubMutationSnapshotService: MemberSnapshotSyncing {
    private(set) var snapshots: [MemberShareSnapshot] = []

    func publishMemberSnapshot(
        _ snapshot: MemberShareSnapshot,
        target: MemberSnapshotSyncTarget,
        localMemberID: String
    ) async throws {
        snapshots.append(snapshot)
    }

    func fetchMemberSnapshotBatch(target: MemberSnapshotSyncTarget) async throws -> MemberSnapshotBatch {
        XCTFail("A club mutation should only publish a snapshot")
        return MemberSnapshotBatch(ownerUserRecordName: "owner", approvedParticipantUserRecordNames: [], snapshots: [])
    }

    func fetchAcceptedParticipantCount(target: MemberSnapshotSyncTarget) async throws -> Int {
        target.participantCount
    }
}

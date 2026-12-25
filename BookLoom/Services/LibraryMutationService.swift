import Foundation
import SwiftData

struct LibraryMutationError: LocalizedError, Identifiable {
    let id = UUID()
    let operation: String
    let underlying: Error

    var errorDescription: String? {
        "Couldn't \(operation). \(underlying.localizedDescription)"
    }
}

/// Owns the persistence boundary for Shelf mutations shared by the iOS and
/// macOS library surfaces. A failed save rolls the ModelContext back so views
/// never leave optimistic inserts, deletes, or club changes on screen.
@MainActor
enum LibraryMutationService {
    /// The Shelf book a pending import would duplicate, searched across the
    /// whole store. Mirrors `LibraryBook.matchesPendingImport`.
    static func existingBook(
        matching item: SharedImportInbox.PendingImport,
        context: ModelContext
    ) throws -> LibraryBook? {
        func first(_ predicate: Predicate<LibraryBook>) throws -> LibraryBook? {
            var descriptor = FetchDescriptor<LibraryBook>(predicate: predicate)
            descriptor.fetchLimit = 1
            return try context.fetch(descriptor).first
        }

        let url = item.url.absoluteString
        if !url.isEmpty, let match = try first(#Predicate { $0.sourceURLString == url }) {
            return match
        }
        guard let provider = item.externalProvider?.trimmedOrNil,
              let externalID = item.externalID?.trimmedOrNil else {
            return nil
        }
        return try first(#Predicate { $0.externalProvider == provider && $0.externalID == externalID })
    }

    static func savePendingImport(
        _ item: SharedImportInbox.PendingImport,
        context: ModelContext
    ) throws -> LibraryBook {
        if let isolated = makeIsolatedContextIfSafe(from: context) {
            let book = LibraryBook.fromPendingImport(item)
            isolated.insert(book)
            try commit("save this import to your Shelf", context: isolated)
            return (context.model(for: book.persistentModelID) as? LibraryBook) ?? book
        }
        let book = LibraryBook.fromPendingImport(item)
        context.insert(book)
        try commit("save this import to your Shelf", context: context)
        return book
    }

    static func delete(_ books: [LibraryBook], context: ModelContext) throws {
        let coverURLs = books.map(\.coverURL)
        let operation = books.count == 1 ? "delete this book" : "delete these books"
        if let isolated = makeIsolatedContextIfSafe(from: context, persistedModels: books) {
            for book in books {
                if let isolatedBook = isolated.model(for: book.persistentModelID) as? LibraryBook {
                    isolated.delete(isolatedBook)
                }
            }
            try commit(operation, context: isolated)
        } else {
            books.forEach(context.delete)
            try commit(operation, context: context)
        }
        BookCoverCache.pruneUnreferencedManualCovers(previously: coverURLs, in: context)
    }

    static func addBook(
        from draft: AddBookDraft,
        action: AddBookComposerAction,
        activeClub: BookClub?,
        memberID: String,
        memberName: String,
        context: ModelContext
    ) throws -> LibraryBook {
        guard action != .libraryOnly, let activeClub else {
            if let isolated = makeIsolatedContextIfSafe(from: context) {
                let book = draft.makeLibraryBook()
                isolated.insert(book)
                try commit("save this book", context: isolated)
                return (context.model(for: book.persistentModelID) as? LibraryBook) ?? book
            }
            let book = draft.makeLibraryBook()
            context.insert(book)
            try commit("save this book", context: context)
            return book
        }

        let status: BookSubmissionStatus = action == .clubCompleted ? .completed : .proposed
        if let isolated = makeIsolatedContextIfSafe(from: context, persistedModels: [activeClub]),
           let isolatedClub = isolated.model(for: activeClub.persistentModelID) as? BookClub {
            let book = draft.makeLibraryBook()
            isolated.insert(book)
            let submission = draft.makeSubmission(memberID: memberID, memberName: memberName, status: status)
            isolatedClub.addSubmission(submission)
            isolated.insert(submission)
            CoverDataCleanup.clearPersistedCoverData(in: isolatedClub)
            try commit("save this book and update the club", context: isolated)
            try syncPersistedSubmission(
                submission.persistentModelID,
                into: activeClub,
                operation: "save this book and update the club",
                context: context
            )
            SharedClubSync.publishIfNeeded(
                activeClub,
                context: context,
                localMemberID: memberID,
                localMemberName: memberName
            )
            return (context.model(for: book.persistentModelID) as? LibraryBook) ?? book
        }

        let book = draft.makeLibraryBook()
        context.insert(book)
        let submission = draft.makeSubmission(memberID: memberID, memberName: memberName, status: status)
        activeClub.addSubmission(submission)
        context.insert(submission)
        try commitClub("save this book and update the club", club: activeClub, memberID: memberID, memberName: memberName, context: context)
        return book
    }

    static func addToClub(
        _ book: LibraryBook,
        club: BookClub,
        memberID: String,
        memberName: String,
        context: ModelContext
    ) throws {
        let makeSubmission = {
            BookSubmission(
                title: book.title,
                author: book.author,
                isbn: book.isbn,
                bookDescription: book.bookDescription,
                publishedYear: book.publishedYear,
                coverURL: book.coverURL,
                externalProvider: book.externalProvider,
                externalID: book.externalID,
                submittedBy: memberName,
                submittedByMemberID: memberID
            )
        }
        if let isolated = makeIsolatedContextIfSafe(from: context, persistedModels: [club]),
           let isolatedClub = isolated.model(for: club.persistentModelID) as? BookClub {
            let submission = makeSubmission()
            isolatedClub.addSubmission(submission)
            isolated.insert(submission)
            CoverDataCleanup.clearPersistedCoverData(in: isolatedClub)
            try commit("add this book to the club", context: isolated)
            try syncPersistedSubmission(
                submission.persistentModelID,
                into: club,
                operation: "add this book to the club",
                context: context
            )
            SharedClubSync.publishIfNeeded(
                club,
                context: context,
                localMemberID: memberID,
                localMemberName: memberName
            )
            return
        }

        let submission = makeSubmission()
        club.addSubmission(submission)
        context.insert(submission)
        try commitClub("add this book to the club", club: club, memberID: memberID, memberName: memberName, context: context)
    }

    static func savePersonalLibraryChanges(context: ModelContext) throws {
        try commit("save your Shelf changes", context: context)
    }

    static func saveClubChanges(
        club: BookClub,
        memberID: String,
        memberName: String,
        context: ModelContext
    ) throws {
        try commitClub("save the club changes", club: club, memberID: memberID, memberName: memberName, context: context)
    }

    /// Creates an isolated `ModelContext` on the same container when the
    /// caller's context has no pending changes and every referenced model is
    /// already persisted. On OS 26, a failed `ModelContext.save()` leaves
    /// pending inserts and deletes in `DefaultStore`'s underlying
    /// `NSManagedObjectContext` even after `ModelContext.rollback()`, causing
    /// later fetches on that context to return phantom inserts or hide failed
    /// deletes. Committing in an isolated context ensures a failed save is
    /// discarded without poisoning the caller's context.
    private static func makeIsolatedContextIfSafe(
        from context: ModelContext,
        persistedModels: [any PersistentModel] = []
    ) -> ModelContext? {
        guard !context.hasChanges,
              persistedModels.allSatisfy({ $0.persistentModelID.storeIdentifier != nil }) else {
            return nil
        }
        let isolated = ModelContext(context.container)
        isolated.autosaveEnabled = false
        return isolated
    }

    /// Synchronizes a submission already persisted via an isolated context into
    /// the caller's in-memory `BookClub` relationship so observers and
    /// immediate `SharedClubSync.publishIfNeeded` snapshots see it right away.
    private static func syncPersistedSubmission(
        _ submissionID: PersistentIdentifier,
        into club: BookClub,
        operation: String,
        context: ModelContext
    ) throws {
        guard let syncedSubmission = context.model(for: submissionID) as? BookSubmission else { return }
        guard !(club.submissions ?? []).contains(where: { $0.persistentModelID == submissionID }) else { return }
        club.addSubmission(syncedSubmission)
        try commit(operation, context: context)
    }

    private static func commit(_ operation: String, context: ModelContext) throws {
        do {
            try context.save()
        } catch {
            context.rollback()
            throw LibraryMutationError(operation: operation, underlying: error)
        }
    }

    private static func commitClub(
        _ operation: String,
        club: BookClub,
        memberID: String,
        memberName: String,
        context: ModelContext
    ) throws {
        do {
            try SharedClubSync.saveAndPublish(
                context: context,
                club: club,
                localMemberID: memberID,
                localMemberName: memberName
            )
        } catch {
            context.rollback()
            throw LibraryMutationError(operation: operation, underlying: error)
        }
    }
}

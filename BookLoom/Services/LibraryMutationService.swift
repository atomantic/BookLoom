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

extension ModelContext {
    /// Discards the changes a failed `save()` left behind.
    ///
    /// On iOS and macOS 26 the first query after such a rollback still returns
    /// the discarded inserts and deletes, and a club's relationships keep them
    /// until the club is fetched again. Do both here so no view shows them.
    func rollbackFailedSave() {
        rollback()
        _ = try? fetchCount(FetchDescriptor<BookClub>())
        _ = try? fetch(FetchDescriptor<BookClub>())
    }
}

private enum LibraryMutationFailure: LocalizedError {
    case clubUnavailable

    var errorDescription: String? {
        "This club is no longer available."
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
        try existingBook(
            sourceURLString: item.url.absoluteString,
            provider: item.externalProvider?.trimmedOrNil,
            externalID: item.externalID?.trimmedOrNil,
            context: context
        )
    }

    private static func effectiveExternalID(
        for item: SharedImportInbox.PendingImport,
        candidate: BookMetadataCandidate
    ) -> String? {
        if let candidateExternalID = candidate.externalID.trimmedOrNil {
            return candidateExternalID
        }
        guard item.externalProvider?.trimmedOrNil == candidate.provider.rawValue else {
            return nil
        }
        return item.externalID?.trimmedOrNil
    }

    private static func existingBook(
        sourceURLString: String,
        provider: String?,
        externalID: String?,
        context: ModelContext
    ) throws -> LibraryBook? {
        if let provider, let externalID {
            if let exactMatch = try firstBook(
                #Predicate { $0.externalProvider == provider && $0.externalID == externalID },
                context: context
            ) {
                return exactMatch
            }
            let paddedMatches = try books(
                #Predicate { $0.externalID.contains(externalID) },
                context: context
            )
            if let legacyMatch = paddedMatches.first(where: {
                $0.externalProvider.trimmedOrNil == provider
                    && $0.externalID.trimmedOrNil == externalID
            }) {
                return legacyMatch
            }
        }

        guard !sourceURLString.isEmpty else { return nil }
        let urlMatches = try books(#Predicate { $0.sourceURLString == sourceURLString }, context: context)
        let compatibleMatches = urlMatches.filter { book in
            if let provider,
               let existingProvider = book.externalProvider.trimmedOrNil,
               existingProvider != provider {
                return false
            }
            if let externalID,
               let existingExternalID = book.externalID.trimmedOrNil,
               existingExternalID != externalID {
                return false
            }
            return true
        }
        let distinctProviders = Set(compatibleMatches.compactMap { $0.externalProvider.trimmedOrNil })
        let distinctExternalIDs = Set(compatibleMatches.compactMap { $0.externalID.trimmedOrNil })
        guard distinctProviders.count <= 1, distinctExternalIDs.count <= 1 else {
            if externalID == nil {
                let idLessMatches = compatibleMatches.filter {
                    $0.externalID.trimmedOrNil == nil
                        && (provider == nil
                            || $0.externalProvider.trimmedOrNil == nil
                            || $0.externalProvider.trimmedOrNil == provider)
                }
                return idLessMatches.count == 1 ? idLessMatches.first : nil
            }
            return nil
        }
        return compatibleMatches.first
    }

    private static func books(
        _ predicate: Predicate<LibraryBook>,
        context: ModelContext
    ) throws -> [LibraryBook] {
        let descriptor = FetchDescriptor<LibraryBook>(
            predicate: predicate,
            sortBy: [SortDescriptor(\LibraryBook.updatedAt, order: .reverse)]
        )
        return try context.fetch(descriptor)
    }

    private static func firstBook(
        _ predicate: Predicate<LibraryBook>,
        context: ModelContext
    ) throws -> LibraryBook? {
        var descriptor = FetchDescriptor<LibraryBook>(
            predicate: predicate,
            sortBy: [SortDescriptor(\LibraryBook.updatedAt, order: .reverse)]
        )
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    @discardableResult
    static func saveGoodreadsImport(
        pendingItem: SharedImportInbox.PendingImport,
        candidate: BookMetadataCandidate,
        saveToShelf: Bool,
        destinationClubs: [BookClub],
        asRead: Bool,
        memberID: String,
        memberName: String,
        context: ModelContext,
        now: Date = .now
    ) throws -> LibraryBook? {
        if let isolated = makeIsolatedContextIfSafe(from: context, persistedModels: destinationClubs) {
            let operation = destinationClubs.isEmpty ? "save this import to your Shelf" : "save this import"
            var isolatedClubs: [BookClub] = []
            isolatedClubs.reserveCapacity(destinationClubs.count)
            for club in destinationClubs {
                guard let isolatedClub = try fetchModel(BookClub.self, id: club.persistentModelID, in: isolated) else {
                    throw LibraryMutationError(operation: operation, underlying: LibraryMutationFailure.clubUnavailable)
                }
                isolatedClubs.append(isolatedClub)
            }
            let saved = try performSaveGoodreadsImport(
                pendingItem: pendingItem,
                candidate: candidate,
                saveToShelf: saveToShelf,
                destinationClubs: isolatedClubs,
                asRead: asRead,
                memberID: memberID,
                memberName: memberName,
                context: isolated,
                now: now
            )
            guard let saved else { return nil }
            return (try? fetchModel(LibraryBook.self, id: saved.persistentModelID, in: context)) ?? saved
        }
        return try performSaveGoodreadsImport(
            pendingItem: pendingItem,
            candidate: candidate,
            saveToShelf: saveToShelf,
            destinationClubs: destinationClubs,
            asRead: asRead,
            memberID: memberID,
            memberName: memberName,
            context: context,
            now: now
        )
    }

    private static func performSaveGoodreadsImport(
        pendingItem: SharedImportInbox.PendingImport,
        candidate: BookMetadataCandidate,
        saveToShelf: Bool,
        destinationClubs: [BookClub],
        asRead: Bool,
        memberID: String,
        memberName: String,
        context: ModelContext,
        now: Date
    ) throws -> LibraryBook? {
        let candidateProvider = candidate.provider.rawValue
        let resolvedExternalID = effectiveExternalID(for: pendingItem, candidate: candidate)
        let normalizedExternalID = resolvedExternalID ?? ""
        let candidateBook = LibraryBook(
            title: candidate.title,
            author: candidate.authorLine,
            isbn: candidate.primaryISBN,
            bookDescription: candidate.description ?? "",
            publishedYear: candidate.publishedYear,
            coverURL: candidate.coverURL?.absoluteString ?? "",
            externalProvider: candidateProvider,
            externalID: normalizedExternalID,
            sourceURLString: pendingItem.url.absoluteString,
            addedAt: now
        )

        let existingShelfBook = try existingBook(
            sourceURLString: pendingItem.url.absoluteString,
            provider: candidateProvider,
            externalID: resolvedExternalID,
            context: context
        )
        var savedBook: LibraryBook?

        if saveToShelf {
            if let existing = existingShelfBook {
                existing.didRead = existing.didRead || asRead
                if let externalID = resolvedExternalID {
                    let existingProvider = existing.externalProvider.trimmedOrNil
                    let existingExternalID = existing.externalID.trimmedOrNil
                    let providerCompatible = existingProvider == nil || existingProvider == candidateProvider
                    let externalIDCompatible = existingExternalID == nil || existingExternalID == externalID
                    if providerCompatible && externalIDCompatible {
                        existing.externalProvider = candidateProvider
                        existing.externalID = externalID
                    }
                }
                existing.updatedAt = now
                savedBook = existing
            } else {
                candidateBook.didRead = asRead
                context.insert(candidateBook)
                savedBook = candidateBook
            }
        }

        var pendingStatusOverrides: [(club: BookClub, entry: StatusOverrideEntry)] = []

        for club in destinationClubs {
            let matchingSubmissions = (club.submissions ?? []).filter { submission in
                submission.matchesLibraryBook(candidateBook)
                    || (existingShelfBook.map { submission.matchesLibraryBook($0) } ?? false)
            }
            if !matchingSubmissions.isEmpty {
                if asRead,
                   !matchingSubmissions.contains(where: { $0.status == .completed }),
                   let target = matchingSubmissions.max(by: { $0.submittedAt < $1.submittedAt }) {
                    let completedAt = target.completedAt ?? now
                    target.status = .completed
                    target.completedAt = completedAt
                    pendingStatusOverrides.append(
                        (
                            club: club,
                            entry: StatusOverrideEntry(
                                submissionSelectionID: target.selectionID,
                                statusRaw: BookSubmissionStatus.completed.rawValue,
                                pickedAt: target.pickedAt,
                                completedAt: completedAt,
                                occurredAt: now,
                                actorMemberID: memberID
                            )
                        )
                    )
                }
                continue
            }

            let submission = BookSubmission(
                title: candidate.title,
                author: candidate.authorLine,
                isbn: candidate.primaryISBN,
                bookDescription: candidate.description ?? "",
                publishedYear: candidate.publishedYear,
                coverURL: candidate.coverURL?.absoluteString ?? "",
                externalProvider: candidate.provider.rawValue,
                externalID: normalizedExternalID,
                submittedBy: memberName,
                submittedByMemberID: memberID,
                submittedAt: now,
                status: asRead ? .completed : .proposed
            )
            if asRead {
                submission.completedAt = now
            }
            club.addSubmission(submission)
            context.insert(submission)
        }

        if destinationClubs.isEmpty {
            try commit("save this import to your Shelf", context: context)
        } else {
            try commitClubs(
                "save this import",
                clubs: destinationClubs,
                memberID: memberID,
                memberName: memberName,
                context: context,
                afterCommit: {
                    for item in pendingStatusOverrides {
                        item.club.recordStatusOverride(item.entry)
                    }
                }
            )
        }

        return savedBook
    }

    static func savePendingImport(
        _ item: SharedImportInbox.PendingImport,
        context: ModelContext
    ) throws -> LibraryBook {
        if let isolated = makeIsolatedContextIfSafe(from: context) {
            let book = LibraryBook.fromPendingImport(item)
            isolated.insert(book)
            try commit("save this import to your Shelf", context: isolated)
            return (try? fetchModel(LibraryBook.self, id: book.persistentModelID, in: context)) ?? book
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
                if let isolatedBook = try fetchModel(LibraryBook.self, id: book.persistentModelID, in: isolated) {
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

    /// The one save path for Add Book drafts, from the Shelf or a club. A draft
    /// for a book already on the Shelf reuses that book without changing it.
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
                let book = try shelfBook(for: draft, context: isolated)
                try commit("save this book", context: isolated)
                return (try? fetchModel(LibraryBook.self, id: book.persistentModelID, in: context)) ?? book
            }
            let book = try shelfBook(for: draft, context: context)
            try commit("save this book", context: context)
            return book
        }

        let status: BookSubmissionStatus = action == .clubCompleted ? .completed : .proposed
        if let isolated = makeIsolatedContextIfSafe(from: context, persistedModels: [activeClub]) {
            let operation = "save this book and update the club"
            guard let isolatedClub = try fetchModel(BookClub.self, id: activeClub.persistentModelID, in: isolated) else {
                throw LibraryMutationError(operation: operation, underlying: LibraryMutationFailure.clubUnavailable)
            }
            let book = try shelfBook(for: draft, context: isolated)
            let submission = draft.makeSubmission(memberID: memberID, memberName: memberName, status: status)
            isolatedClub.addSubmission(submission)
            isolated.insert(submission)
            CoverDataCleanup.clearPersistedCoverData(in: isolatedClub)
            try commit(operation, context: isolated)
            SharedClubSync.publishIfNeeded(
                isolatedClub,
                context: isolated,
                localMemberID: memberID,
                localMemberName: memberName
            )
            return (try? fetchModel(LibraryBook.self, id: book.persistentModelID, in: context)) ?? book
        }

        let book = try shelfBook(for: draft, context: context)
        let submission = draft.makeSubmission(memberID: memberID, memberName: memberName, status: status)
        activeClub.addSubmission(submission)
        context.insert(submission)
        try commitClub("save this book and update the club", club: activeClub, memberID: memberID, memberName: memberName, context: context)
        return book
    }

    /// The Shelf book this draft already has, or a new one inserted for it.
    private static func shelfBook(for draft: AddBookDraft, context: ModelContext) throws -> LibraryBook {
        let candidate = draft.makeLibraryBook()
        if let existing = try existingShelfBook(sharingIdentityWith: candidate, context: context) {
            return existing
        }
        context.insert(candidate)
        return candidate
    }

    /// Searches the whole store by provider and external ID, then by ISBN
    /// ignoring punctuation. Blank values never match, and neither does a title
    /// and author alone.
    private static func existingShelfBook(
        sharingIdentityWith candidate: LibraryBook,
        context: ModelContext
    ) throws -> LibraryBook? {
        let provider = candidate.externalProvider.trimmed
        let externalID = candidate.externalID.trimmed
        let hasExternalIdentity = !provider.isEmpty && !externalID.isEmpty
        let isbn = BookMetadataService.normalizedISBN(candidate.isbn)
        guard hasExternalIdentity || isbn != nil else { return nil }

        let shelf = try context.fetch(
            FetchDescriptor<LibraryBook>(sortBy: [SortDescriptor(\.updatedAt, order: .reverse)])
        )
        if hasExternalIdentity,
           let match = shelf.first(where: { $0.externalProvider == provider && $0.externalID == externalID }) {
            return match
        }
        guard let isbn else { return nil }
        return shelf.first { BookMetadataService.normalizedISBN($0.isbn) == isbn }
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
        if let isolated = makeIsolatedContextIfSafe(from: context, persistedModels: [club]) {
            let operation = "add this book to the club"
            guard let isolatedClub = try fetchModel(BookClub.self, id: club.persistentModelID, in: isolated) else {
                throw LibraryMutationError(operation: operation, underlying: LibraryMutationFailure.clubUnavailable)
            }
            let submission = makeSubmission()
            isolatedClub.addSubmission(submission)
            isolated.insert(submission)
            CoverDataCleanup.clearPersistedCoverData(in: isolatedClub)
            try commit(operation, context: isolated)
            SharedClubSync.publishIfNeeded(
                isolatedClub,
                context: isolated,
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

    private static func fetchModel<Model: PersistentModel>(
        _ type: Model.Type,
        id: PersistentIdentifier,
        in context: ModelContext
    ) throws -> Model? {
        var descriptor = FetchDescriptor<Model>(predicate: #Predicate { $0.persistentModelID == id })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }

    private static func commit(_ operation: String, context: ModelContext) throws {
        do {
            try context.save()
        } catch {
            context.rollbackFailedSave()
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
        try commitClubs(
            operation,
            clubs: [club],
            memberID: memberID,
            memberName: memberName,
            context: context
        )
    }

    private static func commitClubs(
        _ operation: String,
        clubs: [BookClub],
        memberID: String,
        memberName: String,
        context: ModelContext,
        afterCommit: () -> Void = {}
    ) throws {
        for club in clubs {
            CoverDataCleanup.clearPersistedCoverData(in: club)
        }
        try commit(operation, context: context)
        afterCommit()
        for club in clubs {
            SharedClubSync.publishIfNeeded(
                club,
                context: context,
                localMemberID: memberID,
                localMemberName: memberName
            )
        }
    }
}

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
        let url = item.url.absoluteString
        if !url.isEmpty, let match = try firstBook(#Predicate { $0.sourceURLString == url }, context: context) {
            return match
        }
        guard let provider = item.externalProvider?.trimmedOrNil,
              let externalID = item.externalID?.trimmedOrNil else {
            return nil
        }
        return try firstBook(#Predicate { $0.externalProvider == provider && $0.externalID == externalID }, context: context)
    }

    private static func existingBook(
        matching item: SharedImportInbox.PendingImport,
        candidate: BookMetadataCandidate,
        context: ModelContext
    ) throws -> LibraryBook? {
        let candidateProvider = candidate.provider.rawValue
        let candidateExternalID = candidate.externalID.trimmedOrNil

        if let candidateExternalID {
            if let exactMatch = try firstBook(
                #Predicate { $0.externalProvider == candidateProvider && $0.externalID == candidateExternalID },
                context: context
            ) {
                return exactMatch
            }
            let paddedMatches = try books(
                #Predicate { $0.externalID.contains(candidateExternalID) },
                context: context
            )
            if let legacyMatch = paddedMatches.first(where: {
                $0.externalProvider.trimmedOrNil == candidateProvider
                    && $0.externalID.trimmedOrNil == candidateExternalID
            }) {
                return legacyMatch
            }
        }

        func isCompatible(_ book: LibraryBook) -> Bool {
            let existingProvider = book.externalProvider.trimmedOrNil
            if let existingProvider, existingProvider != candidateProvider {
                return false
            }
            if let candidateExternalID,
               let existingExternalID = book.externalID.trimmedOrNil,
               existingExternalID != candidateExternalID {
                return false
            }
            return true
        }

        let url = item.url.absoluteString
        if !url.isEmpty {
            let urlMatches = try books(#Predicate { $0.sourceURLString == url }, context: context)
            if let match = urlMatches.first(where: isCompatible) {
                return match
            }
        }

        if let provider = item.externalProvider?.trimmedOrNil,
           let externalID = item.externalID?.trimmedOrNil {
            let idMatches = try books(
                #Predicate { $0.externalProvider == provider && $0.externalID == externalID },
                context: context
            )
            if let match = idMatches.first(where: isCompatible) {
                return match
            }
        }

        return nil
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
        let normalizedExternalID = candidate.externalID.trimmedOrNil ?? ""
        let candidateBook = LibraryBook(
            title: candidate.title,
            author: candidate.authorLine,
            isbn: candidate.primaryISBN,
            bookDescription: candidate.description ?? "",
            publishedYear: candidate.publishedYear,
            coverURL: candidate.coverURL?.absoluteString ?? "",
            externalProvider: candidate.provider.rawValue,
            externalID: normalizedExternalID,
            sourceURLString: pendingItem.url.absoluteString,
            addedAt: now
        )

        let existingShelfBook = try existingBook(matching: pendingItem, candidate: candidate, context: context)
        var savedBook: LibraryBook?

        if saveToShelf {
            if let existing = existingShelfBook {
                existing.didRead = existing.didRead || asRead
                if let externalID = candidate.externalID.trimmedOrNil {
                    let existingProvider = existing.externalProvider.trimmedOrNil
                    let existingExternalID = existing.externalID.trimmedOrNil
                    let providerCompatible = existingProvider == nil || existingProvider == candidate.provider.rawValue
                    let externalIDCompatible = existingExternalID == nil || existingExternalID == externalID
                    if providerCompatible && externalIDCompatible {
                        existing.externalProvider = candidate.provider.rawValue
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

        for club in destinationClubs {
            let matchingSubmissions = (club.submissions ?? []).filter { submission in
                submission.matchesLibraryBook(candidateBook)
                    || (existingShelfBook.map { submission.matchesLibraryBook($0) } ?? false)
            }
            if !matchingSubmissions.isEmpty {
                if asRead,
                   !matchingSubmissions.contains(where: { $0.status == .completed }),
                   let target = matchingSubmissions.max(by: { $0.submittedAt < $1.submittedAt }) {
                    target.status = .completed
                    target.completedAt = target.completedAt ?? now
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
                context: context
            )
        }

        return savedBook
    }

    static func savePendingImport(
        _ item: SharedImportInbox.PendingImport,
        context: ModelContext
    ) throws -> LibraryBook {
        let book = LibraryBook.fromPendingImport(item)
        context.insert(book)
        try commit("save this import to your Shelf", context: context)
        return book
    }

    static func delete(_ books: [LibraryBook], context: ModelContext) throws {
        let coverURLs = books.map(\.coverURL)
        books.forEach(context.delete)
        try commit(books.count == 1 ? "delete this book" : "delete these books", context: context)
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
        let book = draft.makeLibraryBook()
        context.insert(book)

        guard action != .libraryOnly, let activeClub else {
            try commit("save this book", context: context)
            return book
        }

        let status: BookSubmissionStatus = action == .clubCompleted ? .completed : .proposed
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
        let submission = BookSubmission(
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
        context: ModelContext
    ) throws {
        for club in clubs {
            CoverDataCleanup.clearPersistedCoverData(in: club)
        }
        try commit(operation, context: context)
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

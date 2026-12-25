import SwiftUI
import SwiftData

/// Shared shelf-to-club types used by the iOS and macOS shelf screens. They live
/// here, not in any one view, so no view "owns" logic the others depend on.

/// Outcome of attempting to add a shelf book to the active club's proposals.
enum ShelfClubAddOutcome: Equatable {
    case added(String)
    case alreadyAdded(String)
    case failed(String)

    var title: String {
        switch self {
        case .added:
            "Added to Club"
        case .alreadyAdded:
            "Already in Club"
        case .failed:
            "Couldn't Add to Club"
        }
    }

    var message: String {
        switch self {
        case .added(let clubName):
            "This book is now in \(clubName)'s proposals."
        case .alreadyAdded(let clubName):
            "This book is already in \(clubName)'s proposals or reading history."
        case .failed(let message):
            message
        }
    }

    @MainActor
    static func adding(
        _ book: LibraryBook,
        to club: BookClub?,
        memberID: String,
        memberName: String,
        context: ModelContext
    ) -> ShelfClubAddOutcome {
        guard let club else {
            return .failed("Choose an active club before adding shelf books to club proposals.")
        }
        guard !club.containsLibraryBook(book) else {
            return .alreadyAdded(club.name)
        }

        do {
            try LibraryMutationService.addToClub(
                book,
                club: club,
                memberID: memberID,
                memberName: memberName,
                context: context
            )
            return .added(club.name)
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}

extension BookClub {
    func containsLibraryBook(_ book: LibraryBook) -> Bool {
        (submissions ?? []).contains { $0.matchesLibraryBook(book) }
    }
}

extension BookSubmission {
    /// The Shelf copy of this submission, preferring an exact provider match,
    /// then the same ISBN, then title and author.
    func shelfCopy(in books: [LibraryBook]) -> LibraryBook? {
        let submissionISBN = BookMetadataService.normalizedISBN(isbn)
        return books.first { $0.matchesSubmission(self) }
            ?? books.first { submissionISBN != nil && BookMetadataService.normalizedISBN($0.isbn) == submissionISBN }
            ?? books.first { matchesLibraryBook($0) }
    }

    func matchesLibraryBook(_ book: LibraryBook) -> Bool {
        if book.matchesSubmission(self) {
            return true
        }

        let bookISBN = book.isbn.trimmed.lowercased()
        let submissionISBN = isbn.trimmed.lowercased()
        if !bookISBN.isEmpty, bookISBN == submissionISBN {
            return true
        }

        let bookTitle = book.title.trimmed.lowercased()
        let submissionTitle = title.trimmed.lowercased()
        guard !bookTitle.isEmpty, bookTitle == submissionTitle else {
            return false
        }

        let bookAuthor = book.author.trimmed.lowercased()
        let submissionAuthor = author.trimmed.lowercased()
        return bookAuthor.isEmpty || submissionAuthor.isEmpty || bookAuthor == submissionAuthor
    }
}

/// "Add to <Club>" / "In <Club>" label shared by both Shelf detail screens.
struct ShelfClubAddButtonLabel: View {
    let activeClub: BookClub?
    let isInClub: Bool

    var body: some View {
        Label(title, systemImage: isInClub ? "checkmark.seal.fill" : "person.2.fill")
    }

    private var title: String {
        guard let activeClub else { return "Add to Club" }
        return isInClub ? "In \(activeClub.name)" : "Add to \(activeClub.name)"
    }
}

extension View {
    func shelfClubAddAlert(_ outcome: Binding<ShelfClubAddOutcome?>) -> some View {
        alert(outcome.wrappedValue?.title ?? "", isPresented: .presence(of: outcome)) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(outcome.wrappedValue?.message ?? "")
        }
    }
}

#if os(iOS)
/// Compact card-style labels for a book format, shared by the iOS shelf row and
/// the detail view.
extension LibraryBookFormat {
    var cardLabel: String {
        switch self {
        case .hardcover: "Hardback"
        case .paperback: "Paperback"
        case .ebook: "E-book"
        case .audiobook: "Audio"
        case .other: "Other"
        }
    }

    var cardSystemImage: String {
        switch self {
        case .hardcover: "book.closed.fill"
        case .paperback: "book.fill"
        case .ebook: "ipad"
        case .audiobook: "headphones"
        case .other: "bookmark.fill"
        }
    }
}

#endif

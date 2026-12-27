import Foundation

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
            ?? books.first { matchesISBN(of: $0, normalizedSubmissionISBN: submissionISBN) }
            ?? books.first { matchesTitleAndAuthor(of: $0) }
    }

    func matchesLibraryBook(_ book: LibraryBook) -> Bool {
        book.matchesSubmission(self)
            || matchesISBN(of: book, normalizedSubmissionISBN: BookMetadataService.normalizedISBN(isbn))
            || matchesTitleAndAuthor(of: book)
    }

    private func matchesISBN(of book: LibraryBook, normalizedSubmissionISBN: String?) -> Bool {
        guard let normalizedSubmissionISBN else { return false }
        return BookMetadataService.normalizedISBN(book.isbn) == normalizedSubmissionISBN
    }

    private func matchesTitleAndAuthor(of book: LibraryBook) -> Bool {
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

import Foundation
import SwiftData

/// A Shelf filter plus search text,
/// expressed as a SwiftData predicate so it covers the whole store rather than
/// only the pages loaded so far.
struct LibraryShelfQuery: Equatable {
    // Use the same stable order for desktop lists and offset-based paging.
    static let sortDescriptors: [SortDescriptor<LibraryBook>] = [
        SortDescriptor(\.updatedAt, order: .reverse),
        SortDescriptor(\.libraryID)
    ]

    var filter: LibraryBookFilter = .all
    private(set) var searchText = ""

    init(filter: LibraryBookFilter = .all, searchText: String = "") {
        self.filter = filter
        self.searchText = searchText.trimmed
    }

    var fetchDescriptor: FetchDescriptor<LibraryBook> {
        FetchDescriptor(predicate: predicate, sortBy: Self.sortDescriptors)
    }

    /// `nil` when every book matches.
    ///
    /// `#Predicate` accepts only a single expression, and one holding a filter
    /// plus every search field is too large to type-check. iOS 17 also cannot
    /// combine `#Predicate` values, so the expression tree is composed here
    /// from the same `PredicateExpressions` the macro expands to.
    var predicate: Predicate<LibraryBook>? {
        switch filter {
        case .all:
            guard !searchText.isEmpty else { return nil }
            return Predicate<LibraryBook> { matchesSearch($0) }
        case .owned:
            return predicate { book in
                PredicateExpressions.build_Conjunction(
                    lhs: flag(book, \.isOwned),
                    rhs: PredicateExpressions.build_Negation(flag(book, \.isWishlist))
                )
            }
        case .wishlist:
            return predicate { flag($0, \.isWishlist) }
        case .loaned:
            return predicate { flag($0, \.isOnLoan) }
        }
    }

    private typealias Book = PredicateExpressions.Variable<LibraryBook>

    private func predicate<Filter: StandardPredicateExpression<Bool>>(
        _ filterExpression: (Book) -> Filter
    ) -> Predicate<LibraryBook> {
        guard !searchText.isEmpty else {
            return Predicate<LibraryBook> { filterExpression($0) }
        }
        return Predicate<LibraryBook> {
            PredicateExpressions.build_Conjunction(lhs: filterExpression($0), rhs: matchesSearch($0))
        }
    }

    private func flag(
        _ book: Book,
        _ keyPath: KeyPath<LibraryBook, Bool> & Sendable
    ) -> some StandardPredicateExpression<Bool> {
        PredicateExpressions.build_KeyPath(root: PredicateExpressions.build_Arg(book), keyPath: keyPath)
    }

    private func contains(
        _ book: Book,
        _ keyPath: KeyPath<LibraryBook, String> & Sendable
    ) -> some StandardPredicateExpression<Bool> {
        PredicateExpressions.build_localizedStandardContains(
            PredicateExpressions.build_KeyPath(root: PredicateExpressions.build_Arg(book), keyPath: keyPath),
            PredicateExpressions.build_Arg(searchText)
        )
    }

    private func either(
        _ lhs: some StandardPredicateExpression<Bool>,
        _ rhs: some StandardPredicateExpression<Bool>
    ) -> some StandardPredicateExpression<Bool> {
        PredicateExpressions.build_Disjunction(lhs: lhs, rhs: rhs)
    }

    /// Both shelves display an empty title as "Untitled", so that word finds it too.
    private func matchesSearch(_ book: Book) -> some StandardPredicateExpression<Bool> {
        let untitled = PredicateExpressions.build_Conjunction(
            lhs: PredicateExpressions.build_Arg("Untitled".localizedStandardContains(searchText)),
            rhs: PredicateExpressions.build_Equal(
                lhs: PredicateExpressions.build_KeyPath(
                    root: PredicateExpressions.build_Arg(book),
                    keyPath: \.title
                ),
                rhs: PredicateExpressions.build_Arg("")
            )
        )
        return either(
            either(
                either(contains(book, \.title), contains(book, \.author)),
                either(contains(book, \.isbn), contains(book, \.shelfLocation))
            ),
            either(
                either(contains(book, \.loanedTo), contains(book, \.intendedRecipient)),
                untitled
            )
        )
    }
}

/// Full-store Shelf totals, independent of the active query.
struct LibraryShelfCounts: Equatable {
    var total = 0
    var owned = 0
    var read = 0
    var wishlist = 0
    var signed = 0
    var loaned = 0
    var gifts = 0

    init() {}

    /// Summarizes the live, unfiltered desktop query in a single pass.
    init(books: [LibraryBook]) {
        total = books.count
        for book in books {
            if book.countsAsOwned { owned += 1 }
            if book.isRead { read += 1 }
            if book.isWishlist { wishlist += 1 }
            if book.isSigned { signed += 1 }
            if book.isOnLoan { loaned += 1 }
            if book.hasGiftPlan { gifts += 1 }
        }
    }

    @MainActor
    init(context: ModelContext) throws {
        func count(_ predicate: Predicate<LibraryBook>?) throws -> Int {
            try context.fetchCount(FetchDescriptor<LibraryBook>(predicate: predicate))
        }
        total = try count(nil)
        owned = try count(LibraryShelfQuery(filter: .owned).predicate)
        read = try count(#Predicate<LibraryBook> { $0.didRead || $0.didListenToAudiobook })
        wishlist = try count(LibraryShelfQuery(filter: .wishlist).predicate)
        signed = try count(#Predicate<LibraryBook> { $0.isSigned })
        loaned = try count(LibraryShelfQuery(filter: .loaned).predicate)

        // Whitespace-only recipients are not gifts. Fetch only candidates so
        // the paginated shelf does not have to load the whole library.
        var giftCandidates = FetchDescriptor<LibraryBook>(predicate: #Predicate { $0.intendedRecipient != "" })
        giftCandidates.propertiesToFetch = [\.intendedRecipient]
        gifts = try context.fetch(giftCandidates).count(where: \.hasGiftPlan)
    }
}

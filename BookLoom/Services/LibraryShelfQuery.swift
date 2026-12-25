import Foundation
import SwiftData

/// What the iOS shelf is showing: a `LibraryBookFilter` plus search text,
/// expressed as a SwiftData predicate so it covers the whole store rather than
/// only the pages loaded so far.
struct LibraryShelfQuery: Equatable {
    var filter: LibraryBookFilter = .all
    private(set) var searchText = ""

    init(filter: LibraryBookFilter = .all, searchText: String = "") {
        self.filter = filter
        self.searchText = searchText.trimmed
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

    /// The same fields the macOS shelf searches. Both shelves show a book with
    /// no title as "Untitled", so that word finds it too.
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

/// Full-store totals shown on the iOS shelf.
struct LibraryShelfCounts: Equatable {
    var owned = 0
    var read = 0
    var wishlist = 0
    var loaned = 0
    /// Books matching the current filter and search.
    var matching = 0

    @MainActor
    init(context: ModelContext, query: LibraryShelfQuery) throws {
        func count(_ predicate: Predicate<LibraryBook>?) throws -> Int {
            try context.fetchCount(FetchDescriptor<LibraryBook>(predicate: predicate))
        }
        owned = try count(LibraryShelfQuery(filter: .owned).predicate)
        read = try count(#Predicate<LibraryBook> { $0.didRead || $0.didListenToAudiobook })
        wishlist = try count(LibraryShelfQuery(filter: .wishlist).predicate)
        loaned = try count(LibraryShelfQuery(filter: .loaned).predicate)
        matching = try count(query.predicate)
    }

    init() {}
}

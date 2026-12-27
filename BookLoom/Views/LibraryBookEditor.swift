import Foundation
import SwiftData
import SwiftUI

/// The "Paid" field's text. Each user edit is written to the book right away,
/// like the other detail fields, so leaving the screen never drops it. Nothing
/// is written on dismissal, so a deleted or remotely updated book isn't touched.
struct ShelfPriceDraft {
    private(set) var text: String
    /// Restored while the text is unparseable, so a valid prefix typed on the
    /// way there (the "12" of "12x") doesn't replace the earlier price.
    private var fallbackCents: Int?
    /// The price this draft last saw or wrote; a different one on the book
    /// was changed elsewhere and must not be replaced by the fallback.
    private var knownCents: Int?

    init(_ book: LibraryBook) {
        text = LibraryBookEditor.priceText(for: book)
        fallbackCents = book.purchasePriceCents
        knownCents = book.purchasePriceCents
    }

    /// Applies a user edit, leaving the typed text exactly as entered.
    mutating func type(_ newText: String, into book: LibraryBook) {
        // Fields can write their unchanged text back on focus changes.
        guard newText != text else { return }
        text = newText
        let previousCents = book.purchasePriceCents
        if previousCents != knownCents {
            fallbackCents = previousCents
        }
        if CurrencyTextCodec.parse(newText, currencyCode: book.purchaseCurrencyCode) == .invalid {
            book.purchasePriceCents = fallbackCents
        } else {
            LibraryBookEditor(book).applyPrice(from: newText)
        }
        knownCents = book.purchasePriceCents
        if knownCents != previousCents {
            book.updatedAt = .now
        }
    }

    /// Shows a price changed elsewhere. The draft's own writes leave the
    /// typed text alone.
    mutating func refresh(_ book: LibraryBook) {
        guard book.purchasePriceCents != knownCents else { return }
        self = ShelfPriceDraft(book)
    }

    /// Makes the book's current price the one to fall back to.
    mutating func accept(_ book: LibraryBook) {
        refresh(book)
        fallbackCents = book.purchasePriceCents
    }

    mutating func clear(_ book: LibraryBook) {
        book.purchasePriceCents = nil
        text = ""
        fallbackCents = nil
        knownCents = nil
    }
}

/// Shared editing and save behavior for the iOS and macOS Shelf detail screens.
///
/// `@unchecked Sendable`: SwiftUI's `Binding(get:set:)` closures are
/// `@Sendable`, so the binding factories below capture `self`. The only stored
/// property is a SwiftData `@Model` reference, which isn't `Sendable`, but every
/// caller is a SwiftUI view that touches this type exclusively on the main
/// actor, so the capture is safe in practice.
struct LibraryBookEditor: @unchecked Sendable {
    let book: LibraryBook

    init(_ book: LibraryBook) {
        self.book = book
    }

    // MARK: - Binding factories

    var format: Binding<LibraryBookFormat> {
        Binding(
            get: { book.format },
            set: {
                book.format = $0
                book.updatedAt = .now
            }
        )
    }

    var condition: Binding<LibraryBookCondition> {
        Binding(
            get: { book.condition },
            set: {
                book.condition = $0
                book.updatedAt = .now
            }
        )
    }

    var rating: Binding<Int> {
        Binding(
            get: { min(max(book.personalRatingStars, 0), 5) },
            set: { book.setPersonalRatingStars($0) }
        )
    }

    var owned: Binding<Bool> {
        Binding(
            get: { book.countsAsOwned },
            set: { book.setOwned($0) }
        )
    }

    var wishlist: Binding<Bool> {
        Binding(
            get: { book.isWishlist },
            set: { book.setWishlist($0) }
        )
    }

    var audiobook: Binding<Bool> {
        Binding(
            get: { book.didListenToAudiobook },
            set: { book.setAudiobookListened($0) }
        )
    }

    var loan: Binding<Bool> {
        Binding(
            get: { book.isOnLoan && book.countsAsOwned },
            set: {
                book.isOnLoan = $0
                if $0 {
                    book.setOwned(true)
                    if book.loanedAt == nil {
                        book.loanedAt = .now
                    }
                } else {
                    book.loanedTo = ""
                    book.loanedAt = nil
                    book.loanDueDate = nil
                }
                book.updatedAt = .now
            }
        )
    }

    // MARK: - Price helpers

    /// Parses `priceText` into `book.purchasePriceCents`. Leaves the book
    /// unchanged when the text is non-empty but unparseable. Does not save.
    func applyPrice(from priceText: String) {
        switch CurrencyTextCodec.parse(priceText, currencyCode: book.purchaseCurrencyCode) {
        case .empty:
            book.purchasePriceCents = nil
        case .cents(let cents):
            book.purchasePriceCents = cents
        case .invalid:
            break
        }
    }

    /// The editable price string for a book, formatted to two decimals.
    static func priceText(for book: LibraryBook) -> String {
        CurrencyTextCodec.editableText(for: book.purchasePriceCents)
    }

    // MARK: - Detail saves

    @MainActor
    func saveChanges(in context: ModelContext, priceDraft: inout ShelfPriceDraft) -> LibraryMutationError? {
        book.updatedAt = .now
        do {
            try LibraryMutationService.savePersonalLibraryChanges(context: context)
            priceDraft.accept(book)
            return nil
        } catch {
            // A failed save can leave the registered book showing stale edits
            // until SwiftData fetches its persisted row after rollback.
            let id = book.persistentModelID
            var descriptor = FetchDescriptor<LibraryBook>(predicate: #Predicate { $0.persistentModelID == id })
            descriptor.includePendingChanges = false
            _ = try? context.fetchCount(descriptor)
            _ = try? context.fetch(descriptor)
            priceDraft = ShelfPriceDraft(book)
            return error as? LibraryMutationError
                ?? LibraryMutationError(operation: "save this book", underlying: error)
        }
    }

    @MainActor
    func applyMetadataAndSave(
        _ candidate: BookMetadataCandidate,
        in context: ModelContext,
        priceDraft: inout ShelfPriceDraft
    ) -> LibraryMutationError? {
        let previousCoverURL = book.coverURL
        book.applyMetadata(candidate)
        return saveCoverChange(previousCoverURL: previousCoverURL, in: context, priceDraft: &priceDraft)
    }

    @MainActor
    func applyCoverChangeAndSave(
        _ newCoverURL: String,
        in context: ModelContext,
        priceDraft: inout ShelfPriceDraft
    ) -> LibraryMutationError? {
        let previousCoverURL = book.coverURL
        book.coverURL = newCoverURL
        return saveCoverChange(previousCoverURL: previousCoverURL, in: context, priceDraft: &priceDraft)
    }

    @MainActor
    private func saveCoverChange(
        previousCoverURL: String,
        in context: ModelContext,
        priceDraft: inout ShelfPriceDraft
    ) -> LibraryMutationError? {
        let error = saveChanges(in: context, priceDraft: &priceDraft)
        if error == nil {
            BookCoverCache.pruneUnreferencedManualCovers(previously: [previousCoverURL], in: context)
        }
        return error
    }

    @MainActor
    func clearLoanAndSave(in context: ModelContext, priceDraft: inout ShelfPriceDraft) -> LibraryMutationError? {
        book.isOnLoan = false
        book.loanedTo = ""
        book.loanedAt = nil
        book.loanDueDate = nil
        return saveChanges(in: context, priceDraft: &priceDraft)
    }

    @MainActor
    func clearGiftPlanAndSave(in context: ModelContext, priceDraft: inout ShelfPriceDraft) -> LibraryMutationError? {
        book.intendedRecipient = ""
        book.giftOccasion = ""
        book.giftByDate = nil
        return saveChanges(in: context, priceDraft: &priceDraft)
    }
}

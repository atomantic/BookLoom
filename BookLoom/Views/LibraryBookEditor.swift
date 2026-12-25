import Foundation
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

/// Shared edit logic for a single `LibraryBook`, used by both the iOS
/// (`MobileLibraryBookDetailView`) and macOS (`LibraryBookDetailView`) detail
/// screens. Both platforms previously carried byte-identical copies of the
/// seven `Binding` factories and the field-clear mutators below.
///
/// This is a value type wrapping the book; it does **not** persist. Each detail
/// view owns its own save semantics (the platforms differ in exactly when they
/// call `context.save()`), so this type only mutates model fields. Callers
/// invoke their own save after a mutator returns.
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

    // MARK: - Field mutators (no save)

    /// Clears the loan state. Does not save.
    func clearLoan() {
        book.isOnLoan = false
        book.loanedTo = ""
        book.loanedAt = nil
        book.loanDueDate = nil
        book.updatedAt = .now
    }

    /// Clears the gift plan. Does not save.
    func clearGiftPlan() {
        book.intendedRecipient = ""
        book.giftOccasion = ""
        book.giftByDate = nil
        book.updatedAt = .now
    }
}

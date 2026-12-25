import XCTest
@testable import BookLoom

final class CurrencyTextCodecTests: XCTestCase {
    private let usLocale = Locale(identifier: "en_US")
    private let frenchLocale = Locale(identifier: "fr_FR")

    func test_parseTreatsEmptyAndWhitespaceOnlyInputAsEmpty() {
        XCTAssertEqual(CurrencyTextCodec.parse("", locale: usLocale), .empty)
        XCTAssertEqual(CurrencyTextCodec.parse(" \n\t", locale: usLocale), .empty)
    }

    func test_parseAcceptsCurrencyAndGroupingSymbols() {
        XCTAssertEqual(
            CurrencyTextCodec.parse("$1,234.56", locale: usLocale, currencyCode: "USD"),
            .cents(123_456)
        )
        XCTAssertEqual(
            CurrencyTextCodec.parse("USD 1,234.56", locale: usLocale, currencyCode: "USD"),
            .cents(123_456)
        )
    }

    func test_parseUsesLocaleDecimalAndGroupingSeparators() {
        XCTAssertEqual(
            CurrencyTextCodec.parse("1\u{202F}234,56 €", locale: frenchLocale, currencyCode: "EUR"),
            .cents(123_456)
        )
        XCTAssertEqual(
            CurrencyTextCodec.parse("1\u{00A0}234,56\u{00A0}kr", locale: Locale(identifier: "sv_SE"), currencyCode: "SEK"),
            .cents(123_456)
        )
    }

    func test_parseAcceptsFractionWithoutLeadingZero() {
        XCTAssertEqual(CurrencyTextCodec.parse(".50", locale: usLocale), .cents(50))
        XCTAssertEqual(CurrencyTextCodec.parse(",50", locale: frenchLocale), .cents(50))
    }

    func test_parseAcceptsFormatterGeneratedBidirectionalCurrencyText() {
        let locale = Locale(identifier: "ar_SA")
        let formatted = CurrencyTextCodec.displayText(for: 123_456, currencyCode: "SAR", locale: locale)

        XCTAssertEqual(
            CurrencyTextCodec.parse(formatted, locale: locale, currencyCode: "SAR"),
            .cents(123_456)
        )
    }

    func test_parseUsesCurrencySpecificDecimalSeparator() {
        let locale = Locale(identifier: "pt_CV")
        let formatted = CurrencyTextCodec.displayText(for: 123_456, currencyCode: "CVE", locale: locale)
        let editable = CurrencyTextCodec.editableText(for: 123_456, locale: locale)

        XCTAssertEqual(
            CurrencyTextCodec.parse(formatted, locale: locale, currencyCode: "CVE"),
            .cents(123_456)
        )
        XCTAssertEqual(
            CurrencyTextCodec.parse(editable, locale: locale, currencyCode: "CVE"),
            .cents(123_456)
        )
    }

    func test_parseAcceptsNegativeValues() {
        XCTAssertEqual(
            CurrencyTextCodec.parse("-$12.34", locale: usLocale, currencyCode: "USD"),
            .cents(-1_234)
        )
        let southAfricanLocale = Locale(identifier: "en_ZA")
        let formatted = CurrencyTextCodec.displayText(
            for: -123_456,
            currencyCode: "ZAR",
            locale: southAfricanLocale
        )
        XCTAssertEqual(
            CurrencyTextCodec.parse(formatted, locale: southAfricanLocale, currencyCode: "ZAR"),
            .cents(-123_456)
        )
    }

    func test_parseRoundsFractionalCentsIntoStoredRepresentation() {
        XCTAssertEqual(CurrencyTextCodec.parse("12.345", locale: usLocale), .cents(1_235))
    }

    func test_parseRejectsMalformedInput() {
        XCTAssertEqual(CurrencyTextCodec.parse("12.34abc", locale: usLocale), .invalid)
        XCTAssertEqual(CurrencyTextCodec.parse("$12,34.56", locale: usLocale), .invalid)
        XCTAssertEqual(CurrencyTextCodec.parse("12.3.4", locale: usLocale), .invalid)
        XCTAssertEqual(CurrencyTextCodec.parse("--12.34", locale: usLocale), .invalid)
        XCTAssertEqual(CurrencyTextCodec.parse("12²", locale: usLocale), .invalid)
        XCTAssertEqual(CurrencyTextCodec.parse("€12.34", locale: usLocale, currencyCode: "USD"), .invalid)
        XCTAssertEqual(CurrencyTextCodec.parse("1 2 3 4.56", locale: usLocale), .invalid)
        XCTAssertEqual(CurrencyTextCodec.parse(String(repeating: "9", count: 100), locale: usLocale), .invalid)
    }

    func test_formattingPreservesStoredCentsAndPresentationStyles() {
        XCTAssertEqual(CurrencyTextCodec.editableText(for: 123_456, locale: usLocale), "1234.56")
        XCTAssertEqual(CurrencyTextCodec.editableText(for: 123_456, locale: frenchLocale), "1234,56")
        XCTAssertEqual(
            CurrencyTextCodec.displayText(for: 123_456, currencyCode: "USD", locale: usLocale),
            "$1,234.56"
        )
        XCTAssertEqual(
            CurrencyTextCodec.displayText(for: 123_456, currencyCode: "JPY", locale: usLocale),
            "¥1,235"
        )
    }

    func test_editorPreservesExistingPriceForInvalidTextAndClearsEmptyText() {
        let book = LibraryBook(title: "Piranesi")
        book.purchasePriceCents = 2_800
        let editor = LibraryBookEditor(book)

        editor.applyPrice(from: "malformed")
        XCTAssertEqual(book.purchasePriceCents, 2_800)

        editor.applyPrice(from: "31")
        XCTAssertEqual(book.purchasePriceCents, 3_100)

        editor.applyPrice(from: "")
        XCTAssertNil(book.purchasePriceCents)
    }

    func test_priceDraftCommitsEachValidEditWithoutReformattingText() {
        let book = LibraryBook(title: "Piranesi")
        var draft = ShelfPriceDraft(book)

        for text in ["1", "12", wholeAndSeparator] {
            draft.type(text, into: book)
            XCTAssertEqual(draft.text, text)
        }
        XCTAssertEqual(book.purchasePriceCents, 1_200)

        draft.type("", into: book)
        XCTAssertNil(book.purchasePriceCents)
    }

    func test_priceDraftKeepsEarlierPriceWhileTextIsInvalid() {
        let book = LibraryBook(title: "Piranesi")
        book.purchasePriceCents = 2_800
        var draft = ShelfPriceDraft(book)

        draft.type("1", into: book)
        draft.type("1x", into: book)
        XCTAssertEqual(book.purchasePriceCents, 2_800)

        draft.type("30", into: book)
        draft.accept(book)
        draft.type("4", into: book)
        draft.type("4x", into: book)
        XCTAssertEqual(book.purchasePriceCents, 3_000)

        draft.clear(book)
        draft.type("x", into: book)
        XCTAssertNil(book.purchasePriceCents)
    }

    func test_priceDraftIgnoresUnchangedTextWrittenBack() {
        let book = LibraryBook(title: "Piranesi")
        book.purchasePriceCents = 2_800
        var draft = ShelfPriceDraft(book)
        book.purchasePriceCents = 3_500

        draft.type(draft.text, into: book)

        XCTAssertEqual(book.purchasePriceCents, 3_500)
    }

    func test_priceDraftInvalidTextKeepsPriceChangedElsewhere() {
        let book = LibraryBook(title: "Piranesi")
        book.purchasePriceCents = 2_800
        var draft = ShelfPriceDraft(book)
        book.purchasePriceCents = 3_500

        draft.type("x", into: book)

        XCTAssertEqual(book.purchasePriceCents, 3_500)
    }

    func test_priceDraftRefreshShowsOnlyPricesChangedElsewhere() {
        let book = LibraryBook(title: "Piranesi")
        var draft = ShelfPriceDraft(book)

        draft.type("5", into: book)
        draft.refresh(book)
        XCTAssertEqual(draft.text, "5")

        book.purchasePriceCents = 3_500
        draft.refresh(book)
        XCTAssertEqual(draft.text, LibraryBookEditor.priceText(for: book))
    }

    func test_priceDraftAcceptBeforeRefreshStillShowsPriceChangedElsewhere() {
        let book = LibraryBook(title: "Piranesi")
        var draft = ShelfPriceDraft(book)
        book.purchasePriceCents = 3_500

        draft.accept(book)
        draft.refresh(book)

        XCTAssertEqual(draft.text, LibraryBookEditor.priceText(for: book))
    }

    func test_priceDraftTouchesUpdatedAtOnlyWhenThePriceChanges() {
        let book = LibraryBook(title: "Piranesi")
        book.purchasePriceCents = 2_800
        book.updatedAt = .distantPast
        var draft = ShelfPriceDraft(book)

        draft.type("28", into: book)
        XCTAssertEqual(book.updatedAt, .distantPast)

        draft.type("29", into: book)
        XCTAssertGreaterThan(book.updatedAt, .distantPast)
    }

    private var wholeAndSeparator: String {
        "12" + (Locale.current.decimalSeparator ?? ".")
    }

    func test_addDraftPreservesExistingPriceForInvalidText() {
        let book = LibraryBook(title: "Piranesi")
        book.purchasePriceCents = 2_800
        var draft = AddBookDraft()
        draft.priceText = "28.OO"

        draft.applyLibraryFields(to: book, preservingExistingTracking: true)

        XCTAssertEqual(book.purchasePriceCents, 2_800)
    }
}

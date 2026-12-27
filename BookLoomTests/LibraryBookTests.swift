import XCTest
@testable import BookLoom

final class LibraryBookTests: XCTestCase {
    func test_pendingImportCopiesIntoPersonalLibraryBook() {
        let url = URL(string: "https://www.goodreads.com/book/show/35959740-circe")!
        var pending = SharedImportInbox.PendingImport(
            url: url,
            enqueuedAt: Date(timeIntervalSince1970: 100)
        )
        pending.title = "Circe"
        pending.author = "Madeline Miller"
        pending.isbn = "9780316556347"
        pending.externalProvider = BookMetadataProvider.goodreads.rawValue
        pending.externalID = "35959740"
        pending.coverURLString = "https://example.com/circe.jpg"
        pending.metadataFetchedAt = Date(timeIntervalSince1970: 200)

        let book = LibraryBook.fromPendingImport(pending, now: Date(timeIntervalSince1970: 300))

        XCTAssertEqual(book.title, "Circe")
        XCTAssertEqual(book.author, "Madeline Miller")
        XCTAssertEqual(book.isbn, "9780316556347")
        XCTAssertEqual(book.externalProvider, BookMetadataProvider.goodreads.rawValue)
        XCTAssertEqual(book.externalID, "35959740")
        XCTAssertEqual(book.sourceURLString, url.absoluteString)
    }

    func test_ownershipBadgesSummarizeDesktopManagementState() {
        let book = LibraryBook(title: "Piranesi", author: "Susanna Clarke")
        book.didRead = true
        book.didListenToAudiobook = true
        book.isSigned = true
        book.isOnLoan = true
        book.loanedTo = "Owen"
        book.intendedRecipient = "Sam"
        book.purchasePriceCents = 2800
        book.purchaseCurrencyCode = "USD"

        XCTAssertTrue(book.ownershipBadges.contains("Read"))
        XCTAssertTrue(book.ownershipBadges.contains("Audio"))
        XCTAssertTrue(book.ownershipBadges.contains("Signed"))
        XCTAssertTrue(book.ownershipBadges.contains("On loan"))
        XCTAssertTrue(book.ownershipBadges.contains("Gift planned"))
        XCTAssertFalse(book.ownershipBadges.isEmpty)
    }

    func test_submissionCanBeCopiedIntoPersonalLibraryBook() {
        let submission = BookSubmission(
            title: "Project Hail Mary",
            author: "Andy Weir",
            isbn: "9780593135204",
            coverURL: "https://example.com/hail-mary.jpg",
            externalProvider: BookMetadataProvider.openLibrary.rawValue,
            externalID: "/works/OL21745884W"
        )

        let book = LibraryBook.fromSubmission(submission)

        XCTAssertEqual(book.title, submission.title)
        XCTAssertEqual(book.author, submission.author)
        XCTAssertEqual(book.isbn, submission.isbn)
        XCTAssertTrue(book.matchesSubmission(submission))
    }

    func test_ratingMarksBookRead() {
        let book = LibraryBook(title: "Piranesi", author: "Susanna Clarke")

        book.setPersonalRatingStars(4)

        XCTAssertEqual(book.personalRatingStars, 4)
        XCTAssertTrue(book.didRead)
    }

    func test_audiobookMarksBookRead() {
        let book = LibraryBook(title: "Piranesi", author: "Susanna Clarke")

        book.setAudiobookListened(true)

        XCTAssertTrue(book.didListenToAudiobook)
        XCTAssertTrue(book.didRead)
        XCTAssertTrue(book.isRead)
    }

    func test_unownedReadTrackingDoesNotCountAsOwnedOrWishlist() {
        let book = LibraryBook(title: "Borrowed Book", author: "Reader")

        book.setOwned(false)
        book.didRead = true

        XCTAssertFalse(book.countsAsOwned)
        XCTAssertFalse(book.isWishlist)
        XCTAssertTrue(book.isRead)
        XCTAssertTrue(book.ownershipBadges.contains("Not owned"))
        XCTAssertTrue(book.ownershipBadges.contains("Read"))
    }

    func test_wishlistBookSurfacesWishlistBadge() {
        let book = LibraryBook(title: "The Bee Sting", author: "Paul Murray")
        XCTAssertFalse(book.isWishlist)
        XCTAssertFalse(book.ownershipBadges.contains("Wishlist"))

        book.setWishlist(true)

        XCTAssertTrue(book.isWishlist)
        XCTAssertFalse(book.countsAsOwned)
        XCTAssertTrue(book.ownershipBadges.contains("Wishlist"))
    }

    func test_applyingMetadataRefreshesBookDetails() {
        let sourceURL = URL(string: "https://openlibrary.org/works/OL20893680W")!
        let coverURL = URL(string: "https://covers.openlibrary.org/b/id/10226290-L.jpg")!
        let candidate = BookMetadataCandidate(
            provider: .openLibrary,
            externalID: "/works/OL20893680W",
            title: "Piranesi",
            authors: ["Susanna Clarke"],
            publishedYear: 2020,
            isbn: "9781635575637",
            coverURL: coverURL,
            description: "A house with endless halls.",
            sourceURL: sourceURL
        )
        let book = LibraryBook(title: "Wrong title", author: "Wrong author")

        book.applyMetadata(candidate)

        XCTAssertEqual(book.title, "Piranesi")
        XCTAssertEqual(book.author, "Susanna Clarke")
        XCTAssertEqual(book.isbn, "9781635575637")
        XCTAssertEqual(book.coverURL, coverURL.absoluteString)
        XCTAssertEqual(book.sourceURLString, sourceURL.absoluteString)
    }
}

final class MemberIdentityMatchTests: XCTestCase {
    func test_nonEmptyStableIDTakesPrecedenceOverDisplayName() {
        XCTAssertTrue(MemberIdentityMatch.matches(
            storedMemberID: "member-alex",
            storedMemberName: "Old Name",
            memberID: "member-alex",
            memberName: "New Name"
        ))
        XCTAssertFalse(MemberIdentityMatch.matches(
            storedMemberID: "member-sam",
            storedMemberName: "Alex",
            memberID: "member-alex",
            memberName: "Alex"
        ))
    }

    func test_legacyNameFallbackOnlyAppliesWhenStoredIDIsEmpty() {
        XCTAssertTrue(MemberIdentityMatch.matches(
            storedMemberID: "",
            storedMemberName: "Alex",
            memberID: "member-alex",
            memberName: "Alex"
        ))
        XCTAssertFalse(MemberIdentityMatch.matches(
            storedMemberID: "member-sam",
            storedMemberName: "Alex",
            memberID: "",
            memberName: "Alex"
        ))
    }

    func test_emptyCurrentIDStillMatchesLegacyName() {
        XCTAssertTrue(MemberIdentityMatch.matches(
            storedMemberID: "",
            storedMemberName: "Alex",
            memberID: "",
            memberName: "Alex"
        ))
    }

    func test_submissionMatchesManualShelfBookByTitleAndAuthor() {
        let submission = BookSubmission(title: "Piranesi", author: "Susanna Clarke")

        XCTAssertTrue(submission.matchesLibraryBook(LibraryBook(title: " piranesi ", author: "SUSANNA CLARKE")))
        XCTAssertTrue(submission.matchesLibraryBook(LibraryBook(title: "Piranesi", author: "")))
        XCTAssertFalse(submission.matchesLibraryBook(LibraryBook(title: "Piranesi", author: "Someone Else")))
        XCTAssertFalse(submission.matchesLibraryBook(LibraryBook(title: "Circe", author: "Susanna Clarke")))
    }

    func test_submissionMatchesShelfBookByISBNOrExternalID() {
        let submission = BookSubmission(
            title: "Project Hail Mary",
            author: "Andy Weir",
            isbn: "9780593135204",
            externalProvider: BookMetadataProvider.openLibrary.rawValue,
            externalID: "/works/OL21745884W"
        )
        let sameISBN = LibraryBook(title: "Different Edition Title", author: "")
        sameISBN.isbn = "978-0-593-13520-4"
        let sameExternalID = LibraryBook(title: "Renamed", author: "")
        sameExternalID.externalProvider = submission.externalProvider
        sameExternalID.externalID = submission.externalID

        XCTAssertTrue(submission.matchesLibraryBook(sameISBN))
        XCTAssertTrue(submission.matchesLibraryBook(sameExternalID))
        XCTAssertFalse(submission.matchesLibraryBook(LibraryBook(title: "", author: "")))
    }

    func test_submissionDoesNotMatchShelfBookByPlaceholderISBN() {
        for placeholder in ["n/a", "unknown"] {
            let submission = BookSubmission(title: "Piranesi", isbn: placeholder)
            let book = LibraryBook(title: "Circe", isbn: placeholder)

            XCTAssertFalse(submission.matchesLibraryBook(book))
            XCTAssertNil(submission.shelfCopy(in: [book]))
        }
    }

    func test_submissionMatchesPaddedProviderAndIDOnEitherSide() {
        let submission = BookSubmission(title: "Piranesi", externalProvider: "goodreads", externalID: "50202953")
        let book = LibraryBook(title: "Different Edition Title", externalProvider: " goodreads ", externalID: " 50202953 ")

        XCTAssertTrue(book.matchesSubmission(submission))
        XCTAssertTrue(submission.matchesLibraryBook(book))
        XCTAssertTrue(submission.shelfCopy(in: [book]) === book)

        book.externalProvider = "goodreads"
        book.externalID = "50202953"
        submission.externalProvider = " goodreads "
        submission.externalID = " 50202953 "

        XCTAssertTrue(book.matchesSubmission(submission))
    }

    func test_submissionDoesNotMatchShelfBookByWhitespaceOnlyProviderOrID() {
        let submission = BookSubmission(title: "Piranesi", externalProvider: " ", externalID: "50202953")
        let book = LibraryBook(title: "Circe", externalProvider: " ", externalID: "50202953")

        XCTAssertFalse(book.matchesSubmission(submission))

        book.externalProvider = "goodreads"
        submission.externalProvider = "goodreads"
        book.externalID = " "
        submission.externalID = " "

        XCTAssertFalse(book.matchesSubmission(submission))
    }

    func test_clubContainsLibraryBookOnlyWhenASubmissionMatches() {
        let club = BookClub(name: "Night Owls")
        let book = LibraryBook(title: "Piranesi", author: "Susanna Clarke")
        XCTAssertFalse(club.containsLibraryBook(book))

        club.addSubmission(BookSubmission(title: "Piranesi", author: "Susanna Clarke"))

        XCTAssertTrue(club.containsLibraryBook(book))
        XCTAssertFalse(club.containsLibraryBook(LibraryBook(title: "Circe", author: "Madeline Miller")))
    }
}

import Foundation
import os
import XCTest
@testable import BookLoom

final class BookMetadataServiceTests: XCTestCase {
    override func tearDown() {
        super.tearDown()
        MockURLProtocol.responses = [:]
        MockURLProtocol.statusCodes = [:]
        MockURLProtocol.responseGates = [:]
        MockURLProtocol.requests.withLock { $0.removeAll() }
    }

    func test_defaultURLSession_disablesCookiesAndDiskURLCache() {
        let metadataConfig = BookMetadataService().urlSession.configuration
        XCTAssertFalse(metadataConfig.httpShouldSetCookies)
        XCTAssertEqual(metadataConfig.httpCookieAcceptPolicy, .never)
        XCTAssertNil(metadataConfig.httpCookieStorage)
        XCTAssertNil(metadataConfig.urlCache)
        XCTAssertEqual(metadataConfig.requestCachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(metadataConfig.timeoutIntervalForRequest, 15)
        XCTAssertEqual(metadataConfig.timeoutIntervalForResource, 30)
        XCTAssertTrue(BookMetadataService().urlSession === URLSession.bookLoomEphemeral)
        XCTAssertFalse(BookMetadataService().urlSession === URLSession.shared)

        let accelerandoService = AccelerandoBookService()
        XCTAssertTrue(accelerandoService.urlSession === URLSession.bookLoomEphemeral)
        XCTAssertFalse(accelerandoService.urlSession.configuration.httpShouldSetCookies)
        XCTAssertEqual(accelerandoService.urlSession.configuration.httpCookieAcceptPolicy, .never)
        XCTAssertNil(accelerandoService.urlSession.configuration.httpCookieStorage)
        XCTAssertNil(accelerandoService.urlSession.configuration.urlCache)
        XCTAssertEqual(accelerandoService.urlSession.configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)
    }

    func test_lookupISBNEnrichesOnlyFirstOpenLibraryCandidate() async throws {
        let searchURL = "https://openlibrary.org/search.json?isbn=9781419707742&fields=key,title,author_name,first_publish_year,cover_i,isbn&limit=3"
        MockURLProtocol.responses = [
            searchURL: #"{"docs":[{"key":"/works/OL1W","title":"First","isbn":["9781419707742"]},{"key":"/works/OL2W","title":"Second","isbn":["9781419707742"]},{"key":"/works/OL3W","title":"Third","isbn":["9781419707742"]}]}"#.data(using: .utf8)!,
            "https://openlibrary.org/works/OL1W.json": #"{"description":"First detail"}"#.data(using: .utf8)!
        ]

        let candidate = try await BookMetadataService(urlSession: .mocked, cache: nil).lookupISBN("9781419707742")

        XCTAssertEqual(candidate.externalID, "OL1W")
        let urls = MockURLProtocol.requests.withLock { $0.compactMap { $0.url?.absoluteString } }
        XCTAssertEqual(urls.filter { $0.contains("/works/") }, ["https://openlibrary.org/works/OL1W.json"])
    }

    func test_metadataCacheRemovesExpiredFilesFromDisk() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookLoomExpiredMetadata-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let now = Date.now
        let expiredCache = BookMetadataCache(rootURL: base, timeToLive: 60)
        let candidate = BookMetadataCandidate(
            provider: .openLibrary,
            externalID: "OL-expired",
            title: "Expired",
            authors: [],
            publishedYear: nil,
            isbn: nil,
            coverURL: nil,
            description: nil,
            sourceURL: nil
        )
        await expiredCache.store(candidate, isbn: "9780000000000", now: now.addingTimeInterval(-120))
        let file = try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: base.appendingPathComponent("BookMetadataCache"), includingPropertiesForKeys: nil).first)

        let unrelatedLookup = await expiredCache.cachedResults(
            title: "Different title",
            author: "Different author",
            now: now.addingTimeInterval(60 * 60 * 24 + 1)
        )
        XCTAssertNil(unrelatedLookup)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func test_searchReturnsRankedOpenLibraryMetadataWithDescriptionAndCover() async throws {
        MockURLProtocol.responses = [
            "https://openlibrary.org/search.json?title=Hyperion&author=Dan%20Simmons&fields=key,title,author_name,first_publish_year,cover_i,isbn&limit=8": """
            {
              "docs": [
                {
                  "key": "/works/OL1963251W",
                  "title": "The Fall of Hyperion",
                  "author_name": ["Dan Simmons"],
                  "first_publish_year": 1990,
                  "cover_i": 484900,
                  "isbn": ["9780575099937"]
                },
                {
                  "key": "/works/OL1963268W",
                  "title": "Hyperion",
                  "author_name": ["Dan Simmons"],
                  "first_publish_year": 1989,
                  "cover_i": 380332,
                  "isbn": ["9780553283686"]
                }
              ]
            }
            """.data(using: .utf8)!,
            "https://openlibrary.org/works/OL1963251W.json": """
            {"description": "Second book.", "covers": [484900]}
            """.data(using: .utf8)!,
            "https://openlibrary.org/works/OL1963268W.json": """
            {"description": {"value": "**The Hyperion Cantos begins.**"}, "covers": [380332]}
            """.data(using: .utf8)!
        ]

        let service = BookMetadataService(urlSession: .mocked, cache: nil)
        let results = try await service.search(title: "Hyperion", author: "Dan Simmons")

        XCTAssertEqual(results.first?.title, "Hyperion")
        XCTAssertEqual(results.first?.authorLine, "Dan Simmons")
        XCTAssertEqual(results.first?.publishedYear, 1989)
        XCTAssertEqual(results.first?.isbn, "9780553283686")
        XCTAssertEqual(results.first?.description, "The Hyperion Cantos begins.")
        XCTAssertEqual(results.first?.coverURL?.absoluteString, "https://covers.openlibrary.org/b/id/380332-L.jpg?default=false")
    }

    func test_searchedMetadataAppliesOntoSubmission() async throws {
        // End-to-end: a real `service.search(...)` against mocked Open Library
        // responses, then `applyMetadata` onto a fresh submission. This replaces
        // an earlier test that only constructed a BookSubmission directly and
        // read back its init values without ever touching BookMetadataService.
        MockURLProtocol.responses = [
            "https://openlibrary.org/search.json?title=Piranesi&author=Susanna%20Clarke&fields=key,title,author_name,first_publish_year,cover_i,isbn&limit=8": """
            {
              "docs": [
                {
                  "key": "/works/OL20893680W",
                  "title": "Piranesi",
                  "author_name": ["Susanna Clarke"],
                  "first_publish_year": 2020,
                  "cover_i": 10226290,
                  "isbn": ["9781635575637"]
                }
              ]
            }
            """.data(using: .utf8)!,
            "https://openlibrary.org/works/OL20893680W.json": """
            {"description": "A labyrinthine novel.", "covers": [10226290]}
            """.data(using: .utf8)!
        ]

        let service = BookMetadataService(urlSession: .mocked, cache: nil)
        let results = try await service.search(title: "Piranesi", author: "Susanna Clarke")
        let candidate = try XCTUnwrap(results.first)

        let submission = BookSubmission(submittedBy: "Alex")
        submission.coverData = Data([1, 2, 3]) // stale bytes applyMetadata must clear
        submission.applyMetadata(candidate)

        XCTAssertEqual(submission.title, "Piranesi")
        XCTAssertEqual(submission.author, "Susanna Clarke")
        XCTAssertEqual(submission.isbn, "9781635575637")
        XCTAssertEqual(submission.bookDescription, "A labyrinthine novel.")
        XCTAssertEqual(submission.publishedYear, 2020)
        XCTAssertEqual(submission.coverImageURL?.host(), "covers.openlibrary.org")
        XCTAssertEqual(submission.externalProvider, "Open Library")
        XCTAssertEqual(submission.externalID, "OL20893680W")
        XCTAssertNil(submission.coverData, "applyMetadata must clear stale cover bytes")
    }

    func test_goodreadsBookID_extractsIDFromVariousURLShapes() {
        XCTAssertEqual(
            BookMetadataService.goodreadsBookID(from: URL(string: "https://www.goodreads.com/book/show/60233239")!),
            "60233239"
        )
        XCTAssertEqual(
            BookMetadataService.goodreadsBookID(from: URL(string: "https://www.goodreads.com/book/show/60233239-babel")!),
            "60233239"
        )
        XCTAssertEqual(
            BookMetadataService.goodreadsBookID(from: URL(string: "https://goodreads.com/book/show/12345-some-slug?utm=foo")!),
            "12345"
        )
        XCTAssertNil(
            BookMetadataService.goodreadsBookID(from: URL(string: "https://www.goodreads.com/author/show/123")!)
        )
        XCTAssertNil(
            BookMetadataService.goodreadsBookID(from: URL(string: "https://example.com/book/show/60233239")!)
        )
    }

    func test_parseGoodreadsHTML_pullsTitleAuthorISBNCoverDescriptionFromJSONLD() throws {
        let html = """
        <html><head>
        <meta property="og:title" content="Babel: An Arcane History"/>
        <meta property="og:image" content="https://m.media-amazon.com/og-cover.jpg"/>
        <meta name="description" content="Falls into a tale of language and empire."/>
        <script type="application/ld+json">
        {
          "@context":"https://schema.org",
          "@type":"Book",
          "name":"Babel: Or the Necessity of Violence",
          "image":"https://m.media-amazon.com/cover.jpg",
          "isbn":"0063021420",
          "datePublished":"2022-08-23",
          "author":[{"@type":"Person","name":"R.F. Kuang"}],
          "description":"An incandescent novel about translation, power, and revolution."
        }
        </script>
        </head><body></body></html>
        """

        let candidate = BookMetadataService.parseGoodreadsHTML(
            html,
            bookID: "60233239",
            sourceURL: URL(string: "https://www.goodreads.com/book/show/60233239")!
        )

        XCTAssertEqual(candidate?.provider, .goodreads)
        XCTAssertEqual(candidate?.externalID, "60233239")
        XCTAssertEqual(candidate?.title, "Babel: Or the Necessity of Violence")
        XCTAssertEqual(candidate?.authors, ["R.F. Kuang"])
        XCTAssertEqual(candidate?.isbn, "0063021420")
        XCTAssertEqual(candidate?.publishedYear, 2022)
        XCTAssertEqual(candidate?.coverURL?.absoluteString, "https://m.media-amazon.com/cover.jpg")
        XCTAssertEqual(candidate?.description, "An incandescent novel about translation, power, and revolution.")
    }

    func test_parseGoodreadsHTML_fallsBackToOpenGraphWhenJSONLDIsMissing() throws {
        let html = """
        <html><head>
        <meta property="og:title" content="Some Book Title"/>
        <meta property="og:image" content="https://m.media-amazon.com/cover.jpg"/>
        <meta property="og:description" content="A great read."/>
        <meta property="books:isbn" content="9781234567890"/>
        </head><body></body></html>
        """

        let candidate = BookMetadataService.parseGoodreadsHTML(
            html,
            bookID: "999",
            sourceURL: URL(string: "https://www.goodreads.com/book/show/999")!
        )

        XCTAssertEqual(candidate?.title, "Some Book Title")
        XCTAssertEqual(candidate?.coverURL?.absoluteString, "https://m.media-amazon.com/cover.jpg")
        XCTAssertEqual(candidate?.isbn, "9781234567890")
        XCTAssertEqual(candidate?.description, "A great read.")
    }

    func test_parseGoodreadsHTML_decodesAmpersandsAndApostrophesInTitleAndAuthor() throws {
        let html = """
        <html><head>
        <script type="application/ld+json">
        {
          "@context":"https://schema.org",
          "@type":"Book",
          "name":"Tom &amp; Jerry's Big Day",
          "author":[{"@type":"Person","name":"Jane O&#39;Hara"}]
        }
        </script>
        </head></html>
        """

        let candidate = BookMetadataService.parseGoodreadsHTML(
            html,
            bookID: "1",
            sourceURL: URL(string: "https://www.goodreads.com/book/show/1")!
        )

        XCTAssertEqual(candidate?.title, "Tom & Jerry's Big Day")
        XCTAssertEqual(candidate?.authors, ["Jane O'Hara"])
    }

    func test_importFromGoodreads_fetchesAndParsesPage() async throws {
        let html = """
        <html><head>
        <script type="application/ld+json">
        {
          "@context":"https://schema.org",
          "@type":"Book",
          "name":"Imported Book",
          "image":"https://m.media-amazon.com/cover.jpg",
          "isbn":"9780000000001",
          "author":[{"@type":"Person","name":"Author One"}]
        }
        </script>
        </head></html>
        """

        MockURLProtocol.responses = [
            "https://www.goodreads.com/book/show/60233239": html.data(using: .utf8)!
        ]

        let service = BookMetadataService(urlSession: .mocked, cache: nil)
        let candidate = try await service.importFromGoodreads(
            url: URL(string: "https://www.goodreads.com/book/show/60233239-babel")!
        )

        XCTAssertEqual(candidate.title, "Imported Book")
        XCTAssertEqual(candidate.authors, ["Author One"])
        XCTAssertEqual(candidate.isbn, "9780000000001")
        XCTAssertEqual(candidate.coverURL?.absoluteString, "https://m.media-amazon.com/cover.jpg")
        XCTAssertEqual(candidate.provider, .goodreads)
    }

    func test_importFromGoodreads_usesDiskCacheAcrossServiceInstances() async throws {
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookLoomGoodreadsMetadataCache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cacheURL) }

        let url = URL(string: "https://www.goodreads.com/book/show/60233239")!
        MockURLProtocol.responses = [
            url.absoluteString: Data(#"<meta property="og:title" content="Disk Cached Book">"#.utf8)
        ]

        let firstService = BookMetadataService(urlSession: .mocked, cache: BookMetadataCache(rootURL: cacheURL))
        let first = try await firstService.importFromGoodreads(url: url)
        XCTAssertEqual(first.title, "Disk Cached Book")

        MockURLProtocol.responses = [:]
        let secondService = BookMetadataService(urlSession: .mocked, cache: BookMetadataCache(rootURL: cacheURL))
        let second = try await secondService.importFromGoodreads(
            url: URL(string: "https://www.goodreads.com/book/show/60233239-babel?from_search=true")!
        )
        XCTAssertEqual(second, first)
        XCTAssertEqual(MockURLProtocol.requestCount(for: url), 1)
    }

    func test_goodreadsCache_expiresDiskEntryAfterTTL() async throws {
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookLoomGoodreadsMetadataCache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let cache = BookMetadataCache(rootURL: cacheURL, timeToLive: 60)
        let bookID = "60233239"
        let url = URL(string: "https://www.goodreads.com/book/show/\(bookID)")!
        let candidate = try XCTUnwrap(BookMetadataService.parseGoodreadsHTML(
            #"<meta property="og:title" content="Expiring Book">"#, bookID: bookID, sourceURL: url
        ))

        let storedAt = Date(timeIntervalSince1970: 1_000)
        await cache.store(candidate, goodreadsBookID: bookID, now: storedAt)

        let fresh = await cache.cachedGoodreads(bookID: bookID, now: storedAt.addingTimeInterval(60))
        let expired = await cache.cachedGoodreads(bookID: bookID, now: storedAt.addingTimeInterval(61))
        XCTAssertEqual(fresh, candidate)
        XCTAssertNil(expired)
    }

    func test_importFromGoodreads_coalescesConcurrentRequestsForBookID() async throws {
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookLoomGoodreadsMetadataCache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cacheURL) }
        let cache = BookMetadataCache(rootURL: cacheURL)
        let bookID = "60233239"
        let canonicalURL = URL(string: "https://www.goodreads.com/book/show/\(bookID)")!
        MockURLProtocol.responses = [
            canonicalURL.absoluteString: Data(#"<meta property="og:title" content="Shared Book">"#.utf8)
        ]
        let responseGate = DispatchSemaphore(value: 0)
        MockURLProtocol.responseGates = [canonicalURL.absoluteString: responseGate]
        let inboxService = BookMetadataService(urlSession: .mocked, cache: cache)
        let sheetService = BookMetadataService(urlSession: .mocked, cache: cache)

        async let prefetched = inboxService.importFromGoodreads(
            url: URL(string: "https://www.goodreads.com/book/show/60233239-babel?from_search=true")!
        )
        async let displayed = sheetService.importFromGoodreads(
            url: URL(string: "https://www.goodreads.com/book/show/60233239.babel?ref=nav")!
        )

        let dismissed = Task {
            try await sheetService.importFromGoodreads(url: canonicalURL)
        }
        let deadline = ContinuousClock.now + .seconds(5)
        var attached = await cache.goodreadsWaiterCount(bookID: bookID)
        while attached < 3, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            attached = await cache.goodreadsWaiterCount(bookID: bookID)
        }
        XCTAssertEqual(attached, 3)
        dismissed.cancel()
        do {
            _ = try await dismissed.value
            XCTFail("Expected cancellation while waiting for Goodreads")
        } catch is CancellationError {
            // The other callers still need the gated response below.
        } catch {
            XCTFail("Unexpected import error: \(error)")
        }
        responseGate.signal()

        let (first, second) = try await (prefetched, displayed)
        XCTAssertEqual(first.title, "Shared Book")
        XCTAssertEqual(second, first)
        XCTAssertEqual(MockURLProtocol.requestCount(for: canonicalURL), 1)
    }

    func test_parseGoodreadsHTML_prefersLongerNextDataDescriptionOverJSONLD() throws {
        let truncated = "A masterful tale of language and revolution."
        let full = String(repeating: "Lorem ipsum dolor sit amet consectetur. ", count: 25)
            + "An incandescent novel about translation, power, and revolution."
        let nextDataJSON = """
        {"props":{"pageProps":{"apolloState":{
            "Book:kca:abc": {
                "__typename": "Book",
                "title": "Babel",
                "description({\\"stripped\\":true})": "\(full)"
            }
        }}}}
        """
        let html = """
        <html><head>
        <script type="application/ld+json">
        {"@context":"https://schema.org","@type":"Book","name":"Babel","author":[{"@type":"Person","name":"R.F. Kuang"}],"description":"\(truncated)","isbn":"0063021420"}
        </script>
        <script id="__NEXT_DATA__" type="application/json">\(nextDataJSON)</script>
        </head></html>
        """

        let candidate = BookMetadataService.parseGoodreadsHTML(
            html,
            bookID: "60233239",
            sourceURL: URL(string: "https://www.goodreads.com/book/show/60233239")!
        )

        XCTAssertEqual(candidate?.description, full)
        XCTAssertGreaterThan(candidate?.description?.count ?? 0, truncated.count)
    }

    func test_parseGoodreadsHTML_stripsHTMLAndDecodesEntitiesInNextDataDescription() throws {
        let nextDataJSON = """
        {"props":{"pageProps":{"apolloState":{
            "Book:kca:xyz": {
                "description": "<p>Once upon a time &amp; long ago, there was a world.</p><p>Then it changed.</p>"
            }
        }}}}
        """
        let html = """
        <html><head>
        <script type="application/ld+json">
        {"@context":"https://schema.org","@type":"Book","name":"Some Book"}
        </script>
        <script id="__NEXT_DATA__" type="application/json">\(nextDataJSON)</script>
        </head></html>
        """

        let candidate = BookMetadataService.parseGoodreadsHTML(
            html,
            bookID: "1",
            sourceURL: URL(string: "https://www.goodreads.com/book/show/1")!
        )

        XCTAssertEqual(candidate?.description, "Once upon a time & long ago, there was a world.Then it changed.")
    }

    func test_importFromGoodreads_fillsShortDescriptionFromGoogleBooksByISBN() async throws {
        let goodreadsHTML = """
        <html><head>
        <script type="application/ld+json">
        {"@context":"https://schema.org","@type":"Book","name":"Imported Book","isbn":"9780000000001","description":"Short blurb…","author":[{"@type":"Person","name":"Author One"}]}
        </script>
        </head></html>
        """
        let fullDescription = String(repeating: "Full publisher description sentence. ", count: 20)
        let googleResponse = """
        {"items":[{"id":"abc123","volumeInfo":{"title":"Imported Book","authors":["Author One"],"description":"\(fullDescription)","industryIdentifiers":[{"type":"ISBN_13","identifier":"9780000000001"}]}}]}
        """

        MockURLProtocol.responses = [
            "https://www.goodreads.com/book/show/60233239": goodreadsHTML.data(using: .utf8)!,
            "https://www.googleapis.com/books/v1/volumes?q=isbn:9780000000001&maxResults=1": googleResponse.data(using: .utf8)!
        ]

        let service = BookMetadataService(urlSession: .mocked, cache: nil)
        let candidate = try await service.importFromGoodreads(
            url: URL(string: "https://www.goodreads.com/book/show/60233239-imported")!
        )

        XCTAssertEqual(candidate.title, "Imported Book")
        XCTAssertEqual(candidate.isbn, "9780000000001")
        XCTAssertEqual(candidate.provider, .goodreads)
        XCTAssertEqual(candidate.description, fullDescription.trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertGreaterThan(candidate.description?.count ?? 0, "Short blurb…".count)
    }

    func test_lookupISBN_fetchesGoogleBooksMetadata() async throws {
        let googleResponse = """
        {"items":[{"id":"isbn-book","volumeInfo":{"title":"The Story of Art Without Men","authors":["Katy Hessel"],"publishedDate":"2022-09-08","description":"A fresh history of art.","imageLinks":{"thumbnail":"http://example.com/cover.jpg"},"industryIdentifiers":[{"type":"ISBN_13","identifier":"9781419707742"}]}}]}
        """

        MockURLProtocol.responses = [
            "https://www.googleapis.com/books/v1/volumes?q=isbn:9781419707742&maxResults=1&printType=books": googleResponse.data(using: .utf8)!
        ]

        let service = BookMetadataService(urlSession: .mocked, cache: nil)
        let candidate = try await service.lookupISBN("978-1-4197-0774-2")

        XCTAssertEqual(candidate.provider, .googleBooks)
        XCTAssertEqual(candidate.externalID, "isbn-book")
        XCTAssertEqual(candidate.title, "The Story of Art Without Men")
        XCTAssertEqual(candidate.authorLine, "Katy Hessel")
        XCTAssertEqual(candidate.publishedYear, 2022)
        XCTAssertEqual(candidate.isbn, "9781419707742")
        XCTAssertEqual(candidate.coverURL?.absoluteString, "https://example.com/cover.jpg")
    }

    func test_lookupISBN_fallsBackToOpenLibraryWhenGoogleBooksIsUnavailable() async throws {
        let googleURL = "https://www.googleapis.com/books/v1/volumes?q=isbn:9781419707742&maxResults=1&printType=books"
        let openLibraryResponse = """
        {"docs":[{"key":"/works/OL17553119W","title":"Star Wars Storyboards","author_name":["Disney-Lucasfilm Press"],"first_publish_year":2014,"cover_i":7807859,"isbn":["1419707744","9781419707742"]}]}
        """
        let workResponse = """
        {"description":"Storyboard art from the original trilogy.","covers":[7807859]}
        """

        MockURLProtocol.responses = [
            googleURL: #"{"error":{"message":"Quota exceeded"}}"#.data(using: .utf8)!,
            "https://openlibrary.org/search.json?isbn=9781419707742&fields=key,title,author_name,first_publish_year,cover_i,isbn&limit=3": openLibraryResponse.data(using: .utf8)!,
            "https://openlibrary.org/works/OL17553119W.json": workResponse.data(using: .utf8)!
        ]
        MockURLProtocol.statusCodes = [googleURL: 429]

        let service = BookMetadataService(urlSession: .mocked, cache: nil)
        let candidate = try await service.lookupISBN("9781419707742")

        XCTAssertEqual(candidate.provider, .openLibrary)
        XCTAssertEqual(candidate.externalID, "OL17553119W")
        XCTAssertEqual(candidate.title, "Star Wars Storyboards")
        XCTAssertEqual(candidate.authorLine, "Disney-Lucasfilm Press")
        XCTAssertEqual(candidate.publishedYear, 2014)
        XCTAssertEqual(candidate.isbn, "1419707744")
        XCTAssertEqual(candidate.description, "Storyboard art from the original trilogy.")
        XCTAssertEqual(candidate.coverURL?.absoluteString, "https://covers.openlibrary.org/b/id/7807859-L.jpg?default=false")
    }

    func test_lookupISBN_identifiesOpenLibraryRequests() async throws {
        let openLibraryURL = "https://openlibrary.org/search.json?isbn=9781419707742&fields=key,title,author_name,first_publish_year,cover_i,isbn&limit=3"
        MockURLProtocol.responses = [
            openLibraryURL: """
            {"docs":[{"key":"/works/OL17553119W","title":"Star Wars Storyboards","author_name":["Disney-Lucasfilm Press"],"first_publish_year":2014,"cover_i":7807859,"isbn":["9781419707742"]}]}
            """.data(using: .utf8)!,
            "https://openlibrary.org/works/OL17553119W.json": #"{"description":"Storyboards.","covers":[7807859]}"#.data(using: .utf8)!
        ]

        let service = BookMetadataService(urlSession: .mocked, cache: nil)
        _ = try await service.lookupISBN("9781419707742")

        XCTAssertEqual(MockURLProtocol.requestHeaders(for: openLibraryURL)?["Accept"], "application/json")
        XCTAssertTrue(MockURLProtocol.requestHeaders(for: openLibraryURL)?["User-Agent"]?.contains("BookLoom") == true)
    }

    func test_lookupISBN_usesCachedMetadataWhenNetworkIsUnavailable() async throws {
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookLoomISBNMetadataCache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cacheURL) }

        MockURLProtocol.responses = [
            "https://openlibrary.org/search.json?isbn=9781419707742&fields=key,title,author_name,first_publish_year,cover_i,isbn&limit=3": """
            {"docs":[{"key":"/works/OL17553119W","title":"Star Wars Storyboards","author_name":["Disney-Lucasfilm Press"],"first_publish_year":2014,"cover_i":7807859,"isbn":["9781419707742"]}]}
            """.data(using: .utf8)!,
            "https://openlibrary.org/works/OL17553119W.json": #"{"description":"Storyboards.","covers":[7807859]}"#.data(using: .utf8)!
        ]

        let cache = BookMetadataCache(rootURL: cacheURL)
        let service = BookMetadataService(urlSession: .mocked, cache: cache)
        let first = try await service.lookupISBN("9781419707742")
        MockURLProtocol.responses = [:]
        let second = try await service.lookupISBN("978-1-4197-0774-2")

        XCTAssertEqual(second, first)
        XCTAssertEqual(second.provider, .openLibrary)
    }

    func test_normalizedISBN_acceptsISBN10AndBooklandISBN13Only() {
        XCTAssertEqual(BookMetadataService.normalizedISBN("ISBN 978-1-4197-0774-2"), "9781419707742")
        XCTAssertEqual(BookMetadataService.normalizedISBN("0-306-40615-2"), "0306406152")
        XCTAssertNil(BookMetadataService.normalizedISBN("54000"))
        XCTAssertNil(BookMetadataService.normalizedISBN("0123456789012"))
    }

    #if os(iOS)
    func test_isbnScannerParser_extractsPrintedISBNAndIgnoresPriceBarcode() {
        let printedLabel = """
        U.S. $40.00 Can. $49.95 U.K. £25.00
        ISBN 978-1-4197-0774-2
        9781419707742 54000
        """

        XCTAssertEqual(ISBNScannerParser.isbn(in: printedLabel), "9781419707742")
        XCTAssertEqual(ISBNScannerParser.isbn(in: "978141970774254000"), "9781419707742")
        XCTAssertNil(ISBNScannerParser.isbn(in: "54000"))
    }
    #endif

    func test_importFromGoodreads_keepsFullGoodreadsDescriptionWithoutEnrichment() async throws {
        let fullDescription = String(repeating: "A long full description from Goodreads itself. ", count: 12)
        let goodreadsHTML = """
        <html><head>
        <script type="application/ld+json">
        {"@context":"https://schema.org","@type":"Book","name":"Self-Sufficient Book","isbn":"9780000000002","description":"\(fullDescription)","author":[{"@type":"Person","name":"A. Author"}]}
        </script>
        </head></html>
        """

        MockURLProtocol.responses = [
            "https://www.goodreads.com/book/show/777": goodreadsHTML.data(using: .utf8)!
        ]

        let service = BookMetadataService(urlSession: .mocked, cache: nil)
        let candidate = try await service.importFromGoodreads(
            url: URL(string: "https://www.goodreads.com/book/show/777")!
        )

        XCTAssertEqual(candidate.description, fullDescription.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func test_importFromGoodreads_rejectsNonGoodreadsURL() async {
        let service = BookMetadataService(urlSession: .mocked, cache: nil)
        do {
            _ = try await service.importFromGoodreads(url: URL(string: "https://example.com/book/show/123")!)
            XCTFail("Expected invalidGoodreadsURL error")
        } catch let error as BookMetadataError {
            switch error {
            case .invalidGoodreadsURL: break
            default: XCTFail("Unexpected BookMetadataError: \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func test_searchUsesCachedMetadataWhenNetworkIsUnavailable() async throws {
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookLoomMetadataCache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cacheURL) }

        MockURLProtocol.responses = [
            "https://openlibrary.org/search.json?title=Piranesi&author=Susanna%20Clarke&fields=key,title,author_name,first_publish_year,cover_i,isbn&limit=8": """
            {
              "docs": [
                {
                  "key": "/works/OL20893680W",
                  "title": "Piranesi",
                  "author_name": ["Susanna Clarke"],
                  "first_publish_year": 2020,
                  "cover_i": 10226290,
                  "isbn": ["9781635575637"]
                }
              ]
            }
            """.data(using: .utf8)!,
            "https://openlibrary.org/works/OL20893680W.json": """
            {"description": "A labyrinthine novel.", "covers": [10226290]}
            """.data(using: .utf8)!
        ]

        let cache = BookMetadataCache(rootURL: cacheURL)
        let service = BookMetadataService(urlSession: .mocked, cache: cache)
        let first = try await service.search(title: "Piranesi", author: "Susanna Clarke")
        MockURLProtocol.responses = [:]
        let second = try await service.search(title: "Piranesi", author: "Susanna Clarke")

        XCTAssertEqual(second, first)
        XCTAssertEqual(second.first?.description, "A labyrinthine novel.")
    }

    // MARK: - Incomplete lookups are not cached

    private static let searchURL = "https://openlibrary.org/search.json?title=Piranesi&fields=key,title,author_name,first_publish_year,cover_i,isbn&limit=8"
    private static let workURL = "https://openlibrary.org/works/OL1W.json"
    private static let googleSearchURL = "https://www.googleapis.com/books/v1/volumes?q=intitle:Piranesi&maxResults=5&printType=books"
    private static let isbnURL = "https://openlibrary.org/search.json?isbn=9781419707742&fields=key,title,author_name,first_publish_year,cover_i,isbn&limit=3"
    private static let googleISBNURL = "https://www.googleapis.com/books/v1/volumes?q=isbn:9781419707742&maxResults=1&printType=books"
    private static let oneDoc = Data(#"{"docs":[{"key":"/works/OL1W","title":"Piranesi"}]}"#.utf8)
    private static let noDocs = Data(#"{"docs":[]}"#.utf8)
    private static let workDetail = Data(#"{"description":"A labyrinthine novel."}"#.utf8)
    private static let noItems = Data(#"{"items":[]}"#.utf8)

    private func makeCachedService() -> BookMetadataService {
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookLoomIncompleteMetadata-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: cacheURL) }
        return BookMetadataService(urlSession: .mocked, cache: BookMetadataCache(rootURL: cacheURL))
    }

    func test_search_failedGoogleBooksWithNoResultsThrowsAndRetries() async throws {
        MockURLProtocol.responses = [Self.searchURL: Self.noDocs, Self.googleSearchURL: Self.noItems]
        MockURLProtocol.statusCodes = [Self.googleSearchURL: 429]
        let service = makeCachedService()
        await assertThrowsBookMetadataError(.requestFailed) {
            _ = try await service.search(title: "Piranesi", author: "")
        }

        MockURLProtocol.statusCodes = [:]
        MockURLProtocol.responses = [Self.searchURL: Self.oneDoc, Self.workURL: Self.workDetail]
        let results = try await service.search(title: "Piranesi", author: "")
        XCTAssertEqual(results.first?.description, "A labyrinthine novel.")
    }

    func test_search_failedDetailsRequestIsNotCached() async throws {
        MockURLProtocol.responses = [
            Self.searchURL: Self.oneDoc, Self.workURL: Self.workDetail, Self.googleSearchURL: Self.noItems
        ]
        MockURLProtocol.statusCodes = [Self.workURL: 503]
        let service = makeCachedService()
        let partial = try await service.search(title: "Piranesi", author: "")
        XCTAssertNil(partial.first?.description)

        MockURLProtocol.statusCodes = [:]
        let healthy = try await service.search(title: "Piranesi", author: "")
        XCTAssertEqual(healthy.first?.description, "A labyrinthine novel.")
    }

    private static let googleItem = Data(#"{"items":[{"id":"G1","volumeInfo":{"title":"Piranesi","authors":["Susanna Clarke"],"description":"From Google Books."}}]}"#.utf8)

    private func requestCount(for url: String) -> Int {
        MockURLProtocol.requests.withLock { $0.filter { $0.url?.absoluteString == url }.count }
    }

    func test_search_openLibraryDownFallsBackToGoogleBooksAndIsNotCached() async throws {
        MockURLProtocol.responses = [Self.searchURL: Self.oneDoc, Self.googleSearchURL: Self.googleItem]
        MockURLProtocol.statusCodes = [Self.searchURL: 503]
        let service = makeCachedService()
        let fallback = try await service.search(title: "Piranesi", author: "")
        XCTAssertEqual(fallback.first?.provider, .googleBooks)
        XCTAssertEqual(fallback.first?.description, "From Google Books.")

        MockURLProtocol.statusCodes = [:]
        MockURLProtocol.responses[Self.searchURL] = Self.oneDoc
        MockURLProtocol.responses[Self.workURL] = Self.workDetail
        let healthy = try await service.search(title: "Piranesi", author: "")
        XCTAssertEqual(healthy.first?.provider, .openLibrary)
        XCTAssertEqual(requestCount(for: Self.searchURL), 2, "Open Library must be asked again after a fallback result")
    }

    func test_search_openLibraryAndGoogleBooksDownThrowsRequestFailedAndRetries() async throws {
        MockURLProtocol.responses = [Self.searchURL: Self.oneDoc, Self.googleSearchURL: Self.googleItem]
        MockURLProtocol.statusCodes = [Self.searchURL: 503, Self.googleSearchURL: 503]
        let service = makeCachedService()
        await assertThrowsBookMetadataError(.requestFailed) {
            _ = try await service.search(title: "Piranesi", author: "")
        }

        MockURLProtocol.statusCodes = [:]
        let results = try await service.search(title: "Piranesi", author: "")
        XCTAssertEqual(results.first?.provider, .googleBooks)
    }

    func test_search_cancelledSearchSavesNothing() async throws {
        for gatedURL in [Self.workURL, Self.googleSearchURL] {
            MockURLProtocol.responses = [
                Self.searchURL: Self.oneDoc,
                Self.workURL: gatedURL == Self.workURL ? Self.workDetail : Data("{}".utf8),
                Self.googleSearchURL: Self.noItems
            ]
            let gate = DispatchSemaphore(value: 0)
            MockURLProtocol.responseGates = [gatedURL: gate]
            MockURLProtocol.requests.withLock { $0.removeAll() }
            let service = makeCachedService()

            let search = Task { try await service.search(title: "Piranesi", author: "") }
            let gated = try XCTUnwrap(URL(string: gatedURL))
            let deadline = ContinuousClock.now + .seconds(5)
            while MockURLProtocol.requestCount(for: gated) == 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            search.cancel()
            gate.signal()
            do {
                _ = try await search.value
                XCTFail("Expected cancellation")
            } catch is CancellationError {
            } catch {
                XCTFail("Unexpected error: \(error)")
            }

            MockURLProtocol.responseGates = [:]
            MockURLProtocol.responses[Self.workURL] = Self.workDetail
            let healthy = try await service.search(title: "Piranesi", author: "")
            XCTAssertEqual(healthy.first?.description, "A labyrinthine novel.")
        }
    }

    func test_lookupISBN_failedDetailsRequestIsNotCached() async throws {
        MockURLProtocol.responses = [Self.isbnURL: Self.oneDoc, Self.workURL: Self.workDetail]
        MockURLProtocol.statusCodes = [Self.workURL: 503]
        let service = makeCachedService()
        let partial = try await service.lookupISBN("9781419707742")
        XCTAssertNil(partial.description)

        MockURLProtocol.statusCodes = [:]
        let healthy = try await service.lookupISBN("9781419707742")
        XCTAssertEqual(healthy.description, "A labyrinthine novel.")
    }

    func test_lookupISBN_reportsRequestFailedWhenEitherProviderFails() async {
        for failingURL in [Self.isbnURL, Self.googleISBNURL] {
            MockURLProtocol.responses = [Self.isbnURL: Self.noDocs, Self.googleISBNURL: Self.noItems]
            MockURLProtocol.statusCodes = [failingURL: 503]
            let service = BookMetadataService(urlSession: .mocked, cache: nil)
            await assertThrowsBookMetadataError(.requestFailed) {
                _ = try await service.lookupISBN("9781419707742")
            }
        }
    }

    // MARK: - Error paths

    func test_search_throwsMissingTitleForWhitespaceTitle() async {
        let service = BookMetadataService(urlSession: .mocked, cache: nil)
        await assertThrowsBookMetadataError(.missingTitle) {
            _ = try await service.search(title: "   ", author: "Dan Simmons")
        }
    }

    func test_lookupISBN_throwsInvalidISBNForNonISBNString() async {
        let service = BookMetadataService(urlSession: .mocked, cache: nil)
        await assertThrowsBookMetadataError(.invalidISBN) {
            _ = try await service.lookupISBN("not-an-isbn")
        }
    }

    func test_lookupISBN_throwsISBNNotFoundWhenBothProvidersReturnEmpty() async {
        // Both providers respond 200 with zero results → reachedProvider is
        // true, so the service surfaces .isbnNotFound (not .requestFailed).
        MockURLProtocol.responses = [
            "https://openlibrary.org/search.json?isbn=9781419707742&fields=key,title,author_name,first_publish_year,cover_i,isbn&limit=3": #"{"docs":[]}"#.data(using: .utf8)!,
            "https://www.googleapis.com/books/v1/volumes?q=isbn:9781419707742&maxResults=1&printType=books": #"{"items":[]}"#.data(using: .utf8)!
        ]

        let service = BookMetadataService(urlSession: .mocked, cache: nil)
        await assertThrowsBookMetadataError(.isbnNotFound) {
            _ = try await service.lookupISBN("9781419707742")
        }
    }

    func test_lookupISBN_throwsRequestFailedWhenProvidersReturn5xx() async {
        // Both providers 5xx → fetch() throws .requestFailed and reachedProvider
        // stays false, so the service rethrows .requestFailed.
        let openLibraryURL = "https://openlibrary.org/search.json?isbn=9781419707742&fields=key,title,author_name,first_publish_year,cover_i,isbn&limit=3"
        let googleURL = "https://www.googleapis.com/books/v1/volumes?q=isbn:9781419707742&maxResults=1&printType=books"
        MockURLProtocol.responses = [
            openLibraryURL: #"{"docs":[]}"#.data(using: .utf8)!,
            googleURL: #"{"items":[]}"#.data(using: .utf8)!
        ]
        MockURLProtocol.statusCodes = [openLibraryURL: 503, googleURL: 500]

        let service = BookMetadataService(urlSession: .mocked, cache: nil)
        await assertThrowsBookMetadataError(.requestFailed) {
            _ = try await service.lookupISBN("9781419707742")
        }
    }

    func test_importFromGoodreads_throwsGoodreadsParseFailedForUnparseableHTML() async {
        // Valid Goodreads URL + 200 response, but HTML has no JSON-LD, no
        // __NEXT_DATA__, and no usable og:title → parse yields nil → throws.
        MockURLProtocol.responses = [
            "https://www.goodreads.com/book/show/60233239": "<html><head></head><body>No metadata here.</body></html>".data(using: .utf8)!
        ]

        let service = BookMetadataService(urlSession: .mocked, cache: nil)
        await assertThrowsBookMetadataError(.goodreadsParseFailed) {
            _ = try await service.importFromGoodreads(
                url: URL(string: "https://www.goodreads.com/book/show/60233239-babel")!
            )
        }
    }

    func test_importFromGoodreads_throwsRequestFailedOn5xx() async {
        let canonicalURL = "https://www.goodreads.com/book/show/60233239"
        MockURLProtocol.responses = [
            canonicalURL: "<html></html>".data(using: .utf8)!
        ]
        MockURLProtocol.statusCodes = [canonicalURL: 502]

        let service = BookMetadataService(urlSession: .mocked, cache: nil)
        await assertThrowsBookMetadataError(.requestFailed) {
            _ = try await service.importFromGoodreads(
                url: URL(string: "https://www.goodreads.com/book/show/60233239")!
            )
        }
    }

    /// Asserts the operation throws exactly the expected `BookMetadataError`.
    private func assertThrowsBookMetadataError(
        _ expected: BookMetadataError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("Expected BookMetadataError.\(expected) but no error was thrown", file: file, line: line)
        } catch let error as BookMetadataError {
            XCTAssertEqual(
                Self.caseName(error),
                Self.caseName(expected),
                "Expected \(expected) but got \(error)",
                file: file,
                line: line
            )
        } catch {
            XCTFail("Expected BookMetadataError.\(expected) but got \(error)", file: file, line: line)
        }
    }

    /// `BookMetadataError` has no associated values, so `String(describing:)`
    /// yields a stable case label usable as an equality identity in tests
    /// without requiring an `Equatable` conformance on the production type.
    private static func caseName(_ error: BookMetadataError) -> String {
        String(describing: error)
    }
}

private final class MockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var responses: [String: Data] = [:]
    nonisolated(unsafe) static var statusCodes: [String: Int] = [:]
    nonisolated(unsafe) static var responseGates: [String: DispatchSemaphore] = [:]
    static let requests = OSAllocatedUnfairLock(initialState: [URLRequest]())

    static func requestHeaders(for url: String) -> [String: String]? {
        requests.withLock { $0.last { $0.url?.absoluteString == url }?.allHTTPHeaderFields }
    }

    static func requestCount(for url: URL) -> Int {
        requests.withLock { $0.count { $0.url == url } }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let request = self.request
        Self.requests.withLock { $0.append(request) }
        guard let url = request.url,
              let data = Self.responses[url.absoluteString] else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        if let gate = Self.responseGates[url.absoluteString],
           gate.wait(timeout: .now() + 10) == .timedOut {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }

        let response = HTTPURLResponse(
            url: url,
            statusCode: Self.statusCodes[url.absoluteString] ?? 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private extension URLSession {
    static var mocked: URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: configuration)
    }
}
